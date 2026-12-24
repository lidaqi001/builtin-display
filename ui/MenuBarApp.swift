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
import Darwin
import IOKit.ps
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

// MARK: - 系统状态（CPU 使用率/温度、内存、负载、电池）

struct StatsSample {
    var cpuPct: Double?
    var cpuTemp: Double?
    var gpuTemp: Double?
    var memUsedGB: Double = 0
    var memTotalGB: Double = 0
    var load: [Double] = [0, 0, 0]
    var batteryPct: Int?
    var batteryState: String = ""
}

var prevCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

func sampleCPUUsage() -> Double? {
    var info = host_cpu_load_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ip in
            host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, ip, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    let cur = (info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3) // user, system, idle, nice
    defer { prevCPUTicks = cur }
    guard let prev = prevCPUTicks else { return nil }
    let du = Double(cur.0 &- prev.user), ds = Double(cur.1 &- prev.system)
    let di = Double(cur.2 &- prev.idle), dn = Double(cur.3 &- prev.nice)
    let total = du + ds + di + dn
    guard total > 0 else { return nil }
    return (du + ds + dn) / total * 100
}

func sampleMemory() -> (usedGB: Double, totalGB: Double) {
    var total: UInt64 = 0
    var size = MemoryLayout<UInt64>.size
    sysctlbyname("hw.memsize", &total, &size, nil, 0)
    var pageSize: vm_size_t = 0
    host_page_size(mach_host_self(), &pageSize)
    var vm = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &vm) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ip in
            host_statistics64(mach_host_self(), HOST_VM_INFO64, ip, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (0, Double(total) / 1_073_741_824) }
    let internalP = Double(vm.internal_page_count) - Double(vm.purgeable_count)
    let usedBytes = (internalP + Double(vm.wire_count) + Double(vm.compressor_page_count)) * Double(pageSize)
    return (max(0, usedBytes) / 1_073_741_824, Double(total) / 1_073_741_824)
}

func loadAverages() -> [Double] {
    var loads = [Double](repeating: 0, count: 3)
    if getloadavg(&loads, 3) < 0 { return [0, 0, 0] }
    return loads
}

func batteryStatus() -> (pct: Int?, state: String) {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
        return (nil, "")
    }
    for src in sources {
        guard let desc = IOPSGetPowerSourceDescription(snapshot, src)?.takeUnretainedValue() as? [String: Any] else { continue }
        if (desc[kIOPSPowerSourceStateKey as String] as? String) == kIOPSInternalBatteryType as String || desc[kIOPSIsPresentKey as String] as? Bool == true {
            let pct = desc[kIOPSCurrentCapacityKey as String] as? Int
            let charging = desc[kIOPSIsChargingKey as String] as? Bool ?? false
            let ac = (desc[kIOPSPowerSourceStateKey as String] as? String) == kIOPSACPowerValue as String
            let state = charging ? "充电中" : (ac ? "已插电" : "电池供电")
            if pct != nil { return (pct, state) }
        }
    }
    return (nil, "")
}

func smctempValue(_ flag: String) -> Double? {
    for path in ["/opt/homebrew/bin/smctemp", "/usr/local/bin/smctemp"] where FileManager.default.isExecutableFile(atPath: path) {
        let (out, code) = execBinary(path, [flag])
        if code == 0, let v = Double(out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces).first ?? "") {
            return v
        }
    }
    return nil
}

func execBinary(_ path: String, _ args: [String]) -> (String, Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ("", -1) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
}

// MARK: - 子进程模式

if CommandLine.arguments.contains("--stats") {
    let cpu = sampleCPUUsage()
    usleep(200_000)
    let cpu2 = sampleCPUUsage()   // 第一次只记录基准，第二次才有使用率
    let mem = sampleMemory()
    let loads = loadAverages()
    let bat = batteryStatus()
    print(String(format: "CPU %.0f%%%@", cpu2 ?? cpu ?? 0,
                 smctempValue("-c").map { String(format: " · %.1f°C", $0) } ?? ""))
    if let g = smctempValue("-g") { print(String(format: "GPU %.1f°C", g)) }
    print(String(format: "内存 %.1f / %.0f GB", mem.usedGB, mem.totalGB))
    print(String(format: "负载 %.2f / %.2f / %.2f", loads[0], loads[1], loads[2]))
    if let pct = bat.pct { print("电池 \(pct)% · \(bat.state)") }
    exit(0)
}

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

