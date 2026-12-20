import AppKit

/// The menu bar icon: the MacKVM logo (client/icon.svg) without its background, as a
/// template image so macOS tints it for light and dark menu bars. While the laptop is
/// connected the screen is filled in, with the arrow cut out of it.
enum StatusIcon {
    /// The logo's laptop spans x 7...57 and y 15...50 of its 64-unit square.
    private static let logoBounds = CGRect(x: 7, y: 13.25, width: 50, height: 38.5)
    private static let pointsPerUnit: CGFloat = 0.42

    static func image(active: Bool) -> NSImage {
        let size = NSSize(width: (logoBounds.width * pointsPerUnit).rounded(), height: (logoBounds.height * pointsPerUnit).rounded())
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: size.width / logoBounds.width, y: size.height / logoBounds.height)
            ctx.translateBy(x: -logoBounds.minX, y: -logoBounds.minY)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setStrokeColor(NSColor.black.cgColor)

            let screen = CGPath(roundedRect: CGRect(x: 12, y: 15, width: 40, height: 26), cornerWidth: 3, cornerHeight: 3, transform: nil)
            if active {
                // Fill to the outer edge of the outline the idle icon draws.
                ctx.addPath(CGPath(roundedRect: CGRect(x: 10.25, y: 13.25, width: 43.5, height: 29.5), cornerWidth: 4.5, cornerHeight: 4.5, transform: nil))
                ctx.fillPath()
            } else {
                ctx.setLineWidth(3.5)
                ctx.addPath(screen)
                ctx.strokePath()
            }

            ctx.move(to: CGPoint(x: 7, y: 46))
            ctx.addLine(to: CGPoint(x: 57, y: 46))
            ctx.addLine(to: CGPoint(x: 54, y: 50))
            ctx.addLine(to: CGPoint(x: 10, y: 50))
            ctx.closePath()
            ctx.fillPath()

            if active { ctx.setBlendMode(.clear) }
            ctx.setLineWidth(3.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: 26, y: 28))
            ctx.addLine(to: CGPoint(x: 37.5, y: 28))
            ctx.move(to: CGPoint(x: 33, y: 23.5))
            ctx.addLine(to: CGPoint(x: 37.5, y: 28))
            ctx.addLine(to: CGPoint(x: 33, y: 32.5))
            ctx.strokePath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = active ? "MacKVM, laptop connected" : "MacKVM"
        return image
    }
}
