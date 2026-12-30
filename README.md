# AgentNotch

在 MacBook 的刘海处显示 Claude Code 和 Codex 的任务状态：运行中、等待授权、已完成。

一个用 Swift 写的原生小程序，没有第三方依赖，不轮询。实测内存约 10 MB，空闲时 CPU 为 0。

<!-- 截图位置：建议放一张刘海显示「运行中」和一张鼠标悬浮展开列表的截图，例如 docs/running.png、docs/hover.png -->

## 特点

- **低占用**：没有任务时面板与刘海完全重合，不画任何东西；状态变化由系统的文件变更通知驱动，没有轮询。无会话 10 分钟后显示程序自动退出，下次有任务时由 hook 自动拉起。
- **事件驱动**：Claude Code 和 Codex 在状态变化时通过 hook 写入一个状态文件，显示程序只在文件变化时刷新。
- **多会话**：多个会话同时运行时，刘海两侧显示工具名和数量；鼠标悬浮可以展开列表，查看每个会话的项目、用时和一句摘要，点击可切回对应的窗口；列表底部有「操作与诊断…」入口。
- **操作页面**：所有命令行操作都能在图形界面里点按完成——注册/移除 hook、查看会话状态与资源占用、清空状态、诊断报告、屏幕信息、选择显示屏幕等，输出与终端完全一致，不需要开终端记命令。
- **诊断**：`doctor` 命令和操作与诊断窗口共用同一套检查逻辑，能看出 hook 有没有注册、Codex 有没有信任、刘海几何和显示程序状态，异常时可以直接点按钮修复。
- **原生窗口**：面板贴在刘海上，不抢焦点，不出现在程序切换里，全屏应用上方也能显示。
- **首次运行引导**：首次启动时如果检测到装了 Claude Code / Codex 但两边都没有注册 AgentNotch 的 hook，会自动打开诊断窗口并提示点「注册 hook」，不再静默无反应。
- **无刘海 Mac 也能用**：检测不到带刘海的屏幕时不画「假刘海」，改用菜单栏图标 + 「名称 · 状态」文字；左键点图标弹出会话列表，右键才是「操作与诊断…」入口。
- **多块刘海屏**：有多块带刘海的屏幕时，悬浮列表底部有「显示屏幕：<当前> ▾」一行，点击展开列出所有带刘海的屏和「跟随主屏（自动）」，选一项即切换并记住；也可以用命令 `AgentNotch display` 查看/设置，或在诊断窗口里单选。
- **覆盖升级自动接管**：新版启动时如果发现旧版本还在运行，会结束旧进程并接管；同版本已经在跑时第二次启动会直接退出，不会出现两个面板。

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

### 从 DMG 安装（分发用）

