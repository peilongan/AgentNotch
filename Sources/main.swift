import AppKit
import CoreServices
import Foundation

// MARK: - 共享常量

let Home = FileManager.default.homeDirectoryForCurrentUser.path
let StateDir = Home + "/.local/state/agentnotch"
let SessionsDir = StateDir + "/sessions"
let PidFile = StateDir + "/app.pid"
/// 用户选择的显示屏幕，内容是屏幕编号（1、2…）或 screen.txt 里保存的名称。
/// 只有一块带刘海的屏时不需要它；可用 `AgentNotch display [目标]` 或诊断窗口设置。
let ScreenPrefFile = StateDir + "/screen.txt"

/// 某块屏的刘海几何；没有刘海或 macOS 没给出可用区域时返回 nil
func notchMetrics(_ screen: NSScreen) -> (w: CGFloat, h: CGFloat)? {
    guard screen.safeAreaInsets.top > 0 else { return nil }
    guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
          right.minX > left.maxX else { return nil }
    return (right.minX - left.maxX, screen.safeAreaInsets.top)
}

/// 所有带刘海的屏，按系统顺序
func notchedScreens() -> [NSScreen] {
    NSScreen.screens.filter { notchMetrics($0) != nil }
}

/// 解析 `display` 命令的目标：编号（1 起）、名称（localizedName）、`main`/`primary`、`auto`/`reset`
/// 返回 (屏幕, 错误信息)。成功时屏幕为 nil 表示恢复自动选择
func resolveScreenTarget(_ arg: String) -> (screen: NSScreen?, error: String?) {
    let notched = notchedScreens()
    let a = arg.trimmingCharacters(in: .whitespacesAndNewlines)
    if a.isEmpty || a == "auto" || a == "reset" || a == "默认" || a == "自动" { return (nil, nil) }
    if a == "main" || a == "primary" || a == "主屏" {
        if !FakeScreenNames.isEmpty {
            let fn = FakeScreenNames[0]
            return (NSScreen.screens.first { $0.localizedName == (screenAlias[fn] ?? fn) }, nil)
        }
        return (NSScreen.main.flatMap { notchMetrics($0) != nil ? $0 : nil }, nil)
    }
    // 测试模式下按假屏幕名称解析；别名表里没有对应真实屏幕的假名直接拒绝
    if !FakeScreenNames.isEmpty {
        let fakeName: String?
        if let n = Int(a) {
            guard n >= 1 && n <= FakeScreenNames.count else { return (nil, "屏幕编号超出范围：当前带刘海的屏共 \(FakeScreenNames.count) 块") }
            fakeName = FakeScreenNames[n - 1]
        } else if FakeScreenNames.contains(a) {
            fakeName = a
        } else {
            fakeName = nil
        }
        if let fn = fakeName {
            let realName = screenAlias[fn]
            if realName == nil && !NSScreen.screens.contains(where: { $0.localizedName == fn }) {
                return (nil, "测试模式下假屏幕「\(fn)」没有对应的真实屏幕别名（设置 AGENTNOTCH_SCREEN_ALIAS）")
            }
            return (NSScreen.screens.first { $0.localizedName == (realName ?? fn) }, nil)
        }
        return (nil, "找不到带刘海的屏幕「\(a)」；用 AgentNotch display 查看可用屏幕")
    }
    if let n = Int(a) {
        guard n >= 1 && n <= notched.count else { return (nil, "屏幕编号超出范围：当前带刘海的屏共 \(notched.count) 块") }
        return (notched[n - 1], nil)
    }
    if let hit = notched.first(where: { $0.localizedName == a }) { return (hit, nil) }
    return (nil, "找不到带刘海的屏幕「\(a)」；用 AgentNotch display 查看可用屏幕")
}

/// 当前应该显示在哪块屏上：
/// 1. 用户在诊断窗口或 `AgentNotch display` 里选过、且仍带刘海的屏
/// 2. 带刘海的主屏
/// 3. 第一块带刘海的屏
/// 都没有时返回 nil，调用方据此进入「无刘海」降级
func targetNotchedScreen() -> NSScreen? {
    let notched = notchedScreens()
    guard !notched.isEmpty else { return nil }
    let pref = ((try? String(contentsOfFile: ScreenPrefFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let effective = screenAlias[pref] ?? pref
    if !effective.isEmpty, notched.contains(where: { $0.localizedName == effective }) {
        if effective == "main" || effective == "primary" { return NSScreen.main.flatMap { notchMetrics($0) != nil ? $0 : nil } ?? notched[0] }
        if let hit = notched.first(where: { $0.localizedName == effective }) { return hit }
    }
    return notched.first(where: { $0 == NSScreen.main }) ?? notched[0]
}

/// 保存屏幕选择：传入屏幕时写它的名称；nil 表示跟随主屏（删除偏好）。
func saveScreenPref(_ screen: NSScreen?) {
    try? FileManager.default.createDirectory(atPath: StateDir, withIntermediateDirectories: true)
    if let sc = screen {
        try? sc.localizedName.write(toFile: ScreenPrefFile, atomically: true, encoding: .utf8)
    } else {
        try? FileManager.default.removeItem(atPath: ScreenPrefFile)
    }
    notifyLayoutChange()
}

/// 通知正在运行的显示程序重新布局（没有运行时什么也不做）
func notifyLayoutChange() {
    if let pid = displayPid() { kill(pid_t(pid), SIGUSR1) }
}

struct Session: Codable {
    var tool: String      // claude | codex
    var session: String
    var state: String     // running | waiting | ask | done
    var project: String
    var cwd: String
    var pid: Int          // agent 进程，用于判断会话是否还活着
    var since: Double      // 本轮开始时间
    var t: Double          // 最后更新时间
    var detail: String
    var error: Bool
}

func sanitize(_ s: String) -> String {
    let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    return String(String(s.unicodeScalars.filter { ok.contains($0) }.map(Character.init)).prefix(80))
}

func sessionFile(_ id: String) -> String { SessionsDir + "/" + sanitize(id) + ".json" }

func readSession(_ path: String) -> Session? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? JSONDecoder().decode(Session.self, from: data)
}

func writeSession(_ s: Session, to path: String) {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: SessionsDir, withIntermediateDirectories: true)
    guard let data = try? JSONEncoder().encode(s) else { return }
    let tmp = path + ".tmp-\(getpid())"
    if (try? data.write(to: URL(fileURLWithPath: tmp))) != nil { rename(tmp, path) }
}

func processAlive(_ pid: Int) -> Bool { pid > 1 && kill(pid_t(pid), 0) == 0 }

func procPath(_ pid: Int) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = buf.withUnsafeMutableBufferPointer { proc_pidpath(pid_t(pid), $0.baseAddress, UInt32($0.count)) }
    return n > 0 ? String(cString: buf) : nil
}

func parentPid(_ pid: Int) -> Int {
    var info = proc_bsdinfo()
    let n = withUnsafeMutableBytes(of: &info) {
        proc_pidinfo(pid_t(pid), PROC_PIDTBSDINFO, 0, $0.baseAddress, Int32(MemoryLayout<proc_bsdinfo>.size))
    }
    return n == Int32(MemoryLayout<proc_bsdinfo>.size) ? Int(info.pbi_ppid) : 0
}

let shellNames: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "-bash", "-zsh", "-sh"]

/// hook 由 agent 通过 shell 启动，跳过 shell 找到真正的 agent 进程
func agentPid() -> Int {
    var pid = Int(getppid())
    for _ in 0..<6 {
        if let path = procPath(pid) {
            let name = (path as NSString).lastPathComponent
            if !shellNames.contains(name) { return pid }
        }
        let p = parentPid(pid)
        if p <= 1 { break }
        pid = p
    }
    return Int(getppid())
}

// MARK: - hook 模式：读取 stdin 的 hook JSON，写入状态文件

/// 启动一个 .app（不阻塞、不等待）
func launchApp(at path: String, arguments: [String] = []) {
    guard path.hasSuffix(".app") else { return }
    var args: [String] = ["/usr/bin/open", "-g", "-n"]
    if !arguments.isEmpty { args += ["--args"] + arguments }
    args.append(path)
    var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
    defer { cargs.forEach { free($0) } }
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setpgroup(&attr, 0)
    posix_spawnp(nil, "/usr/bin/open", &attr, nil, &cargs, nil)
    posix_spawnattr_destroy(&attr)
}

/// 通过可执行文件路径读取其版本号（读所在 bundle 的 Info.plist），用于判断旧实例是否是同一版本
func pathVersion(_ exePath: String) -> String? {
    let contents = (exePath as NSString).deletingLastPathComponent
    if let v = Bundle(path: contents)?.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty { return v }
    // 兜底：直接读 Info.plist 里的 CFBundleShortVersionString 文本
    guard let xml = try? String(contentsOfFile: ((contents as NSString).deletingLastPathComponent) + "/Info.plist", encoding: .utf8),
          let r1 = xml.range(of: "<key>CFBundleShortVersionString</key>"),
          let r2 = xml.range(of: "<string>", range: r1.upperBound..<xml.endIndex),
          let r3 = xml.range(of: "</string>", range: r2.upperBound..<xml.endIndex) else { return nil }
    return String(xml[r2.upperBound..<r3.lowerBound])
}

/// 显示程序没有在运行（或版本不同）时把它拉起来。
/// - 同一路径同一版本已在运行：什么都不做
/// - 不同路径或不同版本（覆盖升级后仍跑着旧进程）：结束旧实例再拉起新版，让它接管
/// 新实例启动时（AppDelegate.becomePrimary）还会再检查一次，处理「新版先启动、旧版后退出」的竞争。
func ensureAppRunning() {
    let selfPath = Bundle.main.bundlePath
    if let txt = try? String(contentsOfFile: PidFile, encoding: .utf8),
       let pid = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
       processAlive(pid), let oldPath = procPath(pid), oldPath.hasSuffix("AgentNotch") {
        if oldPath == selfPath + "/Contents/MacOS/AgentNotch", pathVersion(oldPath) == Version { return }
        kill(pid_t(pid), SIGTERM)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && processAlive(pid) { Thread.sleep(forTimeInterval: 0.1) }
        if processAlive(pid) { kill(pid_t(pid), SIGKILL) }
    }
    launchApp(at: selfPath)
}

