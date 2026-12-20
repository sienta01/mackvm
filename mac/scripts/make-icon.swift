// Draws the MacKVM logo (the design in client/icon.svg) as a macOS app icon and writes
// mac/Resources/AppIcon.icns. Run again after changing the logo:
//
//   swift mac/scripts/make-icon.swift
//
// The logo's 64-unit square is placed on Apple's icon grid: an 824-pixel rounded square
// centred on a 1024-pixel canvas, with the standard soft shadow below it.
import AppKit

let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let resources = scriptDir.appendingPathComponent("../Resources").standardizedFileURL

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func render(pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let px = CGFloat(pixels) / 1024
    // Work in 1024-canvas units with y pointing down, like the SVG.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: px, y: -px)

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Shadow (y is flipped, so a positive offset in device space points down).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * px), blur: 28 * px, color: color(0x000000, 0.45))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x1b2230))
    ctx.fillPath()
    ctx.restoreGState()

    // Background: the logo's #1b2230 with a gentle top-to-bottom gradient.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(0x263044), color(0x151b26)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    ctx.restoreGState()

    // The logo, in its own 64-unit coordinates.
    ctx.translateBy(x: body.minX, y: body.minY)
    ctx.scaleBy(x: body.width / 64, y: body.height / 64)
    // Small icons get slightly heavier lines so the drawing survives at 16 and 32 pixels.
    let weight: CGFloat = pixels <= 32 ? 1.25 : 1

    let blue = color(0x4c8dff)
    ctx.setStrokeColor(blue)
    ctx.setLineWidth(3.5 * weight)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 12, y: 15, width: 40, height: 26), cornerWidth: 3, cornerHeight: 3, transform: nil))
    ctx.strokePath()

    ctx.setFillColor(blue)
    ctx.move(to: CGPoint(x: 7, y: 46))
    ctx.addLine(to: CGPoint(x: 57, y: 46))
    ctx.addLine(to: CGPoint(x: 54, y: 50))
    ctx.addLine(to: CGPoint(x: 10, y: 50))
    ctx.closePath()
    ctx.fillPath()

    ctx.setStrokeColor(color(0xe8eaed))
    ctx.setLineWidth(3 * weight)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 27, y: 28))
    ctx.addLine(to: CGPoint(x: 37, y: 28))
    ctx.move(to: CGPoint(x: 33, y: 24))
    ctx.addLine(to: CGPoint(x: 37, y: 28))
    ctx.addLine(to: CGPoint(x: 33, y: 32))
    ctx.strokePath()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("MacKVM-\(getpid()).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}

let output = resources.appendingPathComponent("AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["--convert", "icns", "--output", output.path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")
