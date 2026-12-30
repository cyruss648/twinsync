import Foundation
import AppKit

// Redraw the vector at each resolution, including the small toolbar sizes.
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let shared = URL(fileURLWithPath: CommandLine.arguments[2])
let folder = output.appendingPathComponent("TwinSync.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)

func color(_ value: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: alpha)
}
func draw(_ size: Int, toolbar: Bool = false) throws -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setAllowsAntialiasing(true)
    let scale = CGFloat(size) / (toolbar ? 838 : 1024)
    c.scaleBy(x: scale, y: scale)
    if toolbar { c.translateBy(x: -93, y: -93) }
    let background = CGPath(roundedRect: .init(x: 100, y: 100, width: 824, height: 824),
                                cornerWidth: 194, cornerHeight: 194, transform: nil)
    c.saveGState()
    c.setShadow(offset: .init(width: 0, height: -14 * scale), blur: 22 * scale, color: color(0x172467, 0.27))
    c.addPath(background); c.setFillColor(color(0x454BD4)); c.fillPath()
    c.restoreGState()
    c.addPath(background); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space,
                                   colors: [color(0x827DFC), color(0x555AE6), color(0x3436A8)] as CFArray,
                                   locations: [0, 0.46, 1])!,
                         start: .init(x: 242, y: 986), end: .init(x: 716, y: 80), options: [.drawsAfterEndLocation])
    c.addPath(background); c.setLineWidth(8); c.setStrokeColor(color(0xFFFFFF, 0.24)); c.strokePath()
    func ribbon(back: Bool) {
        c.saveGState()
        if back {
            c.translateBy(x: 1024, y: 1024)
            c.rotate(by: .pi)
        }
        let p = CGMutablePath()
        p.move(to: .init(x: 244, y: 264))
        p.addQuadCurve(to: .init(x: 277, y: 248), control: .init(x: 244, y: 231))
        p.addLine(to: .init(x: 389, y: 320))
        p.addLine(to: .init(x: 501, y: 248))
        p.addQuadCurve(to: .init(x: 535, y: 264), control: .init(x: 535, y: 231))
        p.addLine(to: .init(x: 535, y: 619))
        p.addQuadCurve(to: .init(x: 463, y: 691), control: .init(x: 535, y: 691))
        p.addLine(to: .init(x: 316, y: 691))
        p.addQuadCurve(to: .init(x: 244, y: 619), control: .init(x: 244, y: 691))
        p.closeSubpath()
        c.saveGState()
        c.setShadow(offset: .init(width: 2 * scale, height: -14 * scale), blur: 30 * scale, color: color(0x161662, 0.35))
        c.addPath(p); c.setFillColor(color(0xF9FBFF)); c.fillPath()
        c.restoreGState()
        c.addPath(p); c.clip()
        let colors = back ? [color(0x44DDCA), color(0xB1FFF1)] : [color(0xFFFFFF), color(0xD9E4FF)]
        c.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1])!,
                             start: .init(x: 283, y: 690), end: .init(x: 535, y: 250), options: [.drawsAfterEndLocation])
        c.restoreGState()
    }
    ribbon(back: true); ribbon(back: false)
    func arrow(x: CGFloat, y: CGFloat, reverse: Bool) {
        c.saveGState()
        c.translateBy(x: x, y: y)
        if reverse { c.rotate(by: .pi) }
        c.setLineCap(.round); c.setLineJoin(.round)
        c.setLineWidth(37)
        c.setStrokeColor(color(reverse ? 0x155D76 : 0x5156D9))
        c.move(to: .init(x: -66, y: 0)); c.addLine(to: .init(x: 62, y: 0))
        c.move(to: .init(x: 10, y: 55)); c.addLine(to: .init(x: 65, y: 0)); c.addLine(to: .init(x: 10, y: -55))
        c.strokePath(); c.restoreGState()
    }
    arrow(x: 390, y: 494, reverse: false); arrow(x: 658, y: 530, reverse: true)
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    for multiple in 1...2 {
        let suffix = multiple == 1 ? "" : "@2x"
        try draw(size * multiple).write(to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
for size in [16, 32, 48, 128] {
    try draw(size, toolbar: true).write(to: shared.appendingPathComponent("icon\(size).png"))
}