func oneLine(_ s: String, _ max: Int) -> String {
    let joined = s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    return String(joined.prefix(max))
}

func runHook(tool: String) -> Int32 {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty,
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return 0 }
    let event = (obj["hook_event_name"] as? String) ?? (obj["event_name"] as? String) ?? (obj["event"] as? String) ?? ""
    var session = ""
    for key in ["session_id", "thread_id", "thread-id", "conversation_id"] {
        if let v = obj[key] as? String, !v.isEmpty { session = v; break }
    }
    if session.isEmpty { session = "pid-\(Int(getppid()))" }
    let path = sessionFile(session)
    let now = Date().timeIntervalSince1970
    let cwd = obj["cwd"] as? String ?? FileManager.default.currentDirectoryPath
    let existing = readSession(path)
    var state = ""
    var detail = ""
    var isError = false

    switch event {
    case "SessionEnd":
        try? FileManager.default.removeItem(atPath: path)
        return 0
    case "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "ElicitationResult", "SubagentStart":
        state = "running"
        let input = obj["tool_input"] as? [String: Any]
        if event.hasPrefix("PostToolUse"), let name = obj["tool_name"] as? String {
            detail = oneLine((input?["description"] as? String) ?? (input?["command"] as? String) ?? name, 80)
        }
    case "PermissionRequest", "Elicitation":
        state = "waiting"
        let input = obj["tool_input"] as? [String: Any]
        let name = obj["tool_name"] as? String ?? "操作"
        let brief = (input?["description"] as? String) ?? (input?["command"] as? String) ?? (obj["message"] as? String) ?? ""
        detail = oneLine(brief.isEmpty ? name : "\(name): \(brief)", 90)
    case "Notification":
        let type = (obj["notification_type"] as? String) ?? (obj["type"] as? String) ?? ""
        let message = obj["message"] as? String ?? ""
        let low = message.lowercased()
        if type == "idle_prompt" || (type.isEmpty && !low.contains("permission") && !low.contains("input")) { return 0 }
        state = "waiting"
        detail = oneLine(message, 90)
    case "Stop", "StopFailure", "Interrupt":
        isError = event == "StopFailure"
        let last = ((obj["last_assistant_message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        state = "done"
        detail = isError ? "这一轮因错误中断" : oneLine(last, 90)
    default:
        return 0
    }

    let active = ["running", "waiting", "ask"]
    let since = (existing.map { active.contains($0.state) && state != "done" } ?? false) ? existing!.since : now
    let s = Session(tool: tool, session: session, state: state, project: (cwd as NSString).lastPathComponent,
                    cwd: cwd, pid: agentPid(), since: since, t: now, detail: detail, error: isError)
    writeSession(s, to: path)
    ensureAppRunning()
    return 0
}

// MARK: - 辅助命令

func runStatus() -> Int32 {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: SessionsDir)) ?? []
    if files.isEmpty { print("没有会话状态") }
    for f in files.sorted() where f.hasSuffix(".json") {
        if let s = readSession(SessionsDir + "/" + f) {
            let age = Int(Date().timeIntervalSince1970 - s.t)
            print("\(s.tool)\t\(s.state)\t\(s.project)\tpid=\(s.pid) alive=\(processAlive(s.pid))\t\(age)s前\t\(s.detail.prefix(50))")
        }
    }
    return 0
}

/// `AgentNotch display [屏幕]`：查看或设置显示屏幕
func runDisplay(_ arg: String?, json: Bool = false) -> Int32 {
    let notched = notchedScreens()
    let fake = !FakeScreenNames.isEmpty
    if let arg = arg {
        let (screen, err) = resolveScreenTarget(arg)
        if let e = err { print("✗ \(e)"); return 2 }
        if arg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || arg == "auto" || arg == "reset" || arg == "自动" || arg == "默认" {
            saveScreenPref(nil)
            print("已恢复自动选择（带刘海的主屏优先）")
        } else {
            saveScreenPref(screen)
            let real = screen?.localizedName ?? ""
            // 多个假名可能映射到同一真实屏：按参数形式还原显示名（编号 / 名称 / main）
            var shown = real
            if fake {
                let a = arg.trimmingCharacters(in: .whitespacesAndNewlines)
                if a == "main" || a == "primary" || a == "主屏" { shown = FakeScreenNames[0] }
                else if FakeScreenNames.contains(a) { shown = a }
                else if let n = Int(a), n >= 1, n <= FakeScreenNames.count { shown = FakeScreenNames[n - 1] }
                else { shown = screenAlias[real] ?? real }
            }
            print("已设置显示屏幕：\(shown)")
        }
        if displayPid() == nil { print("（显示程序没有在运行，下次启动时生效）") }
        return 0
    }
    let cur = targetNotchedScreen()
    if fake {
        // 测试模式下用假屏幕名称描述；当前选中项由别名映射推断
        let names = FakeScreenNames
        let pref = ((try? String(contentsOfFile: ScreenPrefFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let selMap: [String: String] = screenAlias.reduce(into: [:]) { d, kv in d[kv.value] = kv.key }
        let selectedFake = names.first { $0 == pref || selMap[$0] == pref }
        if json {
            let arr: [[String: Any]] = names.enumerated().map { (i, n) in
                ["index": i + 1, "name": n, "main": i == 0, "selected": n == selectedFake]
            }
            let obj: [String: Any] = ["screens": arr, "total": names.count, "selected": selectedFake ?? NSNull(), "displayRunning": displayPid() != nil]
            if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]), let t = String(data: d, encoding: .utf8) { print(t) }
            return 0
        }
        print("带刘海的屏幕 \(names.count) 块：")
        for (i, n) in names.enumerated() {
            let tags = [i == 0 ? "主屏" : "", n == selectedFake ? "当前显示" : ""].filter { !$0.isEmpty }
            print("  [\(i + 1)] \(n)" + (tags.isEmpty ? "" : "  ← \(tags.joined(separator: " · "))"))
        }
        print("设置：AgentNotch display <编号|名称|main|auto>   例：AgentNotch display 2")
        return 0
    }
    if json {
        let arr: [[String: Any]] = notched.enumerated().map { (i, sc) in
            let m = notchMetrics(sc)!
            return ["index": i + 1, "name": sc.localizedName, "width": Int(m.w), "height": Int(m.h),
                    "main": sc == NSScreen.main, "selected": sc == cur]
        }
        let obj: [String: Any] = ["screens": arr, "total": NSScreen.screens.count,
                                  "selected": cur?.localizedName ?? NSNull(),
                                  "displayRunning": displayPid() != nil]
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]),
           let t = String(data: d, encoding: .utf8) { print(t) }
        return 0
    }
    if notched.isEmpty {
        print("未检测到带刘海的屏幕（共 \(NSScreen.screens.count) 块），面板不会显示，改用菜单栏图标")
        return 1
    }
    print("带刘海的屏幕 \(notched.count) 块：")
    for (i, sc) in notched.enumerated() {
        let m = notchMetrics(sc)!
        let tags = [sc == NSScreen.main ? "主屏" : "", sc == cur ? "当前显示" : ""].filter { !$0.isEmpty }
        print("  [\(i + 1)] \(sc.localizedName)  \(Int(m.w))×\(Int(m.h))pt  \(sc.frame.width == 0 ? "" : "\(Int(sc.frame.width))×\(Int(sc.frame.height))")" + (tags.isEmpty ? "" : "  ← \(tags.joined(separator: " · "))"))
    }
    if notched.count == 1 {
        print("只有一块带刘海的屏幕，无需设置。")
    } else {
        print("设置：AgentNotch display <编号|名称|main|auto>   例：AgentNotch display 2")
    }
    return 0
}

func runScreens() -> Int32 {
    for sc in NSScreen.screens {
        print("frame=\(sc.frame) insetTop=\(sc.safeAreaInsets.top) left=\(String(describing: sc.auxiliaryTopLeftArea)) right=\(String(describing: sc.auxiliaryTopRightArea)) name=\(sc.localizedName ?? "")")
    }
    return 0
}

/// 上报显示进程自己的内存占用，以及在 5 秒内的平均 CPU
func runStat() -> Int32 {
    guard let txt = try? String(contentsOfFile: PidFile, encoding: .utf8),
          let pid = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)), processAlive(pid) else {
        print("显示程序没有在运行")
        return 1
    }
    func sample() -> (Double, Double) {
        var info = rusage_info_v2()
        withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(pid_t(pid), RUSAGE_INFO_V2, $0) }
        }
        return (Double(info.ri_phys_footprint) / 1048576, Double(info.ri_user_time + info.ri_system_time) / 1e9)
    }
    let a = sample()
    Thread.sleep(forTimeInterval: 5)
    let b = sample()
    print(String(format: "内存 %.1f MB，5 秒内 CPU 平均占用 %.2f%%", b.0, (b.1 - a.1) / 5 * 100))
    return 0
}

// MARK: - 诊断：检查项与命令行输出

enum CheckLevel: String {
    case ok = "✓"
    case warn = "!"
    case fail = "✗"
    var color: NSColor {
        switch self {
        case .ok: return .systemGreen
        case .warn: return .systemOrange
        case .fail: return .systemRed
        }
    }
}

struct Check {
    var title: String
    var detail: String
    var level: CheckLevel
}

func displayPid() -> Int? {
    guard let txt = try? String(contentsOfFile: PidFile, encoding: .utf8),
          let pid = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
          processAlive(pid), procPath(pid)?.hasSuffix("AgentNotch") == true else { return nil }
    return pid
}

func memoryMB(_ pid: Int) -> Double? {
    var info = rusage_info_v2()
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid_t(pid), RUSAGE_INFO_V2, $0) == 0 }
    }
    return ok ? Double(info.ri_phys_footprint) / 1048576 : nil
}

func hookBinary(in command: String) -> String? {
    let parts = command.components(separatedBy: "'")
    return parts.count >= 2 ? parts[1] : nil
}

