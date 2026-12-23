// BuiltinDisplay — 菜单栏 AppKit 界面：只用外接屏时关掉 MacBook 内置屏。
// 逻辑与 builtin-display 命令行相同（CGSConfigureDisplayEnabled 私有 API）。
// 菜单栏图标固定为应用 logo 图形（绿底白图案 = 内置屏已关；白底绿图案 = 内置屏开）。
//
// 重要：执行过 CGSConfigureDisplayEnabled 的进程，其自身的显示器列表会过期；
// 而且长时间运行的进程对“物理拔线”的在线列表刷新并不可靠。
// 因此所有状态查询与“拔掉外接屏后自动恢复内置屏”都交给每次全新启动的短命子进程：
//   --status  打印 "<内置屏id或0> <外接屏数量>"
//   --check   没有外接屏且内置屏不在线时打开内置屏；exit 2=已恢复 3=内置屏已在线 0=无需处理
//   --watch   每 0.5 秒跑一次 --check，直到内置屏恢复或已在线

import AppKit
import CoreGraphics
import Foundation

@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}
func builtinDisplay() -> CGDirectDisplayID? { onlineDisplays().first { CGDisplayIsBuiltin($0) != 0 } }
func activeExternals() -> [CGDirectDisplayID] { onlineDisplays().filter { CGDisplayIsBuiltin($0) == 0 && CGDisplayIsActive($0) != 0 } }

/// 真正“有名字”的外接屏数量。拔掉外接屏后系统有时会留下一个 1920x1080 的
/// 幽灵屏（名字为空、system_profiler 显示为 "Display"）仍标为在线/激活，
/// 这时不能算作可用外接屏，否则无法触发内置屏恢复。
func usableExternalCount() -> Int {
    NSScreen.screens.filter { s in
        let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return id != 0 && CGDisplayIsBuiltin(id) == 0 && CGDisplayIsActive(id) != 0 && !s.localizedName.isEmpty
    }.count
}

func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Bool {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else { return false }
    let err = CGSConfigureDisplayEnabled(config, id, enabled)
    guard err == .success else {
        CGCancelDisplayConfiguration(config)
        return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

let stateFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".builtin-display-id")
let desiredFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".builtin-display-desired")

