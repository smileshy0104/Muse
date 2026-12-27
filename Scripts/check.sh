#!/bin/bash
# Bash 3.2, macOS. Optionally check a different copy of the Muse project.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
cd "${1:-$script_dir/..}"
if [[ ! -f Muse.xcodeproj/project.pbxproj || ! -f Sources/MuseCore/Library.swift || ! -f Package.swift ]]; then
  printf '没有在 %s 找到完整的 Muse 工程。\n' "$PWD" >&2
  exit 1
fi
project_dir="$PWD"
report_dir="$PWD/.build/muse-checks"
mkdir -p "$report_dir"
report="$report_dir/summary.txt"
printf 'Muse 验证记录  %s\n工程  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$project_dir" > "$report"
failed=0
partial=0
run_muse_check() {
  local key="$1" label="$2" result
  shift 2
  printf '\n▶ %s\n' "$label"
  if "$@" 2>&1 | /usr/bin/tee "$report_dir/$key.log"; then
    result='通过'
  else
    result='失败'
    failed=1
  fi
  printf '%s  %s  (%s.log)\n' "$result" "$label" "$key" >> "$report"
}

# Respect an explicit full developer directory, then the active Xcode and
# conventional installation locations. Never change xcode-select globally.
selected="$(/usr/bin/env -u DEVELOPER_DIR /usr/bin/xcode-select -p 2>/dev/null || true)"
full_xcode=''
for candidate in "${DEVELOPER_DIR:-}" "$selected" /Applications/Xcode.app "$HOME/Applications/Xcode.app" \
                 /Applications/Xcode*.app "$HOME"/Applications/Xcode*.app
do
  [[ -n "$candidate" ]] || continue
  candidate="${candidate%/}"
  if [[ "$candidate" == *.app ]]; then candidate="$candidate/Contents/Developer"; fi
  if [[ -x "$candidate/usr/bin/xcodebuild" && -d "$candidate/Platforms/MacOSX.platform" ]]; then
    full_xcode="$candidate"
    break
  fi
done
if [[ -n "$full_xcode" ]]; then
  export DEVELOPER_DIR="$full_xcode"
elif [[ -x /Library/Developer/CommandLineTools/usr/bin/swiftc ]]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
else
  printf '未找到 Swift 编译器，请先安装 Xcode 或设置 DEVELOPER_DIR。\n' >&2
  exit 1
fi
# Avoid mixing a shell's SDK override with the selected developer directory.
unset SDKROOT
printf '系统默认目录  %s\n本次工具链  %s\n' "${selected:-未设置}" "$DEVELOPER_DIR" | /usr/bin/tee -a "$report"
run_muse_check project '工程、应用配置与隐私清单语法' /usr/bin/plutil -lint Muse.xcodeproj/project.pbxproj App/Info.plist App/Info-iOS.plist App/PrivacyInfo.xcprivacy App/Muse.entitlements