/// 某个工具的配置里，AgentNotch 的 hook 组数、命令和位置
func hookStats(_ tool: String) -> (exists: Bool, valid: Bool, commands: [String], positions: [(String, Int)]) {
    let path = hookConfigPath(tool)
    guard FileManager.default.fileExists(atPath: path) else { return (false, true, [], []) }
    guard let obj = loadJSON(path), let root = obj as? [String: Any],
          let hooks = root["hooks"] as? [String: Any] else { return (true, false, [], []) }
    var commands: [String] = [], positions: [(String, Int)] = []
    for (ev, v) in hooks {
        guard let groups = v as? [[String: Any]] else { continue }
        for (i, g) in groups.enumerated() where isOurs(g) {
            positions.append((ev, i))
            for h in (g["hooks"] as? [[String: Any]]) ?? [] { commands.append((h["command"] as? String) ?? "") }
        }
    }
    return (true, true, commands, positions)
}

/// Codex 的信任记录按「hooks.json 路径:事件:第几组:第几个」存，且必须由用户在 /hooks 里确认
/// 注：桌面版默认启用 hook，config.toml 里有没有 features.codex_hooks 不作为判断依据
func codexTrustState(_ positions: [(String, Int)]) -> (trusted: Int, total: Int) {
    let path = Home + "/.codex/config.toml"
    guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return (0, positions.count) }
    var keys: [String] = []
    for line in raw.components(separatedBy: "\n") where line.hasPrefix("[hooks.state.\"") {
        let parts = line.components(separatedBy: "\"")
        if parts.count >= 2 { keys.append(parts[1]) }
    }
    var n = 0
    for (ev, i) in positions {
        let suffix = ":\(snakeCase(ev)):\(i):0"
        if keys.contains(where: { $0.hasSuffix(suffix) && $0.contains(".codex/hooks.json") }) { n += 1 }
    }
    return (n, positions.count)
}

func sessionFiles() -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: SessionsDir)) ?? []
    return files.filter { $0.hasSuffix(".json") }.map { SessionsDir + "/" + $0 }
}

func collectChecks() -> [Check] {
    var out: [Check] = []
    let fm = FileManager.default

    // 1. 系统与刘海
    let v = ProcessInfo.processInfo.operatingSystemVersion
    let os = "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    let notched = NSScreen.screens.filter { notchMetrics($0) != nil }
    if let sc = targetNotchedScreen(), let m = notchMetrics(sc) {
        let extra = notched.count > 1 ? "（共 \(notched.count) 块带刘海的屏，当前用 \(sc.localizedName)）" : ""
        out.append(Check(title: "刘海与屏幕",
                         detail: "\(os) · 刘海 \(Int(m.w))×\(Int(m.h))pt · 屏幕 \(NSScreen.screens.count) 块\(extra)",
                         level: notched.count > 1 ? .warn : .ok))
    } else {
        out.append(Check(title: "刘海与屏幕",
                         detail: "\(os) · 未检测到带刘海的屏幕，面板不会显示（状态统计与诊断仍可通过命令行使用）",
                         level: .fail))
    }

    // 2. 应用本身
    let bundle = Bundle.main.bundlePath
    let bundleOK = bundle.hasSuffix(".app")
    out.append(Check(title: "应用",
                     detail: bundleOK ? "v\(Version) · \(bundle)" : "v\(Version) · 当前是裸可执行文件，不是 .app（\(bundle)）",
                     level: bundleOK ? .ok : .warn))

    // 3. 显示进程
    if let pid = displayPid() {
        let mem = memoryMB(pid).map { String(format: "%.1f MB", $0) } ?? "未知"
        out.append(Check(title: "显示程序", detail: "运行中 · PID \(pid) · 内存 \(mem)", level: .ok))
    } else {
        out.append(Check(title: "显示程序", detail: "未运行，下一个任务触发 hook 时会自动拉起", level: .warn))
    }

    // 4. Claude Code hook
    let cs = hookStats("claude"), want = claudeHookSpecs.count
    let cBad = cs.commands.compactMap { hookBinary(in: $0) }.filter { !fm.isExecutableFile(atPath: $0) }
    if !cs.exists {
        out.append(Check(title: "Claude Code hook", detail: "未注册（~/.claude/settings.json 不存在）", level: .warn))
    } else if !cs.valid {
        out.append(Check(title: "Claude Code hook", detail: "settings.json 不是有效的 JSON 对象", level: .fail))
    } else if cs.positions.count < want || !cBad.isEmpty {
        out.append(Check(title: "Claude Code hook",
                         detail: "已注册 \(cs.positions.count)/\(want) 个" + (cBad.isEmpty ? "" : " · \(cBad.count) 条命令指向的程序不存在"),
                         level: .fail))
    } else {
        out.append(Check(title: "Claude Code hook", detail: "已注册 \(want) 个事件，命令路径有效", level: .ok))
    }

    // 5. Codex hook
    let xs = hookStats("codex"), xwant = codexHookSpecs.count
    let xBad = xs.commands.compactMap { hookBinary(in: $0) }.filter { !fm.isExecutableFile(atPath: $0) }
    if !xs.exists {
        out.append(Check(title: "Codex hook", detail: "未注册（~/.codex/hooks.json 不存在）", level: .warn))
    } else if !xs.valid {
        out.append(Check(title: "Codex hook", detail: "hooks.json 不是有效的 JSON 对象", level: .fail))
    } else if xs.positions.count < xwant || !xBad.isEmpty {
        out.append(Check(title: "Codex hook",
                         detail: "已注册 \(xs.positions.count)/\(xwant) 个" + (xBad.isEmpty ? "" : " · \(xBad.count) 条命令指向的程序不存在"),
                         level: .fail))
    } else {
        out.append(Check(title: "Codex hook", detail: "已注册 \(xwant) 个事件，命令路径有效", level: .ok))
    }

    // 6. Codex 信任状态
    let trust = codexTrustState(xs.positions)
    if !xs.exists || xs.positions.isEmpty {
        out.append(Check(title: "Codex 信任", detail: "hook 未注册，跳过", level: .warn))
    } else if trust.trusted == trust.total {
        out.append(Check(title: "Codex 信任", detail: "\(trust.trusted)/\(trust.total) 个已信任", level: .ok))
    } else {
        out.append(Check(title: "Codex 信任",
                         detail: "\(trust.trusted)/\(trust.total) 个已信任；需在 Codex 里输入 /hooks 逐个确认，然后重启 Codex",
                         level: .fail))
    }

    // 7. 状态目录与最近一次 hook
    let files = sessionFiles()
    var latest: Date?
    for f in files {
        if let d = (try? fm.attributesOfItem(atPath: f))?[.modificationDate] as? Date { latest = max(latest ?? d, d) }
    }
    let mins = latest.map { Int(Date().timeIntervalSince($0) / 60) }
    out.append(Check(title: "状态与最近事件",
                     detail: "\(files.count) 个会话状态 · " + (mins.map { "最近更新 \($0) 分钟前" } ?? "尚无状态文件（可能还没跑过任务）"),
                     level: files.isEmpty || (mins ?? 999) > 60 ? .warn : .ok))
    return out
}

func doctorText(_ checks: [Check] = collectChecks()) -> String {
    var lines = ["AgentNotch \(Version) 诊断"]
    for c in checks { lines.append("\(c.level.rawValue) \(c.title) — \(c.detail)") }
    let bad = checks.filter { $0.level != .ok }
    lines.append("")
    var tips: [String] = []
    if checks.contains(where: { $0.title == "Codex 信任" && $0.level == .fail }) {
        tips.append("在 Codex 里输入 /hooks，信任带 AgentNotch 的条目，然后重启 Codex 或 ChatGPT 桌面版")
    }
    if checks.contains(where: { $0.title == "Claude Code hook" && $0.level != .ok })
        || checks.contains(where: { $0.title == "Codex hook" && $0.level != .ok }) {
        tips.append("运行 AgentNotch install 重新注册 hook")
    }
    if checks.contains(where: { $0.title == "刘海与屏幕" && $0.level == .fail }) {
        tips.append("当前没有带刘海的屏幕，本程序不会显示面板；状态统计和诊断仍可用命令行")
    }
    if bad.isEmpty {
        lines.append("全部正常。让 Claude Code 或 Codex 跑一个任务，看刘海是否出现状态。")
    } else if !tips.isEmpty {
        lines.append("建议：")
        for t in tips { lines.append("  · \(t)") }
    } else {
        lines.append("没有需要修复的配置项；显示程序会在下一个任务触发 hook 时自动启动。")
    }
    return lines.joined(separator: "\n")
}

func runDoctorCLI() -> Int32 {
    let checks = collectChecks()
    print(doctorText(checks))
    return checks.contains(where: { $0.level == .fail }) ? 1 : 0
}

// MARK: - 刘海视图

struct Chip { var tool: String; var state: String; var count: Int }

func rank(_ s: String) -> Int {
    switch s { case "waiting": return 3; case "running": return 2; case "ask": return 1; default: return 0 }
}

func stateLabel(_ s: String) -> String {
    switch s {
    case "running": return "运行中"
    case "waiting": return "等待授权"
    case "ask": return "待回答"
    default: return "已完成"
    }
}

func stateColor(_ s: String) -> NSColor {
    switch s {
    case "running": return .systemBlue
    case "waiting", "ask": return .systemOrange
    case "done": return .systemGreen
    default: return .systemGreen
    }
}

