import AppKit

// Ato's 200-point favicon geometry in a flipped coordinate system.
enum Aperture {
    static func draw(in rect: CGRect, color: NSColor, degrees: CGFloat = 0) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        color.setFill()
        path(in: rect, degrees: degrees).fill()
    }

    static func path(in rect: CGRect, degrees: CGFloat = 0) -> NSBezierPath {
        var transform = AffineTransform()
        transform.translate(x: rect.midX, y: rect.midY)
        transform.scale(rect.width / 200)
        transform.rotate(byDegrees: 15 + degrees)
        let shape = NSBezierPath()
        let blade = NSBezierPath()
        blade.move(to: NSPoint(x: 0, y: -36))
        blade.line(to: NSPoint(x: 52, y: -68))
        blade.curve(to: NSPoint(x: 84, y: -20),
                    controlPoint1: NSPoint(x: 68, y: -56),
                    controlPoint2: NSPoint(x: 79, y: -39))
        blade.close()
        let turn = AffineTransform(rotationByDegrees: 60)
        for _ in 0..<6 {
            shape.append(blade)
            blade.transform(using: turn)
        }
        shape.appendOval(in: NSRect(x: -22, y: -22, width: 44, height: 44))
        shape.transform(using: transform)
        return shape
    }
}
