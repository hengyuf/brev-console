#!/bin/zsh
# 构建 Brev Console 并安装到 ~/Applications/Brev Console.app
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/Brev Console.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/BrevConsole"
cp Info.plist "$APP/Contents/Info.plist"
[[ -f AppIcon.icns ]] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP" >/dev/null 2>&1
touch "$APP"
echo "built: $APP"