func elapsed(_ seconds: Double) -> String {
    let s = Int(seconds)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

final class IslandView: NSView {
    var sessions: [Session] = [] { didSet { needsDisplay = true } }
    var hover = false { didSet { needsDisplay = true } }
    var notchW: CGFloat = 200
    var notchH: CGFloat = 32
    var onSelect: ((Session) -> Void)?
    var onResize: (() -> Void)?
    var onExit: (() -> Void)?
    var onDoctor: (() -> Void)?
    var rowFrames: [Int: CGRect] = [:]
    var actionFrame: CGRect?
    var screenRowFrame: CGRect?
    /// 当前选中的是哪块屏，以及全部带刘海的屏；多块带刘海的屏时在悬浮列表底部提供切换
    var currentScreenName: String = ""
    var notchedScreenNames: [String] = []
    var onPickScreen: ((String) -> Void)? // "" 表示跟随主屏
    var screenMenuOpen = false { didSet { needsDisplay = true } }
    var screenMenuFrames: [String: CGRect] = [:]
    /// 无刘海的 Mac 上不使用刘海面板，改为菜单栏图标 + 状态文字
    var fallbackMode = false
    var pulse = CAShapeLayer()
    private var tracking: NSTrackingArea?
    let doneShow: Double = 15
    let pad: CGFloat = 16
    let dotGap: CGFloat = 16

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        pulse.fillColor = NSColor.systemBlue.cgColor
        pulse.isHidden = true
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.25
        anim.duration = 0.9
        anim.autoreverses = true
        anim.repeatCount = .infinity
        pulse.add(anim, forKey: "pulse")
        layer?.addSublayer(pulse)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 无刘海模式：普通圆角气泡，左侧状态点 + 「名称 · 状态」，不贴刘海
    func drawFallback() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let sum = summary
        let w = bounds.width, h = bounds.height
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: 10, cornerHeight: 10)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.92).cgColor)
        ctx.fillPath()

        let cy = h / 2
        guard !sum.names.isEmpty else { return }
        stateColor(sum.state).setFill()
        NSBezierPath(ovalIn: CGRect(x: 12, y: cy - 4, width: 8, height: 8)).fill()
        let label = measure("\(sum.names) · \(stateLabel(sum.state))", weight: .regular)
        label.draw(at: CGPoint(x: 26, y: cy - label.size().height / 2))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    var shown: [Session] {
        sessions.sorted { rank($0.state) != rank($1.state) ? rank($0.state) > rank($1.state) : $0.t > $1.t }
    }

    var rows: [Session] { Array(shown.prefix(8)) }

    /// 需要显示在刘海两侧的会话：正在进行或等待中的，加上刚完成的
    var current: [Session] {
        let now = Date().timeIntervalSince1970
        return shown.filter { rank($0.state) > 0 || now - $0.t < doneShow }
    }

    /// 左侧：软件名称（多个会话时带数量）；右侧：其中最需要关注的状态
    var summary: (names: String, state: String) {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var worst = "done"
        for s in current {
            if counts[s.tool] == nil { order.append(s.tool) }
            counts[s.tool, default: 0] += 1
            if rank(s.state) > rank(worst) { worst = s.state }
        }
        let names = order.map { toolName($0) + ((counts[$0] ?? 0) > 1 ? " ×\(counts[$0]!)" : "") }.joined(separator: " · ")
        return (names, worst)
    }

    func measure(_ s: String, color: NSColor = .white, weight: NSFont.Weight = .medium) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: weight), .foregroundColor: color])
    }

    var gray: NSColor { NSColor.white.withAlphaComponent(0.55) }

    func toolName(_ tool: String) -> String {
        switch tool { case "claude": return "Claude"; case "codex": return "Codex"; default: return tool }
    }

    /// 收起时的自然宽度：刘海 + 左右两侧文字 + 边距，不额外撑宽
    var naturalWidth: CGFloat {
        let sum = summary
        let namesW = measure(sum.names).size().width
        let stateW = measure(stateLabel(sum.state), color: stateColor(sum.state)).size().width
        return pad + dotGap + namesW + notchW + stateW + pad
    }

    /// 悬浮列表底部额外行的高度：诊断入口，以及多块刘海屏时的屏幕切换行
    var extraRowsH: CGFloat { 28 + (notchedScreenNames.count > 1 ? 28 : 0) + (screenMenuOpen ? 22 * CGFloat(notchedScreenNames.count + 1) + 8 : 0) }

    /// 鼠标悬浮时面板的尺寸（与当前是否悬浮无关）
    var expandedSize: (CGFloat, CGFloat) {
        let listH = CGFloat(max(rows.count, 1)) * 24
        return (max(naturalWidth, 460), notchH + 16 + listH + extraRowsH)
    }

    /// 面板需要的宽高；没有要显示的内容时就是刘海自身的尺寸
    var wantedSize: (CGFloat, CGFloat) {
        let sum = summary
        if sum.names.isEmpty && !hover { return (notchW, notchH) }
        // 收起时只按文字实际宽度，不套用展开列表的最小宽度
        return hover ? expandedSize : (min(naturalWidth, 560), notchH)
    }

    override func mouseEntered(with event: NSEvent) {
        if !hover { hover = true; onResize?() }
    }

    override func mouseExited(with event: NSEvent) {
        onExit?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        handleClick(convert(event.locationInWindow, from: nil))
    }

    /// 悬浮列表里的点击：诊断入口、屏幕选择子菜单、会话行
    func handleClick(_ p: CGPoint) {
        if let r = actionFrame, r.contains(p) { onDoctor?(); return }
        if screenMenuOpen {
            if let hit = screenMenuFrames.first(where: { $0.value.contains(p) }) {
                screenMenuOpen = false
                onPickScreen?(hit.key)
                return
            }
            if let r = screenRowFrame, r.contains(p) { screenMenuOpen = false; onResize?(); return }
        }
        if let r = screenRowFrame, r.contains(p) { screenMenuOpen.toggle(); onResize?(); return }
        for (i, r) in rowFrames where r.contains(p) {
            let rows = self.rows
            if i < rows.count { onSelect?(rows[i]) }
            return
        }
    }

    func setPulse(_ r: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let r = r {
            pulse.isHidden = false
            pulse.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: r.width, height: r.height), transform: nil)
            // view 是 flipped；layer 是否翻转由 AppKit 决定，按实际情况换算 y
            let flipped = layer?.isGeometryFlipped ?? false
            pulse.frame = CGRect(x: r.minX, y: flipped ? r.minY : bounds.height - r.maxY,
                                 width: r.width, height: r.height)
        } else {
            pulse.isHidden = true
        }
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        if fallbackMode { drawFallback(); return }
        rowFrames.removeAll()
        actionFrame = nil
        screenRowFrame = nil
        screenMenuFrames.removeAll()
        let sum = summary
        if sum.names.isEmpty && !hover { setPulse(nil); return }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 黑色底板：顶边贴屏幕顶部，只有下方两个圆角
        let w = bounds.width, h = bounds.height, r: CGFloat = 12
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: w, y: 0))
        path.addLine(to: CGPoint(x: w, y: h - r))
        path.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
        path.addLine(to: CGPoint(x: r, y: h))
        path.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()

        // 与刘海齐平的一行：左侧软件名称，右侧运行状态
        var pulseRect: CGRect?
        if !sum.names.isEmpty {
            let cy = notchH / 2
            let dotRect = CGRect(x: pad, y: cy - 4, width: 8, height: 8)
            stateColor(sum.state).setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            if sum.state == "running" { pulseRect = dotRect }
            let namesA = measure(sum.names)
            namesA.draw(at: CGPoint(x: pad + dotGap, y: cy - namesA.size().height / 2))
            let stateA = measure(stateLabel(sum.state), color: stateColor(sum.state))
            stateA.draw(at: CGPoint(x: w - pad - stateA.size().width, y: cy - stateA.size().height / 2))
        }
        // 展开列表里每行都有自己的状态点，收起时才显示呼吸效果，避免两个点错位重叠
        setPulse(hover ? nil : pulseRect)

        // 悬浮时向下展开：每个会话一行，同样是左名称、右状态
        guard hover else { return }
        var y = notchH + 8
        let now = Date().timeIntervalSince1970
        if rows.isEmpty {
            // 没有任务时悬浮，给一句提示而不是空白
            let emptyA = measure("暂无运行中的任务", color: gray, weight: .regular)
            emptyA.draw(at: CGPoint(x: 14, y: y + 4))
            y += 24
        } else {
            let mouse = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            for (i, s) in rows.enumerated() {
            let rect = CGRect(x: 10, y: y, width: w - 20, height: 22)
            rowFrames[i] = rect
            if rect.contains(mouse) {
                NSColor.white.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            let ty = y + 4

            stateColor(s.state).setFill()
            NSBezierPath(ovalIn: CGRect(x: rect.minX + 8, y: y + 8, width: 6, height: 6)).fill()
            let nameA = measure(toolName(s.tool), weight: .regular)
            nameA.draw(at: CGPoint(x: rect.minX + 22, y: ty))

            let stateText = s.error ? "出错" : stateLabel(s.state)
            let stateA = measure(stateText, color: s.error ? .systemRed : stateColor(s.state), weight: .regular)
            var rightX = rect.maxX - stateA.size().width - 10
            stateA.draw(at: CGPoint(x: rightX, y: ty))

            let elapsedText = rank(s.state) > 0 ? elapsed(now - s.since) : "\(Int(now - s.t))秒前"
            let elapsedA = measure(elapsedText, color: gray, weight: .regular)
            rightX -= elapsedA.size().width + 10
            elapsedA.draw(at: CGPoint(x: rightX, y: ty))

            let detailStart = rect.minX + 22 + nameA.size().width + 12
            let avail = rightX - 12 - detailStart
            var detail = "\(s.project) · \(s.detail)"
            while !detail.isEmpty && measure(detail, color: gray, weight: .regular).size().width > avail {
                detail = String(detail.dropLast())
            }
            if !detail.isEmpty {
                measure(detail, color: gray, weight: .regular).draw(at: CGPoint(x: detailStart, y: ty))
            }
            y += 24
            }
        }

        // 底部固定的「诊断与设置」入口
        let action = CGRect(x: 10, y: y + 4, width: w - 20, height: 22)
        actionFrame = action
        NSColor.white.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: action, xRadius: 6, yRadius: 6).fill()
        let actionA = measure("诊断与设置…", color: gray, weight: .regular)
        actionA.draw(at: CGPoint(x: action.minX + 10, y: action.minY + 3))
        let chevA = measure("›", color: gray, weight: .regular)
        chevA.draw(at: CGPoint(x: action.maxX - 14, y: action.minY + 3))

        // 多块带刘海的屏时，提供屏幕选择行「显示屏幕：<当前> ▾」，点开列出所有带刘海的屏
        if notchedScreenNames.count > 1 {
            let row = CGRect(x: 10, y: y + 28, width: w - 20, height: 22)
            screenRowFrame = row
            NSColor.white.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: row, xRadius: 6, yRadius: 6).fill()
            let curLabel = currentScreenName.isEmpty ? "跟随主屏" : currentScreenName
            let screenA = measure("显示屏幕：\(curLabel) \(screenMenuOpen ? "▴" : "▾")", color: gray, weight: .regular)
            screenA.draw(at: CGPoint(x: row.minX + 10, y: row.minY + 3))

            if screenMenuOpen {
                var oy = row.maxY + 4
                for name in notchedScreenNames + [""] {
                    let r = CGRect(x: 18, y: oy, width: w - 36, height: 22)
                    screenMenuFrames[name] = r
                    let selected = name == currentScreenName
                    if selected {
                        NSColor.white.withAlphaComponent(0.12).setFill()
                        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
                    }
                    let title = name.isEmpty ? "跟随主屏（自动）" : name
                    let a = measure((selected ? "✓ " : "   ") + title, color: selected ? .white : gray, weight: .regular)
                    a.draw(at: CGPoint(x: r.minX + 12, y: r.minY + 3))
                    oy += 22
                }
            }
        }
    }
}

