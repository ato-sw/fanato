import AppKit
import FanatoCore

struct StatusTemperature: Equatable {
    let text: String
    let accessibilityLabel: String

    init(sensor: Sensor, average: Double?) {
        let label = "Fanato, \(sensor.rawValue.uppercased()) average"
        guard let average, average.isFinite, average > 0 else {
            text = "—"
            accessibilityLabel = label + " unavailable"
            return
        }
        let degrees = String(format: "%.0f", average)
        text = degrees + "°"
        accessibilityLabel = label + ", \(degrees) degrees Celsius"
    }
}

// Give AppKit one template for the whole button. It applies the appropriate
// tint, selection and inactive-menu-bar appearance independently per display.
@MainActor final class StatusMark: NSObject {
    private static let diameter: CGFloat = 19
    private static let gap: CGFloat = 3
    // Six identical blades. Only cache one sixth of a turn for the current label.
    private static let frameCount = 20
    private weak var button: NSStatusBarButton?
    private var reading: StatusTemperature?
    private var label: NSAttributedString?
    private var frames: [Int: NSImage] = [:]
    private var phase = 0
    private var animation: Task<Void, Never>?
    private var requestedInterval: Duration?
    private var screensAsleep = false
    private(set) var frameInterval: Duration?

    func install(on button: NSStatusBarButton) {
        self.button = button
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.image = frame()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(screenPowerChanged(_:)), name: name, object: nil)
        }
    }

    func display(_ reading: StatusTemperature?, in item: NSStatusItem) {
        guard let button, reading != self.reading else { return }
        self.reading = reading
        button.setAccessibilityLabel(reading?.accessibilityLabel ?? "Fanato")
        guard label?.string != reading?.text else { return }
        label = reading.map {
            NSAttributedString(string: $0.text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.black
            ])
        }
        frames.removeAll(keepingCapacity: true)
        let image = frame()
        let length = reading == nil ? NSStatusItem.squareLength : image.size.width + 3
        if item.length != length { item.length = length }
        button.image = image
    }

    private func frame() -> NSImage {
        if let image = frames[phase] { return image }
        let degrees = CGFloat(phase) * 60 / CGFloat(Self.frameCount)
        let diameter = Self.diameter
        let textSize = label?.size() ?? .zero
        let width = diameter + (label == nil ? 0 : Self.gap + ceil(textSize.width))
        let image = NSImage(size: NSSize(width: width, height: diameter), flipped: true) { [label] rect in
            let icon = NSRect(x: rect.minX, y: rect.minY, width: diameter, height: diameter)
            Aperture.draw(in: icon, color: .black, degrees: degrees)
            label?.draw(at: NSPoint(x: rect.maxX - ceil(textSize.width), y: rect.midY - textSize.height / 2))
            return true
        }
        image.isTemplate = true
        frames[phase] = image
        return image
    }

    nonisolated static func period(rpm: Double, reduceMotion: Bool) -> TimeInterval? {
        guard !reduceMotion, rpm.isFinite, rpm > 0 else { return nil }
        // Deliberately slowed to keep each blade legible at a glance.
        return min(60, max(6, 36_000 / rpm))
    }

    func rotate(rpm: Double, reduceMotion: Bool) {
        requestedInterval = Self.period(rpm: rpm, reduceMotion: reduceMotion).map {
            Duration.seconds($0 / Double(6 * Self.frameCount))
        }
        refreshAnimation()
    }

    @objc func screenPowerChanged(_ notification: Notification) {
        screensAsleep = notification.name == NSWorkspace.screensDidSleepNotification
        refreshAnimation()
    }

    private func refreshAnimation() {
        let interval = screensAsleep ? nil : requestedInterval
        guard interval != frameInterval else { return }
        frameInterval = interval
        animation?.cancel()
        animation = nil
        guard let interval else { return }
        // At most 20 updates/s, typically 5–10. No timer for a stopped fan
        // or Reduce Motion. Changing speed preserves the current blade angle.
        animation = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval, tolerance: interval / 10) }
                catch { return }
                guard !Task.isCancelled, let self, self.button != nil else { return }
                self.advance()
            }
        }
    }

    func advance() {
        guard let button, frameInterval != nil else { return }
        phase = (phase + 1) % Self.frameCount
        button.image = frame()
    }

    func audit(in button: NSStatusBarButton) -> [String: Any] {
        let frame = button.cell?.imageRect(forBounds: button.bounds) ?? .zero
        let icon = NSRect(x: frame.minX, y: frame.minY, width: Self.diameter, height: Self.diameter)
        return [
            "icon": NSStringFromRect(icon),
            "inside": !frame.isEmpty && button.bounds.contains(frame),
            "centered": abs(frame.midX - button.bounds.midX) <= 1 && abs(frame.midY - button.bounds.midY) <= 1,
            "spinning": frameInterval != nil,
            "phase": phase,
            "template": button.image?.isTemplate == true
        ]
    }
}
