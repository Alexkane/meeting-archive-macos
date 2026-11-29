// Draws the app icon and writes an .iconset folder for iconutil.
//
//   swift scripts/make-icon.swift build/AppIcon.iconset
//
// Drawn in code rather than kept as PNGs, in the app's own paper, ink and red
// (Brand in Support.swift), so the icon and the app can't drift apart.

import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func icon(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(pixels)
    // Apple's icon grid: the shape fills 824 of 1024 points, with room for its shadow.
    let tile = NSRect(x: s * 0.098, y: s * 0.098, width: s * 0.804, height: s * 0.804)
    let shape = NSBezierPath(roundedRect: tile, xRadius: s * 0.181, yRadius: s * 0.181)

    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = s * 0.022
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Paper, as in the app (Brand.paper), with the faintest shading so the
    // tile has an edge on a white Finder window.
    NSGradient(colors: [NSColor(srgbRed: 1.0, green: 1.0, blue: 0.973, alpha: 1),
                        NSColor(srgbRed: 0.955, green: 0.95, blue: 0.915, alpha: 1)])!.draw(in: shape, angle: 270)

    // A page of transcript: each line a short dark stroke (who spoke) and a
    // longer grey one (what they said), beside a red margin rule. It says
    // "words on paper, kept", which is the product; the earlier sparkline
    // version read as a stock chart.
    let ink = NSColor(srgbRed: 0.067, green: 0.067, blue: 0.067, alpha: 1)
    let red = NSColor(srgbRed: 0.63, green: 0.07, blue: 0.07, alpha: 1)
    func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ color: NSColor, thickness: CGFloat = 0.062) {
        let height = tile.height * thickness
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: tile.minX + tile.width * x, y: tile.minY + tile.height * y - height / 2,
                                         width: tile.width * width, height: height),
                     xRadius: height / 2, yRadius: height / 2).fill()
    }
    // Speech lengths chosen to be visibly unequal, like real turns.
    let turns: [(speaker: CGFloat, speech: CGFloat)] = [(0.13, 0.36), (0.09, 0.26), (0.13, 0.40), (0.09, 0.18)]
    for (index, turn) in turns.enumerated() {
        let y = 0.70 - CGFloat(index) * 0.135
        bar(0.31, y, turn.speaker, ink)
        bar(0.31 + turn.speaker + 0.035, y, turn.speech, ink.withAlphaComponent(0.30))
    }
    // The margin rule, the full height of the text.
    red.setFill()
    let rule = max(1, tile.width * 0.022)
    NSBezierPath(rect: NSRect(x: tile.minX + tile.width * 0.215, y: tile.minY + tile.height * 0.235,
                              width: rule, height: tile.height * 0.53)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for points in [16, 32, 128, 256, 512] {
    try icon(points).write(to: out.appendingPathComponent("icon_\(points)x\(points).png"))
    try icon(points * 2).write(to: out.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