/// 首次运行引导的触发条件：至少有一个工具配置存在（说明装了 Claude Code / Codex），
/// 但两边都还没有任何 AgentNotch hook。部分注册的情况不自动弹窗，留给 doctor 汇报。
/// 因为程序以 LSUIElement 启动时还没取到 NSScreen，引导判定必须在应用初始化前算好。
let anyToolConfigured = FileManager.default.fileExists(atPath: hookConfigPath("claude"))
    || FileManager.default.fileExists(atPath: hookConfigPath("codex"))
func setupGuideWanted(claude: [(String, Int)], codex: [(String, Int)]) -> Bool {
    anyToolConfigured && claude.isEmpty && codex.isEmpty
}
/// 启动时算一次即可：有工具配置但两边都没注册 hook 时打开首次运行引导
var pendingSetupGuide = setupGuideWanted(claude: hookStats("claude").positions, codex: hookStats("codex").positions)

/// 测试用的覆盖开关（正常使用不设置）：
/// - AGENTNOTCH_FORCE_FALLBACK=1  当作无刘海环境，走菜单栏降级
/// - AGENTNOTCH_FAKE_SCREENS="A,B" 假装有多块带刘海的屏，用于验证屏幕切换行
let ForceFallback = ProcessInfo.processInfo.environment["AGENTNOTCH_FORCE_FALLBACK"] == "1"
let FakeScreenNames: [String] = (ProcessInfo.processInfo.environment["AGENTNOTCH_FAKE_SCREENS"] ?? "")
    .split(separator: ",").map(String.init)
/// 测试用：把 screen.txt 里的名称映射到假屏幕名称，验证多屏选择逻辑
let screenAlias: [String: String] = {
    guard let raw = ProcessInfo.processInfo.environment["AGENTNOTCH_SCREEN_ALIAS"], !raw.isEmpty else { return [:] }
    var m: [String: String] = [:]
    for pair in raw.split(separator: ",") {
        let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
        if kv.count == 2 { m[kv[0]] = kv[1]; if kv[0] != kv[1] { m[kv[1]] = kv[0] } }
    }
    return m
}()

// MARK: - 面板与应用

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 当前实例是否持有 PidFile（becomePrimary 写入时记录）。退出时只有持有者才删除它
var ownerPid = 0