从 [Releases](https://github.com/peilongan/AgentNotch/releases) 下载 `AgentNotch-<版本>.dmg`，打开后把 AgentNotch 拖进 Applications 即可，随后按下面的「注册 hook」执行一次。DMG 里附有「安装说明.txt」。

### 从源码编译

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
可以只装其中一个：`AgentNotch install claude` 或 `AgentNotch install codex`。这一步也可以不做命令行：打开操作页面点「注册 hook」（作用范围下拉可选只装其中一个），首次运行引导窗口里也有同样的按钮。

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
- 显示「没有会话状态」：hook 没有触发，运行 `AgentNotch doctor`（或点操作页的「诊断报告」）看是注册问题还是 Codex 没信任。

如果屏幕上没有刘海（比如老款 MacBook、外接显示器），面板不会显示，状态改由菜单栏图标旁的文字呈现。

## 操作页面

点刘海悬浮列表底部的「操作与诊断…」，或**右键**菜单栏图标选「操作与诊断…」，或运行 `AgentNotch doctor --ui`，会打开「AgentNotch 操作与诊断」窗口。左键菜单栏图标只显示会话列表，不再直接出现设置入口。窗口顶部有两个分页：

- **操作**（界面入口默认打开）：把所有命令行操作做成按钮，点一下即执行，下面「输出」区原样显示命令回显和终端输出，可复制、可清空。
- **诊断**：检查结果与修复按钮，和 `doctor` 命令共用同一套逻辑。

操作页的按钮分组：

| 分组 | 按钮 | 等价命令 |
|---|---|---|
| 安装与配置 | 注册 hook、移除 hook、重启显示程序、清空状态 | `install` / `uninstall` / `reset` |
| 状态与查看 | 会话状态、资源占用、诊断报告、屏幕几何、屏幕列表、屏幕列表 JSON、命令帮助、打开诊断页 | `status` / `stat` / `doctor` / `screens` / `display` / `display --json` / `help` |
| 显示屏幕 | 下拉选择带刘海的屏 → 应用到所选屏幕；跟随主屏（自动） | `display <名称>` / `display auto` |
| 其他 | 打开状态目录、复制 /hooks 指引、复制诊断报告、hook 事件说明 | — |

补充说明：

- 「install / uninstall 作用范围」下拉可选全部 / 仅 Claude Code / 仅 Codex，等价于 `install claude`、`uninstall codex` 这类带工具参数的命令。
- 「移除 hook」「清空状态」会先弹确认框；执行 `stat` 采样约 5 秒，按钮会暂时禁用，不卡界面。
- `AgentNotch hook <claude|codex>` 由编辑器通过标准输入调用，不能在界面里手动执行，操作页有「hook 事件说明」按钮解释这一点。
- `doctor --ui` 从这个窗口本身打开，默认停在「诊断」页；界面入口默认停在「操作」页。

## 常用命令

下面的 `AgentNotch` 指 `/Applications/AgentNotch.app/Contents/MacOS/AgentNotch`。每一条都能在操作页面里点按执行。

| 命令 | 作用 | 操作页面 |
|---|---|---|
| `AgentNotch status` | 列出当前所有会话的状态 | 会话状态 |
| `AgentNotch stat` | 显示显示程序的内存和 CPU 占用 | 资源占用 |
| `AgentNotch reset` | 清空所有会话状态，显示异常时使用 | 清空状态 |
| `AgentNotch doctor` | 输出诊断报告，有异常时退出码为 1 | 诊断报告 |
| `AgentNotch doctor --ui` | 打开操作与诊断窗口（停在诊断页） | 打开诊断页 |
| `AgentNotch screens` | 输出屏幕和刘海的尺寸，排查显示位置时使用 | 屏幕几何 |
| `AgentNotch display` | 列出带刘海的屏幕，并标出当前显示的是哪块 | 屏幕列表 / 屏幕列表 JSON |
| `AgentNotch display 2` | 指定显示在第 2 块带刘海的屏（编号、屏幕名、`main`、`auto` 均可） | 显示屏幕下拉 + 应用到所选屏幕 |
| `AgentNotch install [claude\|codex]` | 注册 hook | 注册 hook（配合作用范围下拉） |
| `AgentNotch uninstall [claude\|codex]` | 移除 hook | 移除 hook（配合作用范围下拉） |
| `AgentNotch help` | 输出命令帮助 | 命令帮助 |

## 多屏显示

带上外接屏后，带上刘海的屏幕可能不止一块。AgentNotch 默认显示在带刘海的主屏上；要换一块：

- 鼠标悬浮到刘海，点列表底部的「显示屏幕：… ▾」，在展开的屏幕列表里选。
- 或者在操作页面「显示屏幕」下拉里选一块，点「应用到所选屏幕」；点「跟随主屏（自动）」恢复自动。
- 或者用命令行：

```bash
AgentNotch display              # 列出带刘海的屏幕，标出当前显示的是哪块
AgentNotch display 2            # 显示在编号 2 的屏
AgentNotch display "内置屏幕"    # 按屏幕名称（AgentNotch display 里显示的名字）
AgentNotch display main         # 显示在带刘海的主屏
AgentNotch display auto         # 恢复自动（带刘海的主屏优先）
```

- 选择保存在 `~/.local/state/agentnotch/screen.txt`，重启后仍然有效；插拔显示器后如果原屏幕不在了，会自动回退到带刘海的主屏。
- 「诊断」页里也有单选项（多块刘海屏时出现）。

## 诊断

换一台电脑、或刘海没有反应时，先跑一次诊断：

```bash
/Applications/AgentNotch.app/Contents/MacOS/AgentNotch doctor
```

它会检查：系统版本与刘海尺寸、应用与版本、显示程序是否运行及内存、Claude Code 和 Codex 的 hook 是否注册且命令路径有效、Codex 的 6 个 hook 是否已被信任、状态文件与最近一次事件。有异常时给出对应的处理建议，退出码为 1，方便脚本判断。

也可以用 `AgentNotch doctor --ui` 打开操作与诊断窗口，在刘海悬浮列表底部点「操作与诊断…」，或右键菜单栏图标选「操作与诊断…」。「诊断」页除了显示同样的结果，还能直接操作：刷新、重新注册 hook、清空状态、重启显示程序、打开状态目录、复制诊断报告、复制 `/hooks` 指引；「操作」页则把全部命令行都做成了按钮。

Codex 的信任动作本身无法代做：仍然需要在 Codex 里输入 `/hooks` 逐个确认，然后重启 Codex 或 ChatGPT 桌面版。窗口里的「复制 /hooks 指引」按钮会复制这段说明。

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
- **刘海定位**：通过系统提供的菜单栏左右可用区域计算刘海的位置和宽度，外接显示器不受影响；没有带刘海的屏时自动退到菜单栏模式。

整个程序是一个 Swift 源文件（`Sources/main.swift`），同时包含 hook 模式、显示程序和操作与诊断窗口。CLI 入口与操作页面共用同一个命令分发函数 `runCLICommand`，所以两者行为完全一致。

### 项目结构

这是一个「脚本构建」的项目，没有 `Package.swift` 或 `.xcodeproj`：`build.sh` 直接用 `swiftc` 编译源文件并组装出标准的 `.app` bundle（Info.plist、图标、签名），`dmg.sh` 再把 bundle 装进 DMG。这样不需要 Xcode 工程文件，也不引入 SwiftPM 的产物目录；代价是不能用 Xcode 的断点调试和 XCTest。

| 文件 | 作用 |
|---|---|
| `Sources/main.swift` | 全部 Swift 源码 |
| `build.sh` | 编译并组装 `.app`，可选安装到指定目录 |
| `dmg.sh` | 生成可分发的 DMG |
| `VERSION` | 版本号，`build.sh` 与 `dmg.sh` 共用 |
| `icon/` | 图标源图与图标集 |
| `tests/test_install.py` | 安装/卸载的端到端测试 |

### 首次运行引导

首次启动时，如果存在 `~/.claude/settings.json` 或 `~/.codex/hooks.json`，但里面一条 AgentNotch 的 hook 都没有，程序会自动打开「AgentNotch 开始使用」窗口（操作与诊断窗口的引导形态，停在诊断页），点「注册 hook」即可完成注册；两边都没装工具时不会弹窗打扰。

## 开发

```bash
./build.sh /tmp/AgentNotch-build   # 编译并安装到指定目录
python3 tests/test_install.py /tmp/AgentNotch-build/AgentNotch.app/Contents/MacOS/AgentNotch   # 运行安装/卸载测试
```

测试在临时的用户目录里运行，不会修改真实的 Claude Code 和 Codex 配置。其中 `--test-actions` 会校验操作页面的命令清单覆盖 `help` 里的每一条命令、且输出捕获可用；`--test-ui` 会打开操作页模拟点一次按钮并校验分页控件可点击（会短暂弹出窗口，不进测试脚本），`--test-menu` 校验左键菜单不含设置项、右键菜单只有「操作与诊断…」。

### 打 DMG 包

```bash
./dmg.sh              # 版本号读 VERSION
./dmg.sh 0.2.0        # 也可临时指定
```

产物在 `dist/AgentNotch-<版本>.dmg`，包含一个带签名和图标的 `AgentNotch.app`、`Applications` 快捷方式和「安装说明.txt」。脚本会挂载回读校验内容后自动卸载，不会改动 `/Applications` 里已安装的版本。

默认用 ad-hoc 签名（`-`）。从网络下载的 DMG 会被 Gatekeeper 标记隔离，用户需右键「打开」或执行 `xattr -d com.apple.quarantine /Applications/AgentNotch.app`。若已有 Developer ID，可这样打包：

```bash
CODESIGN_IDENTITY="Developer ID Application: <名字> (<TEAMID>)" ./dmg.sh
```

此时会启用加固运行时与时间戳，并对 DMG 本身签名，之后还需用 `notarytool` 公证并 staple 才能免提示安装。

想要带背景图和自定义图标位置的精美 DMG，可以用 `brew install create-dmg` 替代 `dmg.sh`（当前脚本只做最小可用版本）。

应用图标在 `icon/` 下：`AppIcon.png` 是 2048×2048 的源图，`AppIcon.icns` 是构建时复制到 .app 里的图标集。`build.sh` 会自动带上图标，找不到 `AppIcon.icns` 时只会给出警告，不影响编译。

## 许可证

[MIT](LICENSE)
