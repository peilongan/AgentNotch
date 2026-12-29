#!/bin/bash
# 编译 AgentNotch.app。用法: ./build.sh [安装目录，默认 /Applications]
#
# 可用环境变量:
#   BUNDLE_ID          应用标识，默认 io.github.peilongan.AgentNotch
#   VERSION            版本号，默认读取 VERSION 文件
#   CODESIGN_IDENTITY  签名身份，默认 "-"（ad-hoc）；填 Developer ID 时启用加固运行时与时间戳
set -euo pipefail
cd "$(dirname "$0")"

APP="build/AgentNotch.app"
BIN="$APP/Contents/MacOS/AgentNotch"
DEST="${1:-/Applications}"
BUNDLE_ID="${BUNDLE_ID:-io.github.peilongan.AgentNotch}"
VERSION="${VERSION:-$(tr -d '[:space:]' < VERSION)}"
SIGN="${CODESIGN_IDENTITY:--}"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "未找到 swiftc，请先安装 Xcode 或命令行工具: xcode-select --install" >&2
  exit 1
fi

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
AGENTNOTCH_VERSION="$VERSION" swiftc -O -framework AppKit -framework CoreServices Sources/main.swift -o "$BIN"
if [ -f icon/AppIcon.icns ]; then
  cp icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
else
  echo "警告: 缺少 icon/AppIcon.icns，构建出的应用没有图标" >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AgentNotch</string>
  <key>CFBundleDisplayName</key><string>AgentNotch</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundleExecutable</key><string>AgentNotch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

if [ "$SIGN" = "-" ]; then
  codesign --force --sign - "$APP"
else
  codesign --force --sign "$SIGN" --options runtime --timestamp --deep "$APP"
  codesign --verify --verbose=2 "$APP" >/dev/null 2>&1 || { echo "签名校验失败" >&2; exit 1; }
fi
echo "built: $(pwd)/$APP"

if [ -d "$DEST" ] && [ -w "$DEST" ]; then
  rm -rf "$DEST/AgentNotch.app"
  cp -R "$APP" "$DEST/AgentNotch.app"
  echo "installed: $DEST/AgentNotch.app"
  echo
  echo "下一步: 注册 hook（只需执行一次）"
  echo "  $DEST/AgentNotch.app/Contents/MacOS/AgentNotch install"
else
  echo "skip install: $DEST 不可写"
  echo "可以用 ./build.sh <可写的目录> 指定安装位置"
fi