func cleanupPidFile() {
    // 退出时不再要求进程名以 AgentNotch 结尾：旧版本覆盖后 path 可能已更新，同名进程就够了
    let txt = (try? String(contentsOfFile: PidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    if ownerPid != 0, Int(txt ?? "") == ownerPid, procPath(ownerPid)?.hasSuffix("AgentNotch") == true {
        try? FileManager.default.removeItem(atPath: PidFile)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: IslandPanel!
    var view: IslandView!
    var stream: FSEventStreamRef?
    var doneTimer: Timer?
    var staleTimer: Timer?
    var exitTimer: Timer?
    var lastChange = Date()
    var sigSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(atPath: StateDir, withIntermediateDirectories: true)
        // 只有真正持有 PidFile 的实例退出时才删除它，避免重复启动的实例把别人的 PID 删掉
        atexit { cleanupPidFile() }
        becomePrimary()

        view = IslandView(frame: .zero)
        view.onSelect = { [weak self] s in self?.activate(s) }
        view.onResize = { [weak self] in self?.layout(animate: true) }
        view.onExit = { [weak self] in self?.mouseLeft() }
        view.onDoctor = { DoctorWindowController.shared.show() }

        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.becomesKeyOnlyIfNeeded = true
        // 悬浮列表里的点击需要送达这个不激活的面板（勾选屏幕、点会话行、打开诊断）
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = view
        panel.alphaValue = 1
        view.onPickScreen = { [weak self] name in self?.setScreen(name) }
        setupMenuBar()
        layout(animate: false)
        applyMode()

        startWatching()
        reload()
        // 诊断窗口切了屏幕后发 SIGUSR1，重新布局并唤醒显示
        signal(SIGUSR1, SIG_IGN)
        sigSource = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sigSource?.setEventHandler { [weak self] in
            self?.layout(animate: false)
            self?.applyMode()
            self?.updateMenuBar()
        }
        sigSource?.resume()
        // 首次运行或 hook 没注册时，主动打开诊断窗口引导，避免「装了但没反应」
        promptSetupIfNeeded()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.layout(animate: false)
            self.applyMode()
            self.updateMenuBar()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // PidFile 的清理交给 atexit，避免重复启动时实例退出把别人的 PID 删掉
    }

    // MARK: 覆盖升级与单实例接管

    /// 启动时决定自己是不是真正的显示进程：
    /// - PidFile 指向同版本且仍在运行的实例：说明这次启动是重复的，把自己交给它，直接退出
    /// - PidFile 指向旧版本（覆盖升级后仍在运行的老进程）：结束它并接管
    /// 同版本立即退出、旧版本结束旧实例，两种情况都在 2 秒内完成，不会出现两个面板。
    func becomePrimary() {
        let me = Int(getpid())
        if let txt = try? String(contentsOfFile: PidFile, encoding: .utf8),
           let old = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
           old != me, processAlive(old), let oldPath = procPath(old), oldPath.hasSuffix("AgentNotch") {
            if pathVersion(oldPath) == Version {
                // 同版本已经在跑：不抢占，直接退出
                exit(0)
            }
            // 覆盖升级：结束旧实例并接管
            kill(pid_t(old), SIGTERM)
            let waitEnd = Date().addingTimeInterval(2)
            while Date() < waitEnd && processAlive(old) { Thread.sleep(forTimeInterval: 0.1) }
            if processAlive(old) { kill(pid_t(old), SIGKILL) }
        }
        ownerPid = me
        try? "\(me)".write(toFile: PidFile, atomically: true, encoding: .utf8)
    }

    // MARK: 无刘海降级 / 菜单栏

    var statusBar: NSStatusItem?

    func setupMenuBar() {
        if ProcessInfo.processInfo.environment["AGENTNOTCH_NO_MENUBAR"] == "1" { return }
        statusBar = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusBar?.button else { return }
        button.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "AgentNotch")
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(menuBarTapped)
        button.toolTip = "AgentNotch"
        updateMenuBar()
    }

    /// 菜单栏图标旁直接显示「名称 · 状态」：有刘海时内容在刘海两侧，这里只留图标；
    /// 无刘海时这是唯一的状态展示位置。点击会弹出会话列表，任何模式下都一样。
    func updateMenuBar() {
        guard let button = statusBar?.button else { return }
        let sum = view.summary
        if view.fallbackMode && !sum.names.isEmpty {
            button.title = " \(sum.names) · \(stateLabel(sum.state))"
        } else {
            button.title = ""
        }
    }

    @objc func menuBarTapped() {
        guard let item = statusBar, item.button != nil else { return }
        if view.fallbackMode && view.rows.isEmpty {
            // 无刘海模式没有任务时，点图标直接进诊断窗口
            DoctorWindowController.shared.show()
            return
        }
        let menu = NSMenu()
        let sum = view.summary
        menu.addItem(withTitle: sum.names.isEmpty ? "暂无运行中的任务" : "\(sum.names) · \(stateLabel(sum.state))", action: nil, keyEquivalent: "")
        for s in view.rows {
            let title = "  \(s.tool == "claude" ? "Claude" : s.tool == "codex" ? "Codex" : s.tool)  \(stateLabel(s.state))  ·  \(s.project)"
            let mi = NSMenuItem(title: title, action: #selector(menuSelectSession(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = s.session
            menu.addItem(mi)
        }
        if !view.rows.isEmpty { menu.addItem(.separator()) }
        let doc = NSMenuItem(title: "诊断与设置…", action: #selector(openDoctorFromMenu), keyEquivalent: "")
        doc.target = self
        menu.addItem(doc)
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc func menuSelectSession(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let s = view.sessions.first(where: { $0.session == id }) else { return }
        activate(s)
    }

    @objc func openDoctorFromMenu() { DoctorWindowController.shared.show() }

    /// 有带刘海的屏且没有被强制降级时用刘海面板，否则退到菜单栏
    func applyMode() {
        let useNotch = !ForceFallback && view.notchedScreenNames.isEmpty == false
        let prev = view.fallbackMode
        view.fallbackMode = !useNotch
        if prev != view.fallbackMode { view.needsDisplay = true }
        updateMenuBar()
    }

    // MARK: 首次运行引导

    func promptSetupIfNeeded() {
        if pendingSetupGuide {
            pendingSetupGuide = false
            DoctorWindowController.shared.showGuide()
        }
    }

    /// 用户的选择（与当前使用的屏幕分开）：为空表示跟随主屏
    func savedScreenName() -> String {
        let pref = ((try? String(contentsOfFile: ScreenPrefFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return screenAlias[pref] ?? pref
    }

    /// 悬浮列表菜单里选中某项："" 表示跟随主屏（删除偏好），其他值是屏幕名称
    func setScreen(_ name: String) {
        if name.isEmpty {
            saveScreenPref(nil)
        } else if let sc = notchedScreens().first(where: { $0.localizedName == name }) {
            saveScreenPref(sc)
        }
        layout(animate: false)
    }

    func startWatching() {
        try? FileManager.default.createDirectory(atPath: SessionsDir, withIntermediateDirectories: true)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents)
        stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, _, _, _, _ in
            guard let info = info else { return }
            let d = Unmanaged<AppDelegate>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { d.reload() }
        }, &context, [SessionsDir] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, flags)
        if let stream = stream { FSEventStreamSetDispatchQueue(stream, DispatchQueue.main); FSEventStreamStart(stream) }
    }

    func notchedScreen() -> NSScreen? {
        targetNotchedScreen()
    }

    func layout(animate: Bool) {
        let screens = NSScreen.screens.filter { notchMetrics($0) != nil }
        view.notchedScreenNames = FakeScreenNames.isEmpty ? screens.map { $0.localizedName } : FakeScreenNames
        view.currentScreenName = ""
        guard !ForceFallback, let screen = notchedScreen(), let m = notchMetrics(screen) else {
            hidePanel()
            return
        }
        view.fallbackMode = false
        view.currentScreenName = savedScreenName()
        view.notchW = m.w
        view.notchH = m.h
        let f = screen.frame
        let (w, h) = view.wantedSize
        let target = CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
        if panel.isVisible == false { panel.orderFrontRegardless() }
        if animate {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
        view.needsDisplay = true
    }

    /// 没有带刘海的屏幕时不显示面板，交给菜单栏图标承载状态（不再画一个假的刘海）
    func hidePanel() {
        view.hover = false
        if panel.isVisible { panel.orderOut(nil) }
        applyMode()
        updateMenuBar()
    }

    /// 鼠标悬浮时面板占据的区域
    func hoverFrame() -> CGRect {
        guard let screen = notchedScreen() else { return .zero }
        let (w, h) = view.expandedSize
        let f = screen.frame
        return CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
    }

    /// 面板尺寸变化时系统会补发一次「离开」事件，而鼠标其实还在面板上；
    /// 所以收到离开事件先不收起，确认鼠标真的离开了展开后的区域再收。
    func mouseLeft() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, self.view.hover else { return }
            if self.hoverFrame().contains(NSEvent.mouseLocation) { return }
            self.view.hover = false
            self.layout(animate: true)
        }
    }

    func reload() {
        var list: [Session] = []
        let now = Date().timeIntervalSince1970
        let files = (try? FileManager.default.contentsOfDirectory(atPath: SessionsDir)) ?? []
        for f in files where f.hasSuffix(".json") {
            let path = SessionsDir + "/" + f
            guard let s = readSession(path) else { continue }
            let active = rank(s.state) > 0
            if processAlive(s.pid) == false {
                // 进程没了：已完成的结果再显示一小会儿，其余直接清掉
                if s.state == "done" && now - s.t < 15 { list.append(s) } else { try? FileManager.default.removeItem(atPath: path) }
            } else if active || now - s.t < 7200 {
                list.append(s)
            } else {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        list.sort { $0.t > $1.t }
        let changed = list.map { "\($0.session) \($0.state) \($0.t) \($0.detail)" } != view.sessions.map { "\($0.session) \($0.state) \($0.t) \($0.detail)" }
        view.sessions = list
        if changed {
            lastChange = Date()
            layout(animate: true)
        } else if view.hover {
            view.needsDisplay = true
        }

        doneTimer?.invalidate()
        if let next = list.filter({ $0.state == "done" && $0.t + 15 > now }).map({ $0.t + 15 }).min() {
            doneTimer = Timer.scheduledTimer(withTimeInterval: max(0.3, next - now), repeats: false) { [weak self] _ in self?.reload() }
        }
        staleTimer?.invalidate()
        if list.contains(where: { rank($0.state) > 0 }) {
            staleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in self?.reload() }
        }
        exitTimer?.invalidate()
        if list.isEmpty && view.hover == false && DoctorWindowController.shared.window?.isVisible != true {
            exitTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: false) { [weak self] _ in
                self?.view.sessions.isEmpty == true ? NSApp.terminate(nil) : ()
            }
        }
    }

    func activate(_ s: Session) {
        var pid = s.pid
        for _ in 0..<8 {
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)), app.bundleIdentifier != Bundle.main.bundleIdentifier {
                app.activate(from: NSRunningApplication.current, options: [])
                return
            }
            pid = parentPid(pid)
            if pid <= 1 { return }
        }
    }
}

// MARK: - 安装与卸载：把 hook 写进 Claude Code / Codex 的配置

/// 一个要注册的 hook：在哪个事件上触发、超时几秒
struct HookSpec {
    var event: String
    var matcher: String? = nil
    var timeout = 5
}

let claudeHookSpecs: [HookSpec] = [
    .init(event: "UserPromptSubmit"),
    .init(event: "PostToolUse"),
    .init(event: "PostToolUseFailure"),
    .init(event: "PermissionRequest"),
    .init(event: "Stop"),
    .init(event: "StopFailure"),
    .init(event: "Interrupt"),
    .init(event: "SessionEnd"),
    .init(event: "Elicitation"),
    .init(event: "ElicitationResult"),
    .init(event: "Notification", matcher: "permission_prompt|agent_needs_input|elicitation_dialog"),
]

// Codex 会把 SessionEnd / Interrupt 的超时压缩到 3 秒，这里直接按 3 秒写，避免出现提示
let codexHookSpecs: [HookSpec] = [
    .init(event: "UserPromptSubmit"),
    .init(event: "PostToolUse"),
    .init(event: "PermissionRequest"),
    .init(event: "Stop"),
    .init(event: "Interrupt", timeout: 3),
    .init(event: "SessionEnd", timeout: 3),
]

/// 显示程序版本：构建时由 build.sh 通过 AGENTNOTCH_VERSION 注入，未注入时读 bundle 的 Info.plist
let Version: String = {
    if let v = ProcessInfo.processInfo.environment["AGENTNOTCH_VERSION"], !v.isEmpty { return v }
    if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty { return v }
    return "0.0.0"
}()

func hookConfigPath(_ tool: String) -> String {
    tool == "claude" ? Home + "/.claude/settings.json" : Home + "/.codex/hooks.json"
}

/// hook 里要写的可执行文件路径：用 .app 包里的那个
func hookBinaryPath() -> String {
    if let exe = Bundle.main.executablePath { return exe }
    var p = CommandLine.arguments[0]
    if !p.hasPrefix("/") { p = FileManager.default.currentDirectoryPath + "/" + p }
    return p
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

func loadJSON(_ path: String) -> Any? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

func saveJSON(_ obj: Any, to path: String) throws {
    let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func stamp() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd-HHmmss"
    return f.string(from: Date())
}

/// 备份为「原文件名.bak-时间戳」；同一秒内重复备份时自动加序号
func backupFile(_ path: String) -> String? {
    let base = path + ".bak-" + stamp()
    var dst = base
    var n = 1
    while FileManager.default.fileExists(atPath: dst) { dst = base + "-" + "\(n)"; n += 1 }
    do {
        try FileManager.default.copyItem(atPath: path, toPath: dst)
        return dst
    } catch { return nil }
}

/// 这一组 hook 是不是 AgentNotch 的
func isOurs(_ group: [String: Any]) -> Bool {
    ((group["hooks"] as? [[String: Any]]) ?? []).contains {
        (($0["command"] as? String) ?? "").contains("AgentNotch") && (($0["command"] as? String) ?? "").contains(" hook ")
    }
}

/// 读取配置里的 hooks 字典；文件不存在时返回空字典，文件损坏时返回 nil
func loadHooks(_ path: String) -> [String: Any]? {
    guard FileManager.default.fileExists(atPath: path) else { return [:] }
    guard let obj = loadJSON(path), let root = obj as? [String: Any] else { return nil }
    return root["hooks"] as? [String: Any] ?? [:]
}

func installHooks(tool: String, specs: [HookSpec]) -> String {
    let path = hookConfigPath(tool)
    let bin = hookBinaryPath()
    var root: [String: Any]
    if FileManager.default.fileExists(atPath: path) {
        guard let obj = loadJSON(path), let d = obj as? [String: Any] else { return "✗ \(path) 不是有效的 JSON 对象，未改动" }
        root = d
    } else {
        root = [:]
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    }
    var hooks = root["hooks"] as? [String: Any] ?? [:]
    var added = 0
    for spec in specs {
        var groups = hooks[spec.event] as? [[String: Any]] ?? []
        guard !groups.contains(where: isOurs) else { continue }
        var group: [String: Any] = ["hooks": [["type": "command", "command": "\(shellQuote(bin)) hook \(tool)", "timeout": spec.timeout]]]
        if let m = spec.matcher { group["matcher"] = m }
        groups.append(group)
        hooks[spec.event] = groups
        added += 1
    }
    if added == 0 { return "=  \(path) 已是最新，无需改动" }
    var note = "新建文件"
    if FileManager.default.fileExists(atPath: path) {
        guard let bak = backupFile(path) else { return "✗ 无法备份 \(path)，未改动" }
        note = "备份：\(bak)"
    }
    root["hooks"] = hooks
    do {
        try saveJSON(root, to: path)
    } catch {
        return "✗ 写入 \(path) 失败：\(error.localizedDescription)"
    }
    return "✓  \(path) 新增 \(added) 个 hook（\(note)）"
}

/// 删除 hook 之前先记下每组的新序号：Codex 按「事件:第几组:第几个」记录信任状态
func codexIndexMap(_ hooks: [String: Any]) -> [String: [Int: Int]] {
    var map: [String: [Int: Int]] = [:]
    for (ev, v) in hooks {
        guard let groups = v as? [[String: Any]] else { continue }
        var m: [Int: Int] = [:]
        var n = 0
        for (i, g) in groups.enumerated() {
            if isOurs(g) { m[i] = -1 } else { m[i] = n; n += 1 }
        }
        map[ev] = m
    }
    return map
}

func snakeCase(_ s: String) -> String {
    var out = ""
    for ch in s {
        if ch.isUppercase, !out.isEmpty { out.append("_") }
        out.append(Character(ch.lowercased()))
    }
    return out
}

/// Codex 的信任记录存在 config.toml 的 [hooks.state."…hooks.json:事件:组序号:hook序号"] 下。
/// 删除一组后，同一事件里排在后面的组序号会前移，这里把记录改成新序号，并删掉被移除的那几条。
func renumberCodexTrust(_ map: [String: [Int: Int]]) -> String {
    let configPath = Home + "/.codex/config.toml"
    guard let raw = try? String(contentsOfFile: configPath, encoding: .utf8) else { return "=  \(configPath) 不存在，跳过信任记录" }
    guard let header = try? NSRegularExpression(pattern: #"^\[hooks\.state\."(?<path>[^"]*):(?<ev>[a-z_]+):(?<gi>\d+):(?<hi>\d+)"\]\s*$"#) else { return "=  跳过信任记录" }

    let lines = raw.components(separatedBy: "\n")
    var out: [String] = []
    var i = 0
    var inState = false
    var moved = 0
    var removed = 0
    while i < lines.count {
        let line = lines[i]
        if line.trimmingCharacters(in: .whitespaces) == "[hooks.state]" {
            inState = true; out.append(line); i += 1; continue
        }
        if inState && line.hasPrefix("[") && !line.hasPrefix("[hooks.state.") { inState = false }
        guard inState, let m = header.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            out.append(line); i += 1; continue
        }
        var block = [line]
        while i + 1 < lines.count, !lines[i + 1].trimmingCharacters(in: .whitespaces).isEmpty, !lines[i + 1].hasPrefix("[") {
            i += 1; block.append(lines[i])
        }
        let path = String(line[Range(m.range(withName: "path"), in: line)!])
        let ev = String(line[Range(m.range(withName: "ev"), in: line)!])
        let gi = Int(line[Range(m.range(withName: "gi"), in: line)!]) ?? -1
        // 只处理 hooks.json 这一份文件的记录；事件名对不上的原样保留
        let known = path.hasSuffix("/.codex/hooks.json")
        let camel = map.keys.first(where: { snakeCase($0) == ev })
        if known, let camel, let newIdx = map[camel]?[gi] {
            if newIdx == -1 {
                removed += 1
            } else {
                if newIdx != gi {
                    block[0] = line.replacingOccurrences(of: ":\(ev):\(gi):", with: ":\(ev):\(newIdx):")
                    moved += 1
                }
                out.append(contentsOf: block)
            }
        } else {
            out.append(contentsOf: block)
        }
        i += 1
    }
    if removed == 0 && moved == 0 { return "=  Codex 信任记录无需调整" }
    guard let bak = backupFile(configPath) else { return "✗ 无法备份 \(configPath)，未改动" }
    do {
        try out.joined(separator: "\n").write(toFile: configPath, atomically: true, encoding: .utf8)
    } catch {
        return "✗ 更新 \(configPath) 失败：\(error.localizedDescription)"
    }
    return "✓  \(configPath) 信任记录：移除 \(removed) 条，重新编号 \(moved) 条（备份：\(bak)）"
}

func removeHooks(tool: String) -> [String: Any]? {
    let path = hookConfigPath(tool)
    guard var hooks = loadHooks(path) else { return nil }
    var removed = 0
    for (ev, v) in hooks {
        guard let groups = v as? [[String: Any]] else { continue }
        let keep = groups.filter { !isOurs($0) }
        if keep.count == groups.count { continue }
        removed += groups.count - keep.count
        if keep.isEmpty { hooks.removeValue(forKey: ev) } else { hooks[ev] = keep }
    }
    guard removed > 0 else { return nil }
    guard let bak = backupFile(path) else { return nil }
    guard var root = (loadJSON(path) as? [String: Any]) else { return nil }
    if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }
    do {
        try saveJSON(root, to: path)
    } catch {
        return nil
    }
    return ["removed": removed, "backup": bak]
}

func runInstall(tools: [String]) -> Int32 {
    let bin = hookBinaryPath()
    print("AgentNotch \(Version)")
    print("hook 使用的主程序：\(bin)")
    if !bin.hasSuffix(".app/Contents/MacOS/AgentNotch") {
        print("⚠️  当前不在 .app 包内运行。请先运行 ./build.sh 安装，再用安装后的程序执行 install。")
    }
    for tool in tools {
        print(installHooks(tool: tool, specs: tool == "claude" ? claudeHookSpecs : codexHookSpecs))
    }
    if tools.contains("codex") {
        print("")
        print("Codex 还需要一步：在 Codex 里输入 /hooks，把 AgentNotch 的 hook 设为信任，然后重启 Codex 或 ChatGPT 桌面版。")
    }
    print("Claude Code 新开的会话会自动生效。")
    return 0
}

func runUninstall(tools: [String]) -> Int32 {
    for tool in tools {
        let path = hookConfigPath(tool)
        if tool == "codex", let hooks = loadHooks(path) {
            print(renumberCodexTrust(codexIndexMap(hooks)))
        }
        if let r = removeHooks(tool: tool) {
            print("✓  \(path) 移除 \(r["removed"]!) 个 hook（备份：\(r["backup"]!)）")
        } else {
            print("=  \(path) 没有 AgentNotch 的 hook，无需改动")
        }
    }
    try? FileManager.default.removeItem(atPath: StateDir)
    print("已删除状态目录 \(StateDir)")
    print("如不再使用，可手动删除 /Applications/AgentNotch.app")
    return 0
}

func runHelp() -> Int32 {
    print("""
    AgentNotch \(Version) —— 在 MacBook 的刘海处显示 Claude Code / Codex 的任务状态

    用法:
      AgentNotch                            启动显示程序（通常由 hook 自动拉起，无需手动运行）
      AgentNotch hook <claude|codex>        由 hook 调用，读取标准输入并更新状态
      AgentNotch install [claude|codex]     把 hook 写入 Claude Code / Codex 的配置（默认两者都装）
      AgentNotch uninstall [claude|codex]  移除 hook（默认两者都卸）
      AgentNotch status                     列出当前会话状态
      AgentNotch stat                       显示显示程序的内存与 CPU 占用
      AgentNotch reset                       清空所有会话状态
      AgentNotch doctor                      输出诊断报告（检查 hook、信任状态、刘海几何）
      AgentNotch doctor --ui                 打开诊断窗口，可查看结果并点按钮修复
      AgentNotch screens                    输出屏幕与刘海尺寸（排查用）
      AgentNotch display [编号|名称|main|auto]  查看/设置显示在哪个带刘海的屏上（多屏用）
    """)
    return 0
}

// MARK: - 诊断窗口（GUI 页面，与 doctor 命令共用同一套检查逻辑）

private var doctorStandalone = false

final class DoctorRowView: NSView {
    override var isFlipped: Bool { true }
    init(check: Check, width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 44))
        let mark = NSTextField(labelWithString: check.level.rawValue)
        mark.textColor = check.level.color
        mark.font = .systemFont(ofSize: 13, weight: .bold)
        mark.frame = NSRect(x: 8, y: 5, width: 18, height: 18)
        let title = NSTextField(labelWithString: check.title)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 30, y: 4, width: width - 40, height: 18)
        let detail = NSTextField(labelWithString: check.detail)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.toolTip = check.detail
        detail.frame = NSRect(x: 30, y: 22, width: width - 40, height: 18)
        addSubview(mark); addSubview(title); addSubview(detail)
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class DoctorListView: NSView {
    override var isFlipped: Bool { true }
    func refresh(_ checks: [Check], width: CGFloat) {
        subviews.forEach { $0.removeFromSuperview() }
        frame = NSRect(x: 0, y: 0, width: width, height: max(44, CGFloat(checks.count) * 44))
        for (i, c) in checks.enumerated() {
            let row = DoctorRowView(check: c, width: width)
            row.frame.origin.y = CGFloat(i) * 44
            addSubview(row)
        }
    }
}

