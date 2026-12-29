# AgentNotch

在 MacBook 的刘海处显示 Claude Code 和 Codex 的任务状态：运行中、等待授权、已完成。

一个用 Swift 写的原生小程序，没有第三方依赖，不轮询。实测内存约 10 MB，空闲时 CPU 为 0。

<!-- 截图位置：建议放一张刘海显示「运行中」和一张鼠标悬浮展开列表的截图，例如 docs/running.png、docs/hover.png -->

## 特点

- **低占用**：没有任务时面板与刘海完全重合，不画任何东西；状态变化由系统的文件变更通知驱动，没有轮询。无会话 10 分钟后显示程序自动退出，下次有任务时由 hook 自动拉起。
- **事件驱动**：Claude Code 和 Codex 在状态变化时通过 hook 写入一个状态文件，显示程序只在文件变化时刷新。
- **多会话**：多个会话同时运行时，刘海两侧显示工具名和数量；鼠标悬浮可以展开列表，查看每个会话的项目、用时和一句摘要，点击可切回对应的窗口。
- **原生窗口**：面板贴在刘海上，不抢焦点，不出现在程序切换里，全屏应用上方也能显示。

## 状态对照

| 显示状态 | Claude Code | Codex |
|---|---|---|
| 运行中 | `UserPromptSubmit`、`PostToolUse` 等 | `UserPromptSubmit`、`PostToolUse` |
| 等待授权 | `PermissionRequest`、`Elicitation`、`Notification`（权限提示、需要输入） | `PermissionRequest` |
| 已完成 | `Stop` | `Stop` |
| 清除 | `SessionEnd` | `SessionEnd` |

「已完成」显示 15 秒后自动收起。如果会话进程意外退出、没有触发结束事件，显示程序会根据状态文件里记录的进程号发现它已经不在，自动清除。

## 环境要求

- 带刘海的 MacBook，macOS 14 或更高版本（目前只在 macOS 27 上测试过）
- Xcode 或命令行工具（需要 `swiftc`）
- Claude Code、Codex 命令行或 ChatGPT 桌面版（内置 Codex），至少安装其中之一

## 安装

```bash
git clone https://github.com/peilongan/AgentNotch.git agentnotch
cd agentnotch
./build.sh
```

`build.sh` 会编译 AgentNotch.app 并复制到 `/Applications`。如果想装到别的目录，把目录作为参数传入：`./build.sh ~/Applications`。

然后注册 hook（只需执行一次）：

```bash
/Applications/AgentNotch.app/Contents/MacOS/AgentNotch install
```

可以只装其中一个：`AgentNotch install claude` 或 `AgentNotch install codex`。

安装会做两件事：

1. 把 hook 追加到 `~/.claude/settings.json` 和 `~/.codex/hooks.json`。原有的 hook 和其他配置都会保留，修改前会先在同目录生成备份（后缀为 `.bak-时间戳`）。
2. hook 的命令指向安装后的程序路径，之后升级只要重新运行 `./build.sh`，不需要再执行 `install`。

### Claude Code

新开的会话会自动生效，不需要额外操作。

### Codex

Codex 出于安全考虑，要求新增的 hook 必须手动信任后才会执行：

1. 在 Codex 里输入 `/hooks`。
2. 把命令中带有 `AgentNotch` 的 6 个条目逐个设为信任。
3. 重启 Codex；如果用的是 ChatGPT 桌面版，重启 ChatGPT。

如果跳过这一步，Claude Code 的状态可以正常显示，Codex 的不会。

## 验证是否生效

让 Claude Code 或 Codex 跑一个任务，看刘海两侧是否出现工具名和状态。如果没有出现：

```bash
/Applications/AgentNotch.app/Contents/MacOS/AgentNotch status
```

- 有会话状态：hook 已生效，问题在显示上。
- 显示「没有会话状态」：hook 没有触发。Codex 请检查是否已经信任。

## 常用命令

下面的 `AgentNotch` 指 `/Applications/AgentNotch.app/Contents/MacOS/AgentNotch`。

| 命令 | 作用 |
|---|---|
| `AgentNotch status` | 列出当前所有会话的状态 |
| `AgentNotch stat` | 显示显示程序的内存和 CPU 占用 |
| `AgentNotch reset` | 清空所有会话状态，显示异常时使用 |
| `AgentNotch screens` | 输出屏幕和刘海的尺寸，排查显示位置时使用 |
| `AgentNotch install [claude\|codex]` | 注册 hook |
| `AgentNotch uninstall [claude\|codex]` | 移除 hook |

## 卸载

```bash
/Applications/AgentNotch.app/Contents/MacOS/AgentNotch uninstall
rm -rf /Applications/AgentNotch.app
```

`uninstall` 会从两份配置里移除 AgentNotch 的 hook（同样先备份），同步清理 Codex 的信任记录，并删除状态目录 `~/.local/state/agentnotch`。其他工具的 hook 和信任记录不受影响。

## 工作原理

```
Claude Code / Codex ──hook──> AgentNotch hook <工具名>
                                  │  写入 ~/.local/state/agentnotch/sessions/<会话>.json
                                  ▼
                        AgentNotch.app（监听目录变化，刷新刘海面板）
```

- **hook 进程**：hook 触发时读取事件内容，按上表换算成状态，写入对应的会话文件。每次耗时约 10–30 毫秒。如果显示程序没有在运行，hook 会自动把它拉起。
- **显示程序**：用系统的文件变更通知监听状态目录，有变化时重新读取所有会话文件并重绘面板。
- **刘海定位**：通过系统提供的菜单栏左右可用区域计算刘海的位置和宽度，外接显示器不受影响。

整个程序是一个 Swift 源文件（`Sources/main.swift`），同时包含 hook 模式和显示程序。

## 开发

```bash
./build.sh /tmp/AgentNotch-build   # 编译并安装到指定目录
python3 tests/test_install.py /tmp/AgentNotch-build/AgentNotch.app/Contents/MacOS/AgentNotch   # 运行安装/卸载测试
```

测试在临时的用户目录里运行，不会修改真实的 Claude Code 和 Codex 配置。

应用图标在 `icon/` 下：`AppIcon.png` 是 2048×2048 的源图，`AppIcon.icns` 是构建时复制到 .app 里的图标集。`build.sh` 会自动带上图标，找不到 `AppIcon.icns` 时只会给出警告，不影响编译。

## 许可证

[MIT](LICENSE)
