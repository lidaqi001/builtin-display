import AppKit
import Foundation

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let size: CGFloat = 1024

func makeIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    // rounded square background with blue→indigo gradient
    let rect = NSRect(x: 64, y: 64, width: 896, height: 896)
    let path = NSBezierPath(roundedRect: rect, xRadius: 200, yRadius: 200)
    let grad = NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.95, alpha: 1),
                                   NSColor(calibratedRed: 0.35, green: 0.20, blue: 0.80, alpha: 1)])!
    grad.draw(in: path, angle: 90)

    // draw an SF Symbol (laptop with slash = built-in display off) in white
    let cfg = NSImage.SymbolConfiguration(pointSize: 520, weight: .semibold)
    if let sym = NSImage(systemSymbolName: "laptopcomputer.slash", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let s = sym.size
        let target = NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height)
        let tinted = NSImage(size: s)
        tinted.lockFocus()
        sym.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor.white.set()
        NSRect(origin: .zero, size: s).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
    }
    img.unlockFocus()
    return img
}

let img = makeIcon()
guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fputs("failed to render icon\n", stderr); exit(1)
}
try! png.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("icon_1024.png"))
print("wrote icon_1024.png")