// MARK: - 可点击的自绘菜单行（与信息行统一风格）

final class MenuActionRow: NSView {
    var onClick: (() -> Void)?
    var rowEnabled = true { didSet { updateStyle() } }
    private var hovered = false { didSet { updateStyle() } }
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronLabel = NSTextField(labelWithString: "›")

    init(title: String, symbol: String, width: CGFloat = 260) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 26))
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        img?.isTemplate = true
        iconView.image = img
        iconView.imageScaling = .scaleProportionallyDown
        iconView.frame = NSRect(x: 14, y: 5, width: 16, height: 16)
        iconView.contentTintColor = .labelColor
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.menuFont(ofSize: 0)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.sizeToFit()
        var tf = titleLabel.frame
        tf.origin.x = 38
        tf.size.width = width - 38 - 34
        tf.origin.y = round((bounds.height - tf.height) / 2)
        titleLabel.frame = tf
        addSubview(titleLabel)

        chevronLabel.font = NSFont.menuFont(ofSize: 0)
        chevronLabel.alignment = .right
        chevronLabel.sizeToFit()
        var cf = chevronLabel.frame
        cf.origin.x = width - 14 - cf.width
        cf.origin.y = round((bounds.height - cf.height) / 2)
        chevronLabel.frame = cf
        addSubview(chevronLabel)

        updateStyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setTitle(_ s: String) { titleLabel.stringValue = s }
    func setEnabled(_ e: Bool) { rowEnabled = e }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {
        if rowEnabled { onClick?() }
    }

    private func updateStyle() {
        let active = hovered && rowEnabled
        let fg: NSColor = !rowEnabled ? .disabledControlTextColor : (active ? .white : .labelColor)
        titleLabel.textColor = fg
        iconView.contentTintColor = fg
        chevronLabel.textColor = active ? .white : (rowEnabled ? .secondaryLabelColor : .disabledControlTextColor)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered && rowEnabled {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
    }
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()

    // 非点击的信息行用自绘文本视图：不会高亮、不会触发菜单选择
    let builtinOnItem = NSMenuItem()
    let toggleItem = NSMenuItem()
    let cpuItem = NSMenuItem()
    let gpuItem = NSMenuItem()
    let memItem = NSMenuItem()
    let loadItem = NSMenuItem()
    let batteryItem = NSMenuItem()
    let refreshItem = NSMenuItem()

    var headerField: NSTextField!
    var cpuField: NSTextField!
    var gpuField: NSTextField!
    var memField: NSTextField!
    var loadField: NSTextField!
    var batteryField: NSTextField!
    var toggleRow: MenuActionRow!
    var refreshRow: MenuActionRow!
    var refreshSpinner: NSProgressIndicator!

    var lastStatsRefresh = Date.distantPast
    let statsMinInterval: TimeInterval = 5
    var isRefreshing = false
    var cooldownTimer: Timer?
    var hasStats = false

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
        }

        menu.delegate = self

        // 信息行
        headerField = makeInfoItem(builtinOnItem)
        cpuField = makeInfoItem(cpuItem)
        gpuField = makeInfoItem(gpuItem)
        memField = makeInfoItem(memItem)
        loadField = makeInfoItem(loadItem)
        batteryField = makeInfoItem(batteryItem)

        // 可点击行：和内置屏开关完全一致的样式
        toggleRow = MenuActionRow(title: "关闭内置屏（只用外接屏）", symbol: "power")
        toggleRow.onClick = { [weak self] in
            guard let self = self else { return }
            self.toggle()
            self.updateMenu()
        }
        toggleItem.view = toggleRow

        refreshRow = MenuActionRow(title: "刷新状态", symbol: "arrow.clockwise")
        refreshRow.onClick = { [weak self] in self?.refresh() }
        refreshItem.view = refreshRow
        refreshSpinner = NSProgressIndicator(frame: NSRect(x: 260 - 54, y: 5, width: 16, height: 16))
        refreshSpinner.style = .spinning
        refreshSpinner.controlSize = .small
        refreshSpinner.isDisplayedWhenStopped = false
        refreshSpinner.isHidden = true
        refreshRow.addSubview(refreshSpinner)

        let quitItem = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        menu.addItem(builtinOnItem)
        menu.addItem(.separator())
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        for item in [cpuItem, gpuItem, memItem, loadItem, batteryItem] {
            menu.addItem(item)
        }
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
        updateStats()
    }

    // MARK: 信息行

    func makeInfoItem(_ item: NSMenuItem) -> NSTextField {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.frame = NSRect(x: 14, y: 2, width: 232, height: 18)
        field.drawsBackground = false
        field.isBordered = false
        field.isEditable = false
        field.isSelectable = false
        container.addSubview(field)
        item.view = container
        return field
    }

    func setStat(_ field: NSTextField, label: String, value: String, color: NSColor = .labelColor) {
        let labelFont = NSFont.menuFont(ofSize: 0)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: labelFont.pointSize, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: 52, options: [:])]
        let m = NSMutableAttributedString(string: label + "\t",
            attributes: [.font: labelFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        m.append(NSAttributedString(string: value, attributes: [.font: valueFont, .foregroundColor: color]))
        field.attributedStringValue = m
    }

    func setStatParts(_ field: NSTextField, label: String, parts: [(String, NSColor)]) {
        let labelFont = NSFont.menuFont(ofSize: 0)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: labelFont.pointSize, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: 52, options: [:])]
        let m = NSMutableAttributedString(string: label + "\t",
            attributes: [.font: labelFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        for (i, part) in parts.enumerated() {
            if i > 0 { m.append(NSAttributedString(string: "  ", attributes: [.font: valueFont])) }
            m.append(NSAttributedString(string: part.0, attributes: [.font: valueFont, .foregroundColor: part.1]))
        }
        field.attributedStringValue = m
    }

    func tempColor(_ t: Double) -> NSColor {
        if t >= 85 { return .systemRed }
        if t >= 70 { return .systemOrange }
        return .labelColor
    }

    func showLoadingRows() {
        for (field, label) in [(cpuField, "CPU"), (gpuField, "GPU"), (memField, "内存"),
                               (loadField, "负载"), (batteryField, "电池")] {
            setStat(field!, label: label, value: "⟳", color: .tertiaryLabelColor)
        }
        gpuItem.isHidden = false
        batteryItem.isHidden = false
    }

    /// 刷新完成后进入 5 秒冷却：按钮变灰并显示倒计时，结束后自动恢复可点
    func updateCooldownUI() {
        guard !isRefreshing else { return }
        let remain = statsMinInterval - Date().timeIntervalSince(lastStatsRefresh)
        if remain > 0 {
            refreshRow?.setTitle("刷新状态（\(Int(ceil(remain)))s）")
            refreshRow?.setEnabled(false)
        } else {
            cooldownTimer?.invalidate(); cooldownTimer = nil
            refreshRow?.setTitle("刷新状态")
            refreshRow?.setEnabled(true)
        }
    }

    func updateStats(manual: Bool = false) {
        if isRefreshing { return }
        let now = Date()
        if now.timeIntervalSince(lastStatsRefresh) < statsMinInterval {
            updateCooldownUI()
            return
        }
        cooldownTimer?.invalidate(); cooldownTimer = nil
        lastStatsRefresh = now
        isRefreshing = true
        refreshRow?.setTitle("刷新状态")
        refreshRow?.setEnabled(false)
        refreshSpinner?.isHidden = false
        refreshSpinner?.startAnimation(nil)
        if !hasStats { showLoadingRows() }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = sampleCPUUsage()
            usleep(250_000)
            let cpu = sampleCPUUsage()
            let cpuTemp = smctempValue("-c")
            let gpuTemp = smctempValue("-g")
            let mem = sampleMemory()
            let loads = loadAverages()
            let bat = batteryStatus()
            DispatchQueue.main.async {
                self.applyStats(cpu: cpu, cpuTemp: cpuTemp, gpuTemp: gpuTemp, mem: mem, loads: loads, bat: bat)
                self.isRefreshing = false
                self.hasStats = true
                self.refreshSpinner?.stopAnimation(nil)
                self.refreshSpinner?.isHidden = true
                self.updateCooldownUI()
                self.cooldownTimer?.invalidate()
                let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                    self?.updateCooldownUI()
                }
                self.cooldownTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    func applyStats(cpu: Double?, cpuTemp: Double?, gpuTemp: Double?,
                    mem: (usedGB: Double, totalGB: Double), loads: [Double],
                    bat: (pct: Int?, state: String)) {
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

        var cpuValue = cpu.map { String(format: "%.0f%%", $0) } ?? "—"
        var cpuColor = NSColor.labelColor
        if let t = cpuTemp {
            cpuValue += String(format: " · %.1f°C", t)
            cpuColor = tempColor(t)
        }
        setStat(cpuField, label: "CPU", value: cpuValue, color: cpuColor)

        if let gt = gpuTemp {
            gpuItem.isHidden = false
            setStat(gpuField, label: "GPU", value: String(format: "%.1f°C", gt), color: tempColor(gt))
        } else {
            gpuItem.isHidden = true
        }

        let memPct = mem.totalGB > 0 ? mem.usedGB / mem.totalGB * 100 : 0
        let memColor: NSColor = memPct >= 92 ? .systemRed : (memPct >= 85 ? .systemOrange : .labelColor)
        setStat(memField, label: "内存", value: String(format: "%.1f / %.0f GB · %.0f%%", mem.usedGB, mem.totalGB, memPct), color: memColor)

        func loadColorAndDesc(_ v: Double) -> (NSColor, String) {
            if v > cores * 2 { return (.systemRed, "过高") }
            if v > cores { return (.systemOrange, "偏高") }
            return (.systemGreen, "正常")
        }
        let l1 = loadColorAndDesc(loads[0]), l5 = loadColorAndDesc(loads[1]), l15 = loadColorAndDesc(loads[2])
        setStatParts(loadField, label: "负载", parts: [
            (String(format: "%.2f", loads[0]), l1.0),
            (String(format: "%.2f", loads[1]), l5.0),
            (String(format: "%.2f", loads[2]), l15.0)
        ])
        let loadTip = String(format: "系统负载（1 / 5 / 15 分钟平均）\n1 分钟：%.2f（%@）\n5 分钟：%.2f（%@）\n15 分钟：%.2f（%@）\n本机 %d 核：高于核数=偏高，高于 2 倍=过高",
                             loads[0], l1.1, loads[1], l5.1, loads[2], l15.1, Int(cores))
        loadField.toolTip = loadTip
        loadField.superview?.toolTip = loadTip

        if let pct = bat.pct {
            batteryItem.isHidden = false
            setStat(batteryField, label: "电池", value: "\(pct)% · \(bat.state)")
        } else {
            batteryItem.isHidden = true
        }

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
        headerField?.attributedStringValue = NSAttributedString(
            string: on ? "内置屏：开 · 外接屏：\(externals)" : "内置屏：关 · 外接屏：\(externals)",
            attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor])
        toggleRow?.setTitle(on ? "关闭内置屏（只用外接屏）" : "打开内置屏")
        toggleRow?.setEnabled(on ? (externals > 0) : true)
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

    @objc func toggle() {
        queryState()
        if builtinOn {
            guard builtinID != 0, externals > 0 else { updateMenu(); return }
        }
        let turningOff = builtinOn
        menu.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let alert = NSAlert()
            if turningOff {
                alert.messageText = "关闭内置屏？"
                alert.informativeText = "将关闭笔记本内置屏幕，只保留外接屏。"
                alert.addButton(withTitle: "关闭内置屏")
            } else {
                alert.messageText = "打开内置屏？"
                alert.informativeText = "将重新启用笔记本内置屏幕。"
                alert.addButton(withTitle: "打开内置屏")
            }
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            if turningOff {
                try? String(self.builtinID).write(to: stateFile, atomically: true, encoding: .utf8)
                setDesiredOff(true)
                if setEnabled(self.builtinID, false) {
                    self.builtinID = 0
                    self.startWatcher()
                }
            } else {
                setDesiredOff(false)
                _ = setEnabled(savedBuiltinID(), true)
                self.stopWatcher()
                self.queryState()
            }
            self.updateMenu()
        }
    }

    @objc func refresh() {
        queryState()
        updateMenu()
        updateStats(manual: true)      // 原地更新，菜单保持打开
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
