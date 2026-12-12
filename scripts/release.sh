#!/bin/bash
# Phát hành bản Deep Clean dùng ngoài App Store: bản Photonix
# (native/PhotonixEdition/project.yml), trên GitHub Releases.
#
#   scripts/release.sh             build, ký, công chứng, đóng gói: build/release.noindex/<phiên bản>/
#   scripts/release.sh --publish   như trên, rồi tạo release trên GitHub
#   scripts/release.sh --beta      như trên, nhưng phát hành dạng beta (prerelease)
#   scripts/release.sh --promote 1.1.20   đưa bản beta đó thành bản chính thức, không build lại
#
# Tuỳ chọn:
#   --publish            tạo release v<phiên bản> kèm DMG và appcast.xml
#   --beta               phát hành dạng prerelease: chỉ máy nào bật "Nhận bản beta"
#                        mới nhận; link tải và bản chính thức giữ nguyên
#   --promote PHIÊN_BẢN  đưa bản beta đó lên làm bản mới nhất (không build lại,
#                        nên người dùng nhận đúng bản đã thử)
#   --notes-file FILE    ghi chú phát hành (Markdown) thay cho phần GitHub tự sinh
#   --allow-dirty        build khi còn thay đổi chưa commit (không đi kèm --publish)
#   --notes-preview      in ra HTML ghi chú sẽ hiện trong cửa sổ cập nhật rồi thoát
#                        (xem thử: scripts/release.sh --notes-preview > /tmp/n.html && open /tmp/n.html)
#
# Các bước:
#   1. archive bản Release (phiên bản và build number lấy từ git, scripts/set-version.sh)
#   2. export có ký Developer ID và gửi Apple công chứng: dùng chứng chỉ Developer ID
#      trong keychain cùng khoá App Store Connect đã lưu bằng
#      `notarytool store-credentials $NOTARY_PROFILE` (mặc định AppleNotary) nếu có,
#      nếu không thì qua tài khoản Apple đang đăng nhập trong Xcode
#   3. đóng dấu (staple) phiếu công chứng và kiểm bằng Gatekeeper
#   4. đóng DeepClean-<phiên bản>.dmg (app + lối tắt Applications)
#   5. ký DMG bằng khoá EdDSA của Sparkle và viết appcast.xml — nguồn cập nhật mà
#      app đọc từ release mới nhất (SUFeedURL trong native/Info.plist)
#   6. với --publish: tạo release v<phiên bản>, kèm DMG thứ hai tên DeepClean.dmg
#      để link tải luôn trỏ bản mới nhất
#   7. với --publish hoặc --beta: đặt appcast.xml đó lên cả prerelease "beta",
#      nguồn của máy đang ở kênh beta (DCBetaFeedURL)
#
# Cài đặt lần đầu: xem "Phát hành" trong native/PhotonixEdition/README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PHOTONIX="$ROOT/native/PhotonixEdition"
REPO="hoangthuan0112/DeepClean"
APP_NAME="Deep Clean"
PUBLISH=false
BETA=false
PROMOTE=""
ALLOW_DIRTY=false
NOTES_FILE=""
NOTES_PREVIEW=false

while [ $# -gt 0 ]; do
    case "$1" in
        --publish) PUBLISH=true ;;
        --beta) PUBLISH=true; BETA=true ;;
        --promote) shift; PROMOTE="${1:-}"; [ -n "$PROMOTE" ] || { echo "--promote cần một số phiên bản" >&2; exit 2; } ;;
        --allow-dirty) ALLOW_DIRTY=true ;;
        --notes-file) shift; NOTES_FILE="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")" ;;
        -h|--help) sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
            --notes-preview) NOTES_PREVIEW=true ;;
    *) echo "Không hiểu tuỳ chọn: $1" >&2; exit 2 ;;
    esac
    shift
done

step() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Nguồn của kênh beta là appcast.xml trên prerelease "beta". Mỗi lần phát hành,
# beta hay chính thức, đều đặt appcast của mình lên đó, nên người thử nghiệm
# luôn nhận bản mới nhất.
update_beta_feed() {
    if ! gh release view beta --repo "$REPO" >/dev/null 2>&1; then
        gh release create beta --repo "$REPO" --prerelease --target main \
            --title "Nguồn cập nhật beta" \
            --notes "Nguồn cập nhật cho máy đã bật Nhận bản beta trong Cài đặt. Đây không phải một phiên bản: muốn dùng thì tải bản phát hành."
    fi
    gh release upload beta "$1" --repo "$REPO" --clobber
}

