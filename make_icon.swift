// Five memory columns form an M. Keep the silhouette intact at menu-bar scale.
import AppKit

func rr(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> NSBezierPath {
  NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
}
func render(_ px: Int, to path: String, _ draw: () -> Void) {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  draw()
  NSGraphicsContext.current = nil
  try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
render(1024, to: CommandLine.arguments[1]) {
  let body = rr(100, 100, 824, 824, 186)
  NSGraphicsContext.saveGraphicsState()
  let shadow = NSShadow()
  shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
  shadow.shadowBlurRadius = 25
  shadow.shadowOffset = NSSize(width: 0, height: -12)
  shadow.set()
  NSColor.black.setFill()
  body.fill()
  NSGraphicsContext.restoreGraphicsState()
  func rgb(_ r: Double, _ g: Double, _ b: Double) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
  }
  NSGradient(starting: rgb(0.035, 0.047, 0.075), ending: rgb(0.135, 0.16, 0.21))!.draw(
    in: body, angle: 90)
  let rim = rr(102, 102, 820, 820, 184)
  rim.lineWidth = 4
  NSColor.white.withAlphaComponent(0.16).setStroke()
  rim.stroke()
  let heights: [Double] = [480, 366, 252, 366, 480]
  let blue = NSGradient(colors: [rgb(0.08, 0.32, 0.99), rgb(0.19, 0.67, 1), rgb(0.64, 0.94, 1)])!
  for (i, h) in heights.enumerated() {
    let x = Double(226 + i * 119)
    let mask = NSBezierPath()
    mask.append(rr(x, 402, 96, h - 130, 19))
    mask.append(rr(x, 396, 96, 36, 0))
    for row in 0..<6 {
      for col in 0..<4 {
        let rank = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5][(row % 4) * 4 + col]
        if rank < 3 + row * 3 {
          mask.append(rr(x + Double(col * 24), Double(252 + row * 24), 24, 24, 2))
        }
      }
    }
    NSGraphicsContext.saveGraphicsState()
    mask.addClip()
    blue.draw(from: NSPoint(x: 0, y: 252), to: NSPoint(x: 0, y: 752), options: [])
    NSGraphicsContext.restoreGraphicsState()
  }
}
render(36, to: CommandLine.arguments[2]) {
  NSColor.black.setFill()
  for (i, h) in [25, 19, 13, 19, 25].enumerated() {
    rr(Double(3 + i * 6), 5, 4, Double(h), 1.5).fill()
  }
}
