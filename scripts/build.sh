#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModulesCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
flags=(-c release -debug-info-format none --cache-path .build/cache "$@")
swift build "${flags[@]}" --product ScreenAssistant
bin=$(swift build "${flags[@]}" --show-bin-path)
app="$PWD/dist/Screen Assistant.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/ScreenAssistant" "$app/Contents/MacOS/ScreenAssistant"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/ScreenAssistant.icns "$app/Contents/Resources/ScreenAssistant.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