# MARK: Ghi chú phát hành cho cửa sổ cập nhật

# Sparkle hiện ghi chú trong một khung WebKit ngay giữa hộp thoại cập nhật.
# Nếu item chỉ có sparkle:releaseNotesLink thì khung đó tải nguyên trang release
# trên GitHub — logo, thanh điều hướng, nút Code/Issues — nên hộp thoại trông
# như một trình duyệt tí hon. Vì vậy ta dựng sẵn HTML và nhúng thẳng vào
# <description>: Sparkle ưu tiên link, nên item không còn releaseNotesLink nữa.
release_notes_markdown() {
    if [ -n "$NOTES_FILE" ]; then
        cat "$NOTES_FILE"
        return
    fi
    # Tag của bản đang làm chưa có (gh tạo lúc phát hành), nên tag vX.Y.Z mới
    # nhất chính là bản trước.
    prev=$(git -C "$ROOT" tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -1)
    # Chỉ lấy commit của repo công khai: appcast ai cũng đọc được, còn bản
    # Photonix nằm ở repo riêng tư. Cần kể chi tiết giao diện thì --notes-file.
    printf '## Có gì mới\n\n'
    if [ -n "$prev" ]; then
        git -C "$ROOT" log --no-merges --format='- %s' "$prev..HEAD"
    else
        git -C "$ROOT" log --no-merges --format='- %s' -20
    fi
}

# Ghi chú dạng HTML cho khung xem: scripts/release-notes-html.py dựng kiểu chữ
# và màu đi theo giao diện sáng/tối của app.
release_notes_html() {
    md=$(mktemp -t deepclean-notes)
    release_notes_markdown >"$md"
    if command -v python3 >/dev/null; then
        python3 "$ROOT/scripts/release-notes-html.py" "$md"
    else
        # Không có python3 thì ít nhất cũng không đổ Markdown thô vào khung xem.
        printf '<!DOCTYPE html><html><head><meta charset="utf-8"></head><body><pre>'
        sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' "$md"
        printf '</pre></body></html>\n'
    fi
    rm -f "$md"
}

if $NOTES_PREVIEW; then
    release_notes_html
    exit 0
fi

# MARK: Đưa một bản beta lên chính thức

if [ -n "$PROMOTE" ]; then
    V="${PROMOTE#v}"
    command -v gh >/dev/null || fail "Chưa cài GitHub CLI (brew install gh)."
    pre=$(gh release view "v$V" --repo "$REPO" --json isPrerelease -q .isPrerelease 2>/dev/null) \
        || fail "Trên GitHub không có v$V."
    [ "$pre" = true ] || fail "v$V đã là bản chính thức rồi."
    step "Đưa beta v$V lên làm bản mới nhất"
    LATEST_DIR="$ROOT/build/release.noindex/$V/latest"
    mkdir -p "$LATEST_DIR"
    if [ -f "$ROOT/build/release.noindex/$V/DeepClean-$V.dmg" ]; then
        ln -f "$ROOT/build/release.noindex/$V/DeepClean-$V.dmg" "$LATEST_DIR/DeepClean.dmg"
    else
        gh release download "v$V" --repo "$REPO" --pattern "DeepClean-$V.dmg" --dir "$LATEST_DIR" --clobber
        mv "$LATEST_DIR/DeepClean-$V.dmg" "$LATEST_DIR/DeepClean.dmg"
    fi
    gh release upload "v$V" "$LATEST_DIR/DeepClean.dmg" --repo "$REPO" --clobber
    gh release edit "v$V" --repo "$REPO" --prerelease=false --latest --title "$APP_NAME $V"
    echo "Đã phát hành: https://github.com/$REPO/releases/tag/v$V"
    echo "Người dùng nhận ở lần kiểm tra kế tiếp; link tải giờ cho bản $V."
    exit 0
fi

# MARK: Kiểm tra trước khi build

