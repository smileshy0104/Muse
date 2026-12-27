#!/bin/bash
# Local Apple Silicon / Intel development build, independent of Xcode signing.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Muse.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/Muse.iconset"
cp -R App/Artwork "$app/Contents/Resources/"
cp App/PrivacyInfo.xcprivacy "$app/Contents/Resources/"
cp App/BiliAudio.js "$app/Contents/Resources/"
cp App/Assets.xcassets/AppIcon.appiconset/icon_*.png "$stage/Muse.iconset/"
iconutil -c icns "$stage/Muse.iconset" -o "$app/Contents/Resources/Muse.icns"
version="$(awk '/^MARKETING_VERSION = / {print $3}' Muse.xcconfig)"
minimum="$(awk '/^MACOSX_DEPLOYMENT_TARGET = / {print $3}' Muse.xcconfig)"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -target "$(uname -m)-apple-macosx$minimum" \
  -module-name Muse Sources/MuseCore/*.swift App/*.swift -o "$app/Contents/MacOS/Muse"
info="$app/Contents/Info.plist"
plutil -create xml1 "$info"
plutil -insert CFBundleIdentifier -string local.muse.personal.dev "$info"
plutil -insert CFBundleName -string Muse "$info"
plutil -insert CFBundleIconFile -string Muse.icns "$info"
plutil -insert CFBundleExecutable -string Muse "$info"
plutil -insert CFBundlePackageType -string APPL "$info"
plutil -insert CFBundleShortVersionString -string "$version" "$info"
channel="$(awk '/^MUSE_CHANNEL = / {print $3}' Muse.xcconfig)"
plutil -insert MuseChannel -string "$channel" "$info"
plutil -insert CFBundleVersion -string "$(awk '/^CURRENT_PROJECT_VERSION = / {print $3}' Muse.xcconfig)" "$info"
plutil -insert LSMinimumSystemVersion -string "$minimum" "$info"
plutil -insert CFBundleDevelopmentRegion -string zh-Hans "$info"
plutil -insert NSPrincipalClass -string NSApplication "$info"
rights="$stage/Muse.entitlements"
plutil -create xml1 "$rights"
for key in app-sandbox network.client files.user-selected.read-write; do
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.$key bool true" "$rights"
done
codesign --sign - --entitlements "$rights" "$app"
codesign --verify --strict "$app"
if [[ -e .build/Muse.app ]]; then mv .build/Muse.app "$stage/previous.app"; fi
if ! mv "$app" .build/Muse.app; then
  if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" .build/Muse.app; fi
  exit 1
fi
if /usr/bin/pgrep -x Muse >/dev/null; then
  printf 'Muse 正在运行。请先保存正在编辑的内容，按 ⌘Q 退出旧进程，再打开新版。\n'
fi
printf 'Muse %s 已构建。\nopen "%s/.build/Muse.app"\n' "$version${channel:+-$channel}" "$PWD"
