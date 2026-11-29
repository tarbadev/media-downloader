// Renders the app icon into an .iconset folder: swift make-icon.swift <out.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)

    // macOS-style squircle with a warm gradient.
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.36, alpha: 1),
               ending: NSColor(calibratedRed: 0.85, green: 0.16, blue: 0.47, alpha: 1))!
        .draw(in: shape, angle: -90)

    // White symbol: music note with a download arrow.
    let config = NSImage.SymbolConfiguration(pointSize: s * 0.36, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let size = symbol.size
        symbol.draw(in: NSRect(x: (s - size.width) / 2 + s * 0.01, y: (s - size.height) / 2 + s * 0.05,
                               width: size.width, height: size.height))
    }
    let arrowConfig = NSImage.SymbolConfiguration(pointSize: s * 0.17, weight: .bold)
        .applying(.init(paletteColors: [NSColor(calibratedRed: 0.88, green: 0.2, blue: 0.45, alpha: 1), .white]))
    if let arrow = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(arrowConfig) {
        let size = arrow.size
        arrow.draw(in: NSRect(x: s * 0.62, y: s * 0.2, width: size.width, height: size.height))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: out.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: out.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