[ -d "$PHOTONIX" ] || fail "Chưa checkout native/PhotonixEdition (xem README của nó)."
command -v xcodegen >/dev/null || fail "Chưa cài xcodegen (brew install xcodegen)."
$PUBLISH && $ALLOW_DIRTY && fail "--publish và --allow-dirty không đi cùng nhau."
[ -z "$NOTES_FILE" ] || [ -f "$NOTES_FILE" ] || fail "Không có tệp ghi chú: $NOTES_FILE"

for repo in "$ROOT" "$PHOTONIX"; do
    if [ -n "$(git -C "$repo" status --porcelain)" ] && ! $ALLOW_DIRTY; then
        fail "$repo còn thay đổi chưa commit. Commit đi (phiên bản tính theo số commit), hoặc thêm --allow-dirty để build thử."
    fi
    if $PUBLISH; then
        git -C "$repo" fetch --quiet origin
        upstream=$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) \
            || fail "$repo: nhánh hiện tại chưa có upstream."
        [ "$(git -C "$repo" rev-list --count "$upstream..HEAD")" = 0 ] \
            || fail "$repo còn commit chưa push. Push trước để bản phát hành khớp với GitHub."
    fi
done

if $PUBLISH; then
    command -v gh >/dev/null || fail "Chưa cài GitHub CLI (brew install gh)."
    gh auth status >/dev/null 2>&1 || fail "Chưa đăng nhập GitHub: gh auth login"
fi

TEAM_ID=$(sed -n 's/^ *DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' "$ROOT/native/Config/Signing.local.xcconfig" 2>/dev/null | tail -1)
[ -n "$TEAM_ID" ] || fail "Chưa có Team ID: đặt DEVELOPMENT_TEAM trong native/Config/Signing.local.xcconfig (xem native/Config/Signing.xcconfig)."

# MARK: 1. Archive

OUT="$ROOT/build/release.noindex"
WORK="$OUT/in-progress"
rm -rf "$WORK"
mkdir -p "$WORK"
ARCHIVE="$WORK/DeepClean.xcarchive"
LOG="$WORK/xcodebuild.log"

step "Đang archive (Release)"
(cd "$PHOTONIX" && xcodegen generate --quiet)
if ! (cd "$PHOTONIX" && xcodebuild -project DeepCleanPhotonix.xcodeproj -scheme DeepClean \
        -configuration Release -derivedDataPath build/DerivedData.noindex \
        -archivePath "$ARCHIVE" archive) >"$LOG" 2>&1; then
    grep -E "error:" "$LOG" | sort -u | head -20
    fail "archive thất bại, nhật ký đầy đủ ở $LOG"
fi

PLIST="$ARCHIVE/Products/Applications/$APP_NAME.app/Contents/Info.plist"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$PLIST")
ED_KEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$PLIST" 2>/dev/null || true)
echo "$APP_NAME $VERSION ($BUILD), cần macOS $MIN_OS trở lên"

SPARKLE_BIN=$(find "$PHOTONIX/build/DerivedData.noindex/SourcePackages/artifacts" -type d -path '*/Sparkle/bin' 2>/dev/null | head -1)
[ -n "$SPARKLE_BIN" ] || fail "Không tìm thấy bộ công cụ của Sparkle cạnh bản build."
case "$ED_KEY" in
    ""|'$('*)
        fail "Chưa có khoá Sparkle nên bản phát hành sẽ không kiểm được bản cập nhật của chính nó.
  Làm một lần cho mỗi người phát hành:
    \"$SPARKLE_BIN/generate_keys\"
  Lệnh đó tạo khoá trong keychain đăng nhập và in ra khoá công khai. Đặt khoá công khai
  vào SPARKLE_PUBLIC_KEY trong native/PhotonixEdition/project.yml, commit, rồi chạy lại.
  Giữ một bản sao khoá riêng ở nơi an toàn: \"$SPARKLE_BIN/generate_keys\" -x <tệp>" ;;
esac

DEST="$OUT/$VERSION"
DMG_NAME="DeepClean-$VERSION.dmg"
REUSE=false
if [ -e "$DEST" ]; then
    # Đã build trước đó mà chưa --publish: phát hành đúng bản đã kiểm hôm đó.
    if $PUBLISH && [ -f "$DEST/$DMG_NAME" ] && [ -f "$DEST/appcast.xml" ]; then
        REUSE=true
        echo "Dùng lại DMG và appcast đã có trong $DEST"
        rm -rf "$WORK"
    else
        fail "$DEST đã tồn tại. Bản phát hành mới cần một commit mới (tức phiên bản mới); muốn build lại bản này thì xoá thư mục đó."
    fi