mac_sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
swift_flags=(-swift-version 5 -parse-as-library -sdk "$mac_sdk" -target "$(/usr/bin/uname -m)-apple-macosx14.0")
run_import_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift App/MusicLibrary.swift \
    "$script_dir/ImportChecks.swift" -o "$report_dir/import-checks" && "$report_dir/import-checks"
}
run_muse_check imports '导入与资料库集成检查' run_import_checks
run_archive_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift App/MusicLibrary.swift \
    "$script_dir/ArchiveChecks.swift" -o "$report_dir/archive-checks" && "$report_dir/archive-checks"
}
run_muse_check archive '资料库备份、合并与音频关联检查' run_archive_checks
run_lyric_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift App/MusicLibrary.swift \
    "$script_dir/LyricChecks.swift" -o "$report_dir/lyric-checks" && "$report_dir/lyric-checks"
}
run_muse_check lyrics 'LRC 解析与歌词保存检查' run_lyric_checks
run_playback_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift App/MusicLibrary.swift \
    "$script_dir/PlaybackChecks.swift" -o "$report_dir/playback-checks" || return 1
  if [[ "${MUSE_NO_AUDIO_OUTPUT:-0}" == 1 ]]; then
    "$report_dir/playback-checks" --no-output
  else
    "$report_dir/playback-checks"
  fi
}
run_muse_check playback '队列与本地播放检查' run_playback_checks
run_reliability_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift App/MusicLibrary.swift \
    "$script_dir/ReliabilityChecks.swift" -o "$report_dir/reliability-checks" || return 1
  if [[ "${MUSE_NO_AUDIO_OUTPUT:-0}" == 1 ]]; then
    "$report_dir/reliability-checks" --no-output
  else
    "$report_dir/reliability-checks"
  fi
}
run_muse_check reliability '续播、自动备份及大资料库检查' run_reliability_checks
run_stage_checks() {
  /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift \
    App/{MusicLibrary,LibraryArt,PlaybackBar,PlayerStage,LyricsView,PhoneControls}.swift "$script_dir/StageChecks.swift" \
    -o "$report_dir/stage-checks" || return 1
  if [[ "${MUSE_RENDER_STAGE:-0}" == 1 && "${MUSE_NO_AUDIO_OUTPUT:-0}" != 1 ]]; then
    "$report_dir/stage-checks" --render
  else
    "$report_dir/stage-checks"
  fi
}
run_muse_check stage '封面取色与沉浸页检查' run_stage_checks
if [[ "${MUSE_NO_AUDIO_OUTPUT:-0}" == 1 ]]; then
  partial=1
  printf '未执行  音频输出检查（MUSE_NO_AUDIO_OUTPUT=1）\n' >> "$report"
fi

if [[ -n "$full_xcode" ]]; then
  /usr/bin/xcodebuild -version || true
  if ! /usr/bin/xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
    printf '请打开 %s，完成许可确认和初始组件安装后再重试。\n' "${full_xcode%/Contents/Developer}" | /usr/bin/tee -a "$report"
  fi
  # Use a separate SwiftPM scratch path so a previous CLT build stays untouched.
  run_muse_check core 'Swift 核心测试（XCTest）' /usr/bin/xcrun --sdk macosx swift test \
    --package-path "$project_dir" --scratch-path "$project_dir/.build/muse-xcode-tests"
  run_muse_check macos 'Mac 构建' /usr/bin/xcodebuild -quiet -project Muse.xcodeproj -scheme Muse \
    -configuration Debug -destination 'platform=macOS' -derivedDataPath "$project_dir/DerivedData" CODE_SIGNING_ALLOWED=NO build
  if /usr/bin/xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
    run_muse_check ios 'iPhone 模拟器构建' /usr/bin/xcodebuild -quiet -project Muse.xcodeproj -scheme Muse \
      -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath "$project_dir/DerivedData" CODE_SIGNING_ALLOWED=NO build
  else
    partial=1
    printf '未执行  iPhone 模拟器构建。请在 Xcode 的 Settings → Components 中安装 iOS 平台支持。\n' >> "$report"
  fi
else
  partial=1
  printf '常用目录中没有找到可用的完整 Xcode，本次执行独立 Swift 检查。\n'
  run_muse_smoke() {
    /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" Sources/MuseCore/*.swift \
      "$script_dir/CoreSmoke.swift" -o "$report_dir/muse-smoke" && "$report_dir/muse-smoke"
  }
  run_muse_check smoke '核心逻辑冒烟检查（不依赖 XCTest）' run_muse_smoke
  run_muse_check typecheck 'Mac 源码类型检查' /usr/bin/xcrun --sdk macosx swiftc "${swift_flags[@]}" \
    -module-name Muse -typecheck Sources/MuseCore/*.swift App/*.swift
  printf '未执行  XCTest、Xcode Mac 构建、iPhone 模拟器构建。需要完整 Xcode。\n' >> "$report"
  printf '若 Xcode 安装在其他目录，可用 DEVELOPER_DIR="/实际路径/Xcode.app/Contents/Developer" 指定。\n' >> "$report"
fi
printf '\n'
cat "$report"
printf '详细记录位于 %s\n' "$report_dir"
if [[ "$failed" -ne 0 || "$partial" -ne 0 ]]; then
  printf '重试命令\n/bin/bash %q %q\n' "$script_dir/check.sh" "$project_dir"
  if [[ "$failed" -ne 0 ]]; then exit 1; fi
  exit 2
fi
