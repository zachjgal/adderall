// Regenerates AppIcon.icns (committed; build.sh only copies it). Run by hand:
//   swiftc make-icon.swift -o build/make-icon && build/make-icon build/AppIcon.iconset \
//     && iconutil -c icns build/AppIcon.iconset -o AppIcon.icns
import AppKit

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = CGFloat(pixels)
    // macOS icon grid: the tile fills 824/1024 of the canvas, corner radius 185/1024.
    let tile = NSRect(x: size * 0.098, y: size * 0.098, width: size * 0.804, height: size * 0.804)
    let path = NSBezierPath(roundedRect: tile, xRadius: size * 0.18, yRadius: size * 0.18)
    NSGradient(starting: NSColor(red: 0.30, green: 0.62, blue: 1.0, alpha: 1),
               ending: NSColor(red: 0.04, green: 0.40, blue: 0.94, alpha: 1))!
        .draw(in: path, angle: -90)
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.40, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    let glyph = NSImage(systemSymbolName: "pill.fill", accessibilityDescription: nil)!
        .withSymbolConfiguration(config)!
    glyph.draw(in: NSRect(x: (size - glyph.size.width) / 2, y: (size - glyph.size.height) / 2,
                          width: glyph.size.width, height: glyph.size.height))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(pixels: points).write(to: dir.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(pixels: points * 2).write(to: dir.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