fi

if ! $REUSE; then

# MARK: 2. Export Developer ID và công chứng

DEV_ID=$(security find-identity -v -p codesigning | sed -n "s/.*\"\(Developer ID Application: .*($TEAM_ID)\)\"/\1/p" | head -1)
NOTARY_PROFILE="${NOTARY_PROFILE:-AppleNotary}"
LOCAL_SIGNING=false
if [ -n "$DEV_ID" ] && xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    LOCAL_SIGNING=true
fi

if $LOCAL_SIGNING; then

# Chứng chỉ Developer ID trong keychain đứng ra ký, còn notarytool gửi app đi
# bằng khoá App Store Connect lưu dưới tên $NOTARY_PROFILE, nên không cần tài
# khoản Apple nào đăng nhập trong Xcode.
step "Ký bằng $DEV_ID"
cat >"$WORK/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>export</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
EOF
APP_DIR="$WORK/notarized"
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$WORK/ExportOptions.plist" \
        -exportPath "$APP_DIR" >>"$LOG" 2>&1; then
    grep -E "error:|Error" "$LOG" | sort -u | tail -15
    fail "Export Developer ID thất bại, nhật ký đầy đủ ở $LOG."
fi
APP="$APP_DIR/$APP_NAME.app"
[ -d "$APP" ] || fail "Bản export không có $APP_NAME.app (xem $LOG)."

step "Gửi Apple công chứng bằng khoá \"$NOTARY_PROFILE\" (thường vài phút)"
ditto -c -k --keepParent "$APP" "$WORK/DeepClean.zip"
xcrun notarytool submit "$WORK/DeepClean.zip" --keychain-profile "$NOTARY_PROFILE" \
    --wait --timeout 30m 2>&1 | tee -a "$LOG" | tee "$WORK/notary.txt" | grep -E "id:|status:" || true
if ! grep -q "status: Accepted" "$WORK/notary.txt"; then
    id=$(sed -n 's/^ *id: //p' "$WORK/notary.txt" | head -1)
    fail "Apple không chấp nhận app. Lý do của họ:
  xcrun notarytool log ${id:-<id>} --keychain-profile $NOTARY_PROFILE"
fi
rm -f "$WORK/DeepClean.zip"

else

# Không có hai thứ đó thì để Xcode ký bằng chứng chỉ do Apple quản lý trên máy
# chủ và công chứng qua tài khoản Apple đang đăng nhập trong Xcode (Settings > Accounts).
step "Ký Developer ID và gửi lên dịch vụ công chứng của Apple"
cat >"$WORK/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>upload</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
EOF
if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$WORK/ExportOptions.plist" \
        -exportPath "$WORK/upload" -allowProvisioningUpdates >>"$LOG" 2>&1; then
    grep -E "error:|Error" "$LOG" | sort -u | tail -15
    fail "Export Developer ID hoặc bước gửi công chứng thất bại, nhật ký đầy đủ ở $LOG.
  Tài khoản Apple trong Xcode (Settings > Accounts) phải là Account Holder hoặc Admin của team
  thì Xcode mới tạo được chứng chỉ Developer ID."
fi

# MARK: 3. Lấy bản đã công chứng

step "Chờ Apple công chứng (thường vài phút)"
APP_DIR="$WORK/notarized"
for attempt in $(seq 1 60); do
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$APP_DIR" >>"$LOG" 2>&1; then
        break
    fi
    [ "$attempt" -lt 60 ] || fail "Sau 30 phút vẫn chưa công chứng xong. Câu trả lời của Apple nằm trong $LOG; chạy
  xcodebuild -exportNotarizedApp -archivePath \"$ARCHIVE\" -exportPath \"$APP_DIR\"
  sau, hoặc xem lịch sử trong Organizer của Xcode."
    sleep 30
done
APP="$APP_DIR/$APP_NAME.app"
[ -d "$APP" ] || fail "Bản export đã công chứng không có $APP_NAME.app (xem $LOG)."

fi

