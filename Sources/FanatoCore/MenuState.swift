import Foundation

public struct MenuState {
    public private(set) var enabled = false

    public struct Request: Equatable, Sendable {
        private let id = UUID()
        let sensor: Sensor
    }
    public private(set) var pending: Request?
    private var decisionSensor: Sensor?
    public func baseline(for sensor: Sensor) -> Double? {
        sensor == decisionSensor ? decision?.baseline : nil
    }
    public private(set) var decision: Decision?

    public init() {}

    public static func preferences(_ data: Data?) -> Settings {
        // Only saved preferences may omit fullSpeed. XPC always requires it.
        struct Saved: Decodable {
            let sensor: Sensor
            let target: Double
            let fullSpeed: Double?
        }
        if let data, let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            let settings = Settings(sensor: saved.sensor, target: saved.target, fullSpeed: saved.fullSpeed)
            if settings.isValid { return settings }
        }
        return Settings(sensor: .cpu, target: 70)
    }

    public static func blocker(_ sample: Snapshot?, hot: Bool) -> String? {
        guard let sample else { return "Sensor readings unavailable." }
        guard !sample.fans.isEmpty else { return "No fans detected on this Mac." }
        for sensor in Sensor.allCases where !sample.hasValidReadings(for: sensor) {
            return "\(sensor.rawValue.uppercased()) readings unavailable. Cooling needs both sensors."
        }
        return hot ? "Thermal pressure is high. Let your Mac cool down." : nil
    }

    public mutating func start() {
        enabled = true
    }

    public mutating func beginUpdate(for sensor: Sensor) -> Request? {
        guard enabled, pending == nil else { return nil }
        pending = Request(sensor: sensor)
        return pending
    }

    public mutating func complete(_ token: Request, decision: Decision) {
        guard token == pending else { return }
        pending = nil
        decisionSensor = token.sensor
        self.decision = decision
    }

    public mutating func stop() {
        enabled = false
        pending = nil
        decisionSensor = nil
        decision = nil
    }
}
