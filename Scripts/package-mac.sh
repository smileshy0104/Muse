#!/bin/bash
# Ad-hoc signed RC for testing. Does not perform Developer ID signing or notarization.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/build-mac.sh
app="$PWD/.build/Muse.app"
info="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$info")
channel=$(plutil -extract MuseChannel raw -o - "$info")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$channel" =~ ^rc\.[0-9]+$ ]] || { echo '只打包候选版本。' >&2; exit 1; }
[[ $(plutil -extract CFBundleIdentifier raw -o - "$info") == local.muse.personal.dev ]]
arch=$(uname -m)
name="Muse-$version-$channel-macOS-$arch"
output="$PWD/.build/releases"
mkdir -p "$output"
stage=$(mktemp -d "$PWD/.build/dmg.XXXXXXXX")
mount="$stage/mount"
attached=0
cleanup() {
  if [[ $attached == 1 ]]; then
    hdiutil detach "$mount" -quiet || { echo "请手动推出 $mount" >&2; return; }
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/image" "$mount"
ditto "$app" "$stage/image/Muse.app"
cp Docs/QuickStart.txt Docs/Privacy.txt "$stage/image/"
ln -s /Applications "$stage/image/Applications"
# Package the app and two public guides only. Refuse unexpected files in the bundle.
if find "$stage/image/Muse.app" -type f ! -name Muse ! -name Info.plist ! -name CodeResources ! -name Muse.icns ! -name PrivacyInfo.xcprivacy ! -name BiliAudio.js ! -name mark.png ! -name 'print[0-6].jpg' -print | grep -q .; then
  echo '应用包中存在未列入发布清单的文件。' >&2; exit 1
fi
hdiutil create -quiet -volname "Muse $version-$channel" -srcfolder "$stage/image" -fs HFS+ -format UDZO "$stage/$name.dmg"
hdiutil verify -quiet "$stage/$name.dmg"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$stage/$name.dmg"
attached=1
codesign --verify --strict --verbose=2 "$mount/Muse.app"
cmp "$info" "$mount/Muse.app/Contents/Info.plist"
cmp App/PrivacyInfo.xcprivacy "$mount/Muse.app/Contents/Resources/PrivacyInfo.xcprivacy"
cmp App/BiliAudio.js "$mount/Muse.app/Contents/Resources/BiliAudio.js"
cmp Docs/QuickStart.txt "$mount/QuickStart.txt"
cmp Docs/Privacy.txt "$mount/Privacy.txt"
[[ $(readlink "$mount/Applications") == /Applications ]]
hdiutil detach -quiet "$mount"
attached=0
(cd "$stage" && shasum -a 256 "$name.dmg" > "$name.dmg.sha256")
mv "$stage/$name.dmg" "$stage/$name.dmg.sha256" "$output/"
(cd "$output" && shasum -a 256 -c "$name.dmg.sha256")
printf '预发布测试版，临时签名、未经公证：\n%s/%s.dmg\n' "$output" "$name"
