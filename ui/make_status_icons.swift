import AppKit
let px: CGFloat = 40
func render(active: Bool, path: String) {
    let bg: NSColor = active ? NSColor(calibratedRed: 0.13, green: 0.78, blue: 0.44, alpha: 1) : .white
    let fg: NSColor = active ? .white : NSColor(calibratedRed: 0.13, green: 0.66, blue: 0.38, alpha: 1)
    let img = NSImage(size: NSSize(width: px, height: px))
    img.lockFocus()
    bg.setFill()
    NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: px - 4, height: px - 4), xRadius: 10, yRadius: 10).fill()
    let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .bold).applying(NSImage.SymbolConfiguration(paletteColors: [fg]))
    if let sym = NSImage(systemSymbolName: "laptopcomputer.slash", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let s = sym.size
        sym.draw(in: NSRect(x: (px - s.width)/2, y: (px - s.height)/2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1)
    }
    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("wrote", path)
}
render(active: true, path: "status_active.png")
render(active: false, path: "status_inactive.png")