xcrun stapler staple "$APP" >>"$LOG" 2>&1 || true
xcrun stapler validate "$APP" || fail "App chưa được đóng dấu phiếu công chứng."
spctl --assess --type execute --verbose=2 "$APP" 2>&1 | tee -a "$LOG" | grep -q "Notarized Developer ID" \
    || fail "Gatekeeper không chấp nhận app (xem $LOG)."
echo "Đã công chứng, đóng dấu và Gatekeeper chấp nhận"

# MARK: 4. DMG

step "Đóng gói DMG"
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$WORK/$DMG_NAME"
# Thứ Gatekeeper kiểm là app bên trong; có chứng chỉ Developer ID trên máy thì ký luôn cả DMG.
if [ -n "$DEV_ID" ]; then
    codesign --sign "$DEV_ID" --timestamp "$WORK/$DMG_NAME"
fi

# MARK: 5. Chữ ký Sparkle và appcast

step "Viết nguồn cập nhật"
NOTES_HTML=$(release_notes_html)
SIGNATURE=$("$SPARKLE_BIN/sign_update" "$WORK/$DMG_NAME")
case "$SIGNATURE" in
    *sparkle:edSignature=*) ;;
    *) fail "sign_update không ký được DMG: $SIGNATURE" ;;
esac
cat >"$WORK/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP_NAME</title>
    <item>
      <title>$APP_NAME $VERSION</title>
      <pubDate>$(LC_ALL=C date -R)</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[
$NOTES_HTML
]]></description>
      <sparkle:fullReleaseNotesLink>https://github.com/$REPO/releases</sparkle:fullReleaseNotesLink>
      <enclosure url="https://github.com/$REPO/releases/download/v$VERSION/$DMG_NAME" type="application/octet-stream" $SIGNATURE />
    </item>
  </channel>
</rss>
EOF

mkdir -p "$DEST"
mv "$WORK/$DMG_NAME" "$WORK/appcast.xml" "$DEST/"
mv "$ARCHIVE" "$DEST/"
mv "$LOG" "$DEST/"
rm -rf "$WORK"
echo "Đã xong, nằm ở $DEST"

fi

# MARK: 6. Release trên GitHub

if ! $PUBLISH; then
    printf '\nChưa phát hành. Muốn phát hành bản này: scripts/release.sh --publish\n'
    printf '(nó phát hành đúng các tệp ở trên, miễn là chưa có commit nào thêm vào)\n'
    exit 0
fi

notes=(--generate-notes)
[ -z "$NOTES_FILE" ] || notes=(--notes-file "$NOTES_FILE")

if $BETA; then
    step "Phát hành v$VERSION dạng beta trên GitHub"
    gh release create "v$VERSION" "$DEST/$DMG_NAME" "$DEST/appcast.xml" \
        --repo "$REPO" --target "$(git -C "$ROOT" rev-parse HEAD)" --prerelease \
        --title "$APP_NAME $VERSION (beta)" "${notes[@]}"
    update_beta_feed "$DEST/appcast.xml"
    echo "Đã phát hành dạng beta: https://github.com/$REPO/releases/tag/v$VERSION"
    echo "Máy nào bật Nhận bản beta sẽ nhận. Thấy ổn thì: scripts/release.sh --promote $VERSION"
    exit 0
fi

step "Phát hành v$VERSION trên GitHub"
# Đẩy thêm chính DMG đó dưới tên DeepClean.dmg, để một link duy nhất luôn tải
# được bản mới nhất (nút tải trong README):
#   https://github.com/$REPO/releases/latest/download/DeepClean.dmg
LATEST_DMG="$DEST/latest/DeepClean.dmg"
mkdir -p "$DEST/latest"
ln -f "$DEST/$DMG_NAME" "$LATEST_DMG"
gh release create "v$VERSION" "$DEST/$DMG_NAME" "$LATEST_DMG" "$DEST/appcast.xml" \
    --repo "$REPO" --target "$(git -C "$ROOT" rev-parse HEAD)" \
    --title "$APP_NAME $VERSION" "${notes[@]}"
echo "Đã phát hành: https://github.com/$REPO/releases/tag/v$VERSION"
update_beta_feed "$DEST/appcast.xml"
echo "Link tải: https://github.com/$REPO/releases/latest/download/DeepClean.dmg"
