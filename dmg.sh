#!/bin/bash
# 生成可分发的 DMG（内含 AgentNotch.app 与 Applications 快捷方式）。
# 用法: ./dmg.sh [版本号]        版本号默认读取 VERSION 文件
#
# 可用环境变量:
#   CODESIGN_IDENTITY  签名身份，默认 "-"（ad-hoc）。有 Developer ID 时填
#                      "Developer ID Application: <名字> (<TEAMID>)"
#   BUNDLE_ID          应用标识，透传给 build.sh
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-$(tr -d '[:space:]' < VERSION)}"
SIGN="${CODESIGN_IDENTITY:--}"
STAGE="$(pwd)/dist/.stage"
ROOT="$(pwd)/dist/.dmgroot"
OUT="$(pwd)/dist/AgentNotch-${VERSION}.dmg"

command -v hdiutil >/dev/null 2>&1 || { echo "未找到 hdiutil（需要 macOS）" >&2; exit 1; }

rm -rf "$STAGE" "$ROOT" "$OUT"
mkdir -p "$STAGE" "$ROOT"

# 1. 编译到暂存目录，不动 /Applications 里已安装的版本
CODESIGN_IDENTITY="$SIGN" VERSION="$VERSION" ./build.sh "$STAGE" >/dev/null
cp -R "$STAGE/AgentNotch.app" "$ROOT/AgentNotch.app"

# 2. DMG 内容：App + Applications 快捷方式 + 首次安装说明
ln -s /Applications "$ROOT/Applications"
cat > "$ROOT/安装说明.txt" <<'TXT'
AgentNotch 安装说明

1. 把 AgentNotch 图标拖到右侧的 Applications（应用程序）文件夹。
   如果已装过旧版，直接覆盖即可。

2. 首次使用：直接打开 AgentNotch，它会弹出引导窗口，点「注册 hook」即可。
   也可以手动在终端执行一次：
   /Applications/AgentNotch.app/Contents/MacOS/AgentNotch install

   Codex 用户还需要在 Codex 里输入 /hooks，信任带 AgentNotch 的条目，
   然后重启 Codex / ChatGPT 桌面版。Claude Code 无需额外操作。

3. 遇到「Apple 无法验证开发者」提示时，右键点击 App 选「打开」，
   或在终端执行：
   xattr -d com.apple.quarantine /Applications/AgentNotch.app

4. 排查问题：
   /Applications/AgentNotch.app/Contents/MacOS/AgentNotch doctor
   加上 --ui 可以打开图形化诊断窗口。

卸载：先运行 AgentNotch uninstall，再删除 App。
TXT

# 3. 生成压缩的只读磁盘映像
hdiutil create -volname "AgentNotch ${VERSION}" -srcfolder "$ROOT" -ov \
  -format UDZO -fs HFS+ "$OUT" >/dev/null

if [ "$SIGN" != "-" ]; then
  codesign --force --sign "$SIGN" --timestamp "$OUT"
fi

# 4. 挂载回读，确认内容齐全
MP="$(pwd)/dist/.mnt"
hdiutil attach -readonly -nobrowse -mountpoint "$MP" "$OUT" >/dev/null
trap 'hdiutil detach "$MP" >/dev/null 2>&1 || true' EXIT
[ -d "$MP/AgentNotch.app" ] || { echo "DMG 缺少 AgentNotch.app" >&2; exit 1; }
[ -L "$MP/Applications" ] || { echo "DMG 缺少 Applications 快捷方式" >&2; exit 1; }
codesign -v "$MP/AgentNotch.app" || { echo "DMG 内 App 签名校验失败" >&2; exit 1; }
echo "验证通过: $(ls "$MP" | tr '\n' ' ')"
hdiutil detach "$MP" >/dev/null
trap - EXIT

rm -rf "$STAGE" "$ROOT"
echo "dmg: $OUT"
echo "size: $(du -h "$OUT" | cut -f1)  sha256: $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
