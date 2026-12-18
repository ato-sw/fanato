// swiftc -parse-as-library Sources/Fanato/Aperture.swift Artwork/Generate.swift -o /tmp/fanato-icon && /tmp/fanato-icon
import AppKit

@main enum Generate {
    @MainActor static func main() throws {
        func chunk(_ name: String, _ payload: Data) -> Data {
            var size = UInt32(payload.count + 8).bigEndian
            return Data(name.utf8) + Data(bytes: &size, count: 4) + payload
        }
        var icons = Data()
        var names = ["icp4","ic11","icp5","ic12","ic07","ic13","ic08","ic14","ic09","ic10"]
        for size in [16,32,128,256,512] {
            for scale in 1...2 {
                let n = size * scale
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                let image = NSImage(size: NSSize(width: n, height: n), flipped: true) { _ in
                    let transform = NSAffineTransform()
                    transform.scale(by: CGFloat(n) / 1024)
                    transform.concat()
                    let base = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 187, yRadius: 187)
                    NSGraphicsContext.saveGraphicsState()
                    let shadow = NSShadow()
                    shadow.shadowColor = .black.withAlphaComponent(0.26)
                    shadow.shadowBlurRadius = CGFloat(n) * 0.022
                    shadow.shadowOffset = NSSize(width: 0, height: -CGFloat(n) * 0.014)
                    shadow.set()
                    NSColor.white.setFill()
                    base.fill()
                    NSGraphicsContext.restoreGraphicsState()
                    NSGradient(starting: .white, ending: NSColor(srgbRed: 1, green: 0.92, blue: 0.86, alpha: 1))!.draw(in: base, angle: 75)
                    Aperture.draw(in: CGRect(x: 135, y: 135, width: 754, height: 754),
                                  color: NSColor(srgbRed: 242/255, green: 107/255, blue: 79/255, alpha: 1))
                    return true
                }
                image.draw(at: .zero, from: .zero, operation: .copy, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                let png = bitmap.representation(using: .png, properties: [:])!
                icons += chunk(names.removeFirst(), png)
            }
        }
        try chunk("icns", icons).write(to: URL(fileURLWithPath: "Artwork/Fanato.icns"))
    }
}
