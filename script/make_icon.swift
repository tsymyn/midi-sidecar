import AppKit

let size = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
func color(_ rgb: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}
let tile = NSBezierPath(roundedRect: CGRect(x: 76, y: 76, width: 872, height: 872), xRadius: 190, yRadius: 190)
NSGradient(starting: color(0x202432), ending: color(0x070706))!.draw(in: tile, angle: -90)
color(0x34394B).setStroke()
tile.lineWidth = 6
tile.stroke()
let palette: [UInt32] = [0x60E691, 0xFFAA52, 0xC080FF, 0x63CEF5]
let rows: [CGFloat] = [715, 580, 445, 310]
let cables = [(0, 1), (1, 3), (2, 0), (2, 2), (3, 1)]
NSBezierPath.defaultLineCapStyle = .round
for (a, b) in cables {
    let curve = NSBezierPath()
    curve.move(to: CGPoint(x: 306, y: rows[a]))
    curve.curve(to: CGPoint(x: 718, y: rows[b]), controlPoint1: CGPoint(x: 490, y: rows[a]),
                controlPoint2: CGPoint(x: 534, y: rows[b]))
    color(0x101018).setStroke()
    curve.lineWidth = 23
    curve.stroke()
    color(palette[a]).withAlphaComponent(0.84).setStroke()
    curve.lineWidth = 11
    curve.stroke()
}
for (index, y) in rows.enumerated() {
    color(palette[index]).setFill()
    NSBezierPath(ovalIn: CGRect(x: 252, y: y - 34, width: 68, height: 68)).fill()
    color(palette[[2, 0, 3, 1][index]]).setFill()
    NSBezierPath(roundedRect: CGRect(x: 704, y: y - 34, width: 68, height: 68), xRadius: 13, yRadius: 13).fill()
}
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