final class DoctorWindowController: NSObject, NSWindowDelegate {
    static let shared = DoctorWindowController()
    var window: NSWindow?
    private var header: NSTextField!
    private var hint: NSTextField!
    private var scroll: NSScrollView!
    private var list = DoctorListView()
    private var restoreAccessory = false
    private var actionButtons: [NSButton] = []
    /// 首次运行引导：标题和提示不同，只保留「注册 hook」「刷新」等关键动作
    private var guided = false

    func show() {
        guided = false
        present()
    }

    /// 首次运行 / 未注册 hook 时的引导窗口：和诊断窗口是同一个，只是标题与提示更有指向性
    func showGuide() {
        guided = true
        present()
    }

    private func present() {
        if let w = window {
            if guided {
                w.title = "AgentNotch 开始使用"
                hint.stringValue = "还没注册 hook：点「注册 hook」写入 Claude Code / Codex 配置，然后让它们跑一个任务。"
                hint.textColor = .labelColor
                if !w.isVisible { w.makeKeyAndOrderFront(nil) }
                NSApp.activate(ignoringOtherApps: true)
                refresh()
                return
            }
            if w.isVisible {
                w.title = "AgentNotch 诊断"
                hint.stringValue = "检查 hook 注册、Codex 信任、刘海几何与显示程序状态；异常时可用下方按钮处理"
                hint.textColor = .secondaryLabelColor
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                refresh()
                return
            }
        }
        let W: CGFloat = 660, H: CGFloat = 560
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = guided ? "AgentNotch 开始使用" : "AgentNotch 诊断"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        let content = w.contentView!

        header = NSTextField(labelWithString: "")
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.frame = NSRect(x: 18, y: H - 44, width: W - 36, height: 20)
        header.autoresizingMask = [.width, .minYMargin]
        hint = NSTextField(labelWithString: guided
            ? "还没注册 hook：点「注册 hook」写入 Claude Code / Codex 配置，然后让它们跑一个任务。"
            : "检查 hook 注册、Codex 信任、刘海几何与显示程序状态；异常时可用下方按钮处理")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = guided ? .labelColor : .secondaryLabelColor
        hint.frame = NSRect(x: 18, y: H - 66, width: W - 36, height: 16)
        hint.autoresizingMask = [.width, .minYMargin]

        scroll = NSScrollView(frame: NSRect(x: 18, y: 100, width: W - 36, height: H - 176))
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = list
        content.addSubview(header); content.addSubview(hint); content.addSubview(scroll)

        let rows: [[(String, Selector)]] = [
            [("刷新", #selector(refreshAction)), ("重新注册 hook", #selector(reinstall)),
             ("清空状态", #selector(clearState)), ("重启显示程序", #selector(restartDisplay))],
            [("打开状态目录", #selector(openStateDir)), ("复制诊断报告", #selector(copyReport)),
             ("复制 /hooks 指引", #selector(copyGuide))]
        ]
        actionButtons = []
        for (r, row) in rows.enumerated() {
            let bw = (W - 36 - CGFloat(row.count - 1) * 8) / CGFloat(row.count)
            for (i, item) in row.enumerated() {
                let b = NSButton(title: item.0, target: self, action: item.1)
                b.bezelStyle = .rounded
                b.font = .systemFont(ofSize: 11)
                b.frame = NSRect(x: 18 + CGFloat(i) * (bw + 8), y: 52 - CGFloat(r) * 34, width: bw, height: 28)
                b.autoresizingMask = [.width, .minYMargin]
                content.addSubview(b)
                actionButtons.append(b)
            }
        }
        // 多块带刘海的屏幕时，在按钮区上方加一行屏幕切换
        let notched = NSScreen.screens.filter { notchMetrics($0) != nil }
        if notched.count > 1 {
            let label = NSTextField(labelWithString: "刘海显示屏幕：")
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 18, y: 118, width: 96, height: 18)
            label.autoresizingMask = [.width, .minYMargin]
            content.addSubview(label)
            let current = targetNotchedScreen()?.localizedName ?? ""
            let pref = ((try? String(contentsOfFile: ScreenPrefFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            for (i, sc) in notched.enumerated() {
                let b = NSButton(radioButtonWithTitle: sc.localizedName, target: self, action: #selector(pickScreen(_:)))
                b.font = .systemFont(ofSize: 11)
                b.tag = i
                b.state = sc.localizedName == current ? .on : .off
                b.frame = NSRect(x: 118 + CGFloat(i) * 180, y: 116, width: 172, height: 18)
                b.autoresizingMask = [.width, .minYMargin]
                content.addSubview(b)
            }
            let auto = NSButton(radioButtonWithTitle: "跟随主屏", target: self, action: #selector(pickScreen(_:)))
            auto.font = .systemFont(ofSize: 11)
            auto.tag = -1
            auto.state = pref.isEmpty ? .on : .off
            auto.frame = NSRect(x: 118, y: 96, width: 172, height: 18)
            auto.autoresizingMask = [.width, .minYMargin]
            content.addSubview(auto)
        }
        window = w
        refresh()
        if NSApp.activationPolicy() == .accessory {
            restoreAccessory = true
            NSApp.setActivationPolicy(.regular)
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func refresh() {
        let checks = collectChecks()
        let ok = checks.filter { $0.level == .ok }.count
        let warn = checks.filter { $0.level == .warn }.count
        let fail = checks.filter { $0.level == .fail }.count
        header.stringValue = (guided ? "首次使用：" : "") + "\(ok) 项正常 · \(warn) 项提醒 · \(fail) 项异常"
        header.textColor = fail > 0 ? .systemRed : (warn > 0 ? .systemOrange : .systemGreen)
        list.refresh(checks, width: scroll.contentSize.width)
        // 引导模式下，关键按钮文案更直接
        if guided, let first = actionButtons.first(where: { $0.title == "重新注册 hook" }) {
            let bothEmpty = hookStats("claude").positions.isEmpty && hookStats("codex").positions.isEmpty
            first.title = bothEmpty ? "注册 hook（开始使用）" : "重新注册 hook"
            first.keyEquivalent = "\r"
        }
    }

    /// 屏幕单选：tag >= 0 选对应屏幕；tag == -1 表示跟随主屏（删除偏好）
    @objc func pickScreen(_ sender: NSButton) {
        let notched = notchedScreens()
        if sender.tag < 0 {
            saveScreenPref(nil)
        } else {
            guard sender.tag < notched.count else { return }
            saveScreenPref(notched[sender.tag])
        }
        let buttons = sender.superview?.subviews.compactMap { $0 as? NSButton } ?? []
        for b in buttons where b.action == #selector(pickScreen(_:)) {
            b.state = b.tag == sender.tag ? .on : .off
        }
        refresh()
    }

    @objc func refreshAction() { refresh() }

    @objc func reinstall() {
        for tool in ["claude", "codex"] {
            _ = installHooks(tool: tool, specs: tool == "claude" ? claudeHookSpecs : codexHookSpecs)
        }
        // 引导模式下注册完成：提示后把标题改回诊断，避免用户反复点
        if guided {
            let cs = hookStats("claude"), xs = hookStats("codex")
            if (!cs.positions.isEmpty || !xs.positions.isEmpty) {
                guided = false
                window?.title = "AgentNotch 诊断"
                hint.stringValue = "已注册 hook。Claude Code 直接可用；Codex 还需在 Codex 里输入 /hooks 信任带 AgentNotch 的条目。"
                hint.textColor = .labelColor
            }
        }
        refresh()
    }

    @objc func clearState() {
        for f in sessionFiles() { try? FileManager.default.removeItem(atPath: f) }
        refresh()
    }

    @objc func restartDisplay() {
        if let pid = displayPid() { kill(pid_t(pid), SIGTERM) }
        try? FileManager.default.removeItem(atPath: PidFile)
        // 重启时不等旧进程，直接拉起一个新的显示程序
        ownerPid = 0
        launchApp(at: Bundle.main.bundlePath)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.refresh() }
    }

    @objc func openStateDir() {
        try? FileManager.default.createDirectory(atPath: StateDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: StateDir))
    }

    @objc func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doctorText(), forType: .string)
    }

    @objc func copyGuide() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("在 Codex 里输入 /hooks，把带 AgentNotch 的条目设为信任，然后重启 Codex 或 ChatGPT 桌面版。", forType: .string)
    }

    func windowWillClose(_ notification: Notification) {
        if doctorStandalone { NSApp.terminate(nil) }
        else if restoreAccessory { NSApp.setActivationPolicy(.accessory); restoreAccessory = false }
    }
}

func runDoctorUI() -> Never {
    doctorStandalone = true
    DoctorWindowController.shared.show()
    NSApplication.shared.run()
    exit(0)
}

/// 内部测试命令（--test-click）：构造 IslandView，模拟点击「显示屏幕」行展开子菜单，再选择第二块屏
func runClickTest() -> Int32 {
    let v = IslandView(frame: NSRect(x: 0, y: 0, width: 460, height: 128))
    v.notchedScreenNames = ["内屏", "外屏"]
    v.currentScreenName = ""
    var picked: String?
    v.onPickScreen = { picked = $0 }
    let ctx = CGContext(data: nil, width: 460, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    func drawOnce() {
        let h = v.expandedSize.1
        v.setFrameSize(NSSize(width: 460, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        v.draw(v.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }
    v.hover = true
    drawOnce()
    guard let row = v.screenRowFrame else { print("FAIL 没有屏幕行"); return 1 }
    v.handleClick(CGPoint(x: row.midX, y: row.midY))
    let h1 = v.expandedSize.1
    drawOnce()
    let keys = v.screenMenuFrames.keys.sorted()
    guard let r = v.screenMenuFrames["外屏"] else { print("FAIL 子菜单缺少外屏：\(keys)"); return 1 }
    v.handleClick(CGPoint(x: r.midX, y: r.midY))
    print("row=\(row) menuOpenAfterFirstClick=\(keys.count > 0) expandedH=\(h1) submenu=\(keys) picked=\(picked ?? "nil")")
    return picked == "外屏" ? 0 : 1
}

// MARK: - 入口

let args = CommandLine.arguments
if args.count >= 2 && args[1] == "--test-click" {
    exit(runClickTest())
}
if args.count >= 2 && args[1] == "--selftest" {
    for sc in NSScreen.screens {
        let m = notchMetrics(sc)
        print("screen name=\(sc.localizedName) frame=\(sc.frame) notch=\(m.map { "\(Int($0.w))x\(Int($0.h))" } ?? "none") main=\(sc == NSScreen.main)")
    }
    if args.count >= 3, args[2] == "--resolve" {
        let (sc, err) = resolveScreenTarget(args.count >= 4 ? args[3] : "")
        print("resolve \(args.count >= 4 ? args[3] : "") => \(sc?.localizedName ?? "NONE") err=\(err ?? "none")")
    }
    print("target=\(targetNotchedScreen()?.localizedName ?? "NONE")")
    exit(0)
}
if args.count >= 2 {
    switch args[1] {
    case "help", "-h", "--help": exit(runHelp())
    case "install":
        let t = args.count >= 3 ? [args[2]] : ["claude", "codex"]
        if t.contains(where: { $0 != "claude" && $0 != "codex" }) { print("未知工具：\(args[2])"); exit(2) }
        exit(runInstall(tools: t))
    case "uninstall":
        let t = args.count >= 3 ? [args[2]] : ["claude", "codex"]
        if t.contains(where: { $0 != "claude" && $0 != "codex" }) { print("未知工具：\(args[2])"); exit(2) }
        exit(runUninstall(tools: t))
    case "hook":
        if args.count >= 3 { exit(runHook(tool: args[2])) }
        print("用法: AgentNotch hook <claude|codex>"); exit(2)
    case "reset":
        let files = (try? FileManager.default.contentsOfDirectory(atPath: SessionsDir)) ?? []
        for f in files where f.hasSuffix(".json") { try? FileManager.default.removeItem(atPath: SessionsDir + "/" + f) }
        print("已清空")
        exit(0)
    case "status": exit(runStatus())
    case "doctor":
        if args.contains("--ui") { runDoctorUI() }
        exit(runDoctorCLI())
    case "screens": exit(runScreens())
    case "display":
        let rest = Array(args.dropFirst(2))
        let json = rest.contains("--json")
        let target = rest.first { !$0.hasPrefix("--") }
        exit(runDisplay(target, json: json))
    case "stat": exit(runStat())
    default:
        print("未知命令：\(args[1])\n")
        _ = runHelp()
        exit(2)
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
