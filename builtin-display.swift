// builtin-display — 只用外接屏时关掉 MacBook 内置屏（Apple Silicon）。
//
// 用法：
//   builtin-display list    列出当前在线显示器
//   builtin-display status  内置屏开/关状态 + 是否有外接屏
//   builtin-display off     关闭内置屏（没有活动外接屏时拒绝执行）
//   builtin-display on      重新打开内置屏
//
// 原理：通过 CoreGraphics 私有调用 CGSConfigureDisplayEnabled 把内置屏
// 从显示布局里移除（等同于 BetterDisplay 的 Disconnect）。
// 关屏后同进程的显示器列表会过期，所以 on 用上次保存的 id 重新启用。

import CoreGraphics
import Foundation

@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

setvbuf(stdout, nil, _IOLBF, 0)

let home = FileManager.default.homeDirectoryForCurrentUser
let stateFile = home.appendingPathComponent(".builtin-display-id")

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

func builtinDisplay() -> CGDirectDisplayID? {
    onlineDisplays().first { CGDisplayIsBuiltin($0) != 0 }
}

func activeExternals() -> [CGDirectDisplayID] {
    onlineDisplays().filter { CGDisplayIsBuiltin($0) == 0 && CGDisplayIsActive($0) != 0 }
}

func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Bool {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else { return false }
    let err = CGSConfigureDisplayEnabled(config, id, enabled)
    guard err == .success else {
        CGCancelDisplayConfiguration(config)
        fputs("CGSConfigureDisplayEnabled failed: \(err.rawValue)\n", stderr)
        return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

func printDisplays() {
    for id in onlineDisplays() {
        let b = CGDisplayBounds(id)
        print("id \(id)\t\(CGDisplayIsBuiltin(id) != 0 ? "built-in" : "external")\t" +
              "\(Int(b.width))x\(Int(b.height)) at (\(Int(b.origin.x)),\(Int(b.origin.y)))" +
              "\(CGDisplayIsMain(id) != 0 ? "\tmain" : "")")
    }
}

let cmd = CommandLine.arguments.dropFirst().first ?? "list"

switch cmd {
case "list":
    printDisplays()
    print("active external: \(activeExternals().count)")
    if builtinDisplay() == nil { print("built-in: off") }

case "status":
    printDisplays()
    print("active external: \(activeExternals().count)")
    print("built-in: \(builtinDisplay() != nil ? "on" : "off")")

case "off":
    guard let id = builtinDisplay() else {
        print("内置屏已经关闭（或不在线）。")
        exit(0)
    }
    guard !activeExternals().isEmpty else {
        fputs("拒绝执行：没有活动的显示器，关闭内置屏后将没有屏幕可用。\n", stderr)
        exit(1)
    }
    try? String(id).write(to: stateFile, atomically: true, encoding: .utf8)
    if setEnabled(id, false) {
        print("内置屏 \(id) 已关闭，只剩外接屏。恢复：builtin-display on")
    } else {
        exit(1)
    }

case "on":
    if let id = builtinDisplay() {
        print("内置屏 \(id) 已经是开启状态。")
        exit(0)
    }
    let saved = (try? String(contentsOf: stateFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let id: CGDirectDisplayID = saved.flatMap { CGDirectDisplayID($0) } ?? 1
    if setEnabled(id, true) {
        print("内置屏 \(id) 已重新开启。")
    } else {
        exit(1)
    }

default:
    fputs("usage: builtin-display [list|status|off|on]\n", stderr)
    exit(2)
}