/// 用户上一次选择的期望状态：true = 只用外接屏（内置屏关）。默认 false。
func desiredOff() -> Bool {
    let v = (try? String(contentsOf: desiredFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return v == "off"
}
func setDesiredOff(_ off: Bool) {
    try? (off ? "off" : "on").write(to: desiredFile, atomically: true, encoding: .utf8)
}

func savedBuiltinID() -> CGDirectDisplayID {
    if let id = builtinDisplay() { return id }
    let saved = (try? String(contentsOf: stateFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return saved.flatMap { CGDirectDisplayID($0) } ?? 1
}

func execSelf(_ args: [String], captureOutput: Bool = false) -> (String, Int32) {
    let p = Process()
    p.executableURL = Bundle.main.executableURL
    p.arguments = args
    let pipe = Pipe()
    if captureOutput { p.standardOutput = pipe }
    do { try p.run() } catch { return ("", -1) }
    var data = Data()
    if captureOutput { data = pipe.fileHandleForReading.readDataToEndOfFile() }
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
}

// MARK: - 子进程模式

if CommandLine.arguments.contains("--status") {
    print("\(builtinDisplay() ?? 0) \(usableExternalCount())")
    exit(0)
}

// --reconcile：按“期望状态”调和一次显示器状态。
//   exit 10 = 执行了变更（需要换一个全新进程继续守着）
//   exit 3  = 已是期望状态（继续守）
//   exit 0  = 期望为开，已满足
if CommandLine.arguments.contains("--reconcile") {
    let exts = usableExternalCount()
    let on = builtinDisplay()
    if desiredOff() {
        if exts > 0 {
            if let id = on { if setEnabled(id, false) { exit(10) } }
            exit(3)                        // 已是仅外接屏
        } else {
            if on == nil {
                if setEnabled(savedBuiltinID(), true) { exit(10) }   // 没外接屏 → 安全恢复内置屏
            }
            exit(3)                        // 内置屏已亮，继续等外接屏回来
        }
    } else {
        if on == nil { if setEnabled(savedBuiltinID(), true) { exit(10) } }
        exit(3)
    }
}

// 事件驱动：监听显示器配置变化（插拔外接屏 / 锁屏唤醒）立即调和；另留 5 秒兜底轮询。
func runReconcile() {
    let (_, code) = execSelf(["--reconcile"])
    if code == 10 { exit(0) }   // 刚改了配置 → 退出，由 App 换新进程重新守
}

let displayCallback: CGDisplayReconfigurationCallBack = { _, flags, _ in
    if flags.contains(.beginConfigurationFlag) { return }
    // 显示器配置变更后稍等系统稳定再调和
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runReconcile() }
}

if CommandLine.arguments.contains("--watch") {
    CGDisplayRegisterReconfigurationCallback(displayCallback, nil)
    let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
        runReconcile()
    }
    RunLoop.main.add(timer, forMode: .common)
    runReconcile()      // 启动立即核对一次
    RunLoop.main.run()
    exit(0)
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()

    let builtinOnItem = NSMenuItem(title: "内置屏", action: nil, keyEquivalent: "")
    let offItem = NSMenuItem(title: "关闭内置屏（只用外接屏）", action: #selector(off), keyEquivalent: "")
    let onItem = NSMenuItem(title: "打开内置屏", action: #selector(on), keyEquivalent: "")

    var watcher: Process?
    var builtinID: CGDirectDisplayID = 0
    var externals = 0

    var builtinOn: Bool { builtinID != 0 }

    /// 用独立子进程查询当前显示器状态（主进程自己的列表可能过期）
    func queryState() {
        let (out, _) = execSelf(["--status"], captureOutput: true)
        let parts = out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        if parts.count >= 2 {
            builtinID = CGDirectDisplayID(parts[0]) ?? 0
            externals = Int(parts[1]) ?? 0
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = statusImage()
            button.imagePosition = .imageOnly
            button.toolTip = "内置屏开关"
        }

        menu.delegate = self
        offItem.target = self
        onItem.target = self
        let refreshItem = NSMenuItem(title: "刷新状态", action: #selector(refresh), keyEquivalent: "")
        refreshItem.target = self
        let quitItem = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        menu.addItem(builtinOnItem)
        menu.addItem(.separator())
        menu.addItem(offItem)
        menu.addItem(onItem)
        menu.addItem(.separator())
        menu.addItem(refreshItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu

        queryState()
        if desiredOff() || !builtinOn { startWatcher() }
        updateMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        queryState()
        updateMenu()
    }

    func statusImage() -> NSImage? {
        let name = builtinOn ? "status_inactive" : "status_active"
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = false
        img.size = NSSize(width: 20, height: 20)
        return img
    }

    func updateMenu() {
        let on = builtinOn
        builtinOnItem.title = on
            ? "内置屏：开 · 外接屏：\(externals)"
            : "内置屏：关 · 外接屏：\(externals)"
        offItem.isEnabled = on && externals > 0
        onItem.isEnabled = !on
        statusItem.button?.image = statusImage()
    }

    func startWatcher() {
        if let w = watcher, w.isRunning { return }
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--watch"]
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.watcher = nil
                self?.queryState()
                self?.updateMenu()
                if desiredOff() { self?.startWatcher() }   // 换新进程继续守
            }
        }
        do { try p.run(); watcher = p } catch { watcher = nil }
    }

    func stopWatcher() {
        watcher?.terminate()
        watcher = nil
    }

    @objc func off() {
        queryState()
        guard builtinID != 0, externals > 0 else { updateMenu(); return }
        try? String(builtinID).write(to: stateFile, atomically: true, encoding: .utf8)
        setDesiredOff(true)
        if setEnabled(builtinID, false) {
            builtinID = 0
            startWatcher()
        }
        updateMenu()
    }

    @objc func on() {
        setDesiredOff(false)
        queryState()
        if builtinID == 0 { _ = setEnabled(savedBuiltinID(), true) }
        stopWatcher()
        queryState()
        updateMenu()
    }

    @objc func refresh() {
        queryState()
        updateMenu()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
