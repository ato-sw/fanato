import Foundation

public enum Sensor: String, CaseIterable, Codable, Sendable, Equatable {
    case cpu, gpu
}

public struct Fan: Codable, Sendable, Equatable {
    public let id: Int
    public let rpm: Double
    public let minimum: Double
    public let maximum: Double

    public init(id: Int, rpm: Double, minimum: Double, maximum: Double) {
        self.id = id
        self.rpm = rpm
        self.minimum = minimum
        self.maximum = maximum
    }
}

public struct Snapshot: Codable, Sendable, Equatable {
    /// Per-poll group averages. The M2 Max CPU profile weights active banks equally.
    public let temperatures: [Sensor: Double]
    /// Individual maxima from the same poll for safety decisions.
    public let peaks: [Sensor: Double]
    public let fans: [Fan]
    public let hottestKeys: [Sensor: String]
    // Count the probes used for the final mean, retaining
    // the hottest primary observation across retries just like the peak.
    struct PrimaryReadings: Codable, Sendable, Equatable {
        let count: Int
        let peak: Double
        let hottestKey: String
    }
    var primaryReadings: [Sensor: PrimaryReadings]?

    public init(temperatures: [Sensor: Double], fans: [Fan], hottestKeys: [Sensor: String] = [:],
                peaks: [Sensor: Double]? = nil) {
        self.hottestKeys = hottestKeys
        self.temperatures = temperatures
        self.peaks = peaks ?? temperatures
        self.fans = fans
    }

    func hasValidReadings(for sensor: Sensor) -> Bool {
        guard let mean = temperatures[sensor], let peak = peaks[sensor] else { return false }
        return mean.isFinite && mean > 0 && peak.isFinite && peak >= mean
    }
}

public struct Settings: Codable, Sendable, Equatable {
    public static let targetRange = 45.0...85.0
    public static let fullSpeedRange = 50.0...100.0
    public static let minimumGap = 5.0

    public var sensor: Sensor
    public private(set) var target: Double
    /// Either group's raw average triggers full cooling at this temperature.
    public private(set) var fullSpeed: Double

    public init(sensor: Sensor, target: Double, fullSpeed: Double? = nil) {
        self.sensor = sensor
        self.target = target
        self.fullSpeed = fullSpeed ?? max(target + Self.minimumGap, min(90, target + 20))
    }

    public var isValid: Bool {
        Self.targetRange.contains(target) && Self.fullSpeedRange.contains(fullSpeed)
            && fullSpeed >= target + Self.minimumGap
    }

    public mutating func setTarget(_ value: Double) {
        guard value.isFinite else { return }
        target = min(Self.targetRange.upperBound, max(Self.targetRange.lowerBound, value.rounded()))
        setFullSpeed(fullSpeed)
    }

    public mutating func setFullSpeed(_ value: Double) {
        guard value.isFinite else { return }
        fullSpeed = min(Self.fullSpeedRange.upperBound, max(target + Self.minimumGap, value.rounded()))
    }
}

/// Nested settings ensure older helpers reject this request before taking control.
public struct CoolingRequest: Codable, Sendable, Equatable {
    // Version 6 helpers apply fullSpeed to individual peaks. Require both
    // sides to agree on the average threshold before taking control.
    public static let currentVersion = 7
    public let version: Int
    public let settings: Settings

    public init(version: Int = Self.currentVersion, settings: Settings) {
        self.version = version
        self.settings = settings
    }
}

/// One helper poll. Temperatures and trend lead are in °C. Demand, correction
/// and cooling floors are fractions of each fan's usable speed range.
public struct CoolingTrace: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case fullAverage, fullPeak, averageRamp, peakRamp, takeoverHold
        case secondaryPeak // Legacy traces from the version 6 helper.
        case minimum, nearTarget, aboveTarget, rising, sustained, riseLimited, fallLimited
        case unknown

        public init(from decoder: Decoder) throws {
            let code = try decoder.singleValueContainer().decode(String.self)
            self = Reason(rawValue: code) ?? .unknown
        }
    }

    public struct FanTrace: Codable, Sendable, Equatable {
        public let id: Int
        public let minimumRPM: Double
        public let maximumRPM: Double
        public let measuredRPM: Double
        public let previousRPM: Int?
        public let requestedRPM: Int
        public let reasons: [Reason]
    }

    public let settings: Settings
    public let cpuMean: Double
    public let cpuPeak: Double
    public let cpuHottestKey: String?
    public let cpuPrimaryPeak: Double?
    public let cpuPrimaryHottestKey: String?
    public let cpuPrimaryCount: Int?
    public let gpuMean: Double
    public let gpuPeak: Double
    public let gpuHottestKey: String?
    public let gpuPrimaryPeak: Double?
    public let gpuPrimaryHottestKey: String?
    public let gpuPrimaryCount: Int?
    public let intervalSeconds: TimeInterval
    public let filteredMean: Double
    public let trendLead: Double
    public let baseDemand: Double
    public let storedCorrection: Double
    public let appliedCorrection: Double
    public let regularDemand: Double
    public let sustainedPeak: Double
    public let peakFloor: Double
    public let fans: [FanTrace]
    /// Other group's average demand. Absent in older traces.
    public var averageFloor: Double? = nil
}

public struct Decision: Codable, Sendable, Equatable {
    public let baseline: Double
    public let rpms: [Double]
    public let trace: CoolingTrace?

    public init(baseline: Double, rpms: [Double], trace: CoolingTrace? = nil) {
        self.baseline = baseline
        self.rpms = rpms
        self.trace = trace
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        baseline = try fields.decode(Double.self, forKey: .baseline)
        rpms = try fields.decode([Double].self, forKey: .rpms)
        // Optional telemetry may evolve independently of the control reply.
        trace = try? fields.decode(CoolingTrace.self, forKey: .trace)
    }
}

public struct ControlReply: Codable, Sendable, Equatable {
    public let decision: Decision?
    public let error: String?
    public let conflictingFan: Int?
    public let stopReason: String?

    public init(decision: Decision?, error: String?, conflictingFan: Int? = nil,
                stopReason: Session.StopReason? = nil) {
        self.conflictingFan = conflictingFan
        self.decision = decision
        self.error = error
        self.stopReason = stopReason?.rawValue
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let code = try fields.decodeIfPresent(String.self, forKey: .stopReason)
        self.init(decision: try fields.decodeIfPresent(Decision.self, forKey: .decision),
                  error: try fields.decodeIfPresent(String.self, forKey: .error),
                  conflictingFan: try fields.decodeIfPresent(Int.self, forKey: .conflictingFan),
                  stopReason: code.flatMap(Session.StopReason.init(rawValue:)))
    }
}

public enum FanatoID {
    public static let app = "software.ato.Fanato"
    public static let helper = "software.ato.Fanato.Helper"
    public static let team = "99PB6Z8PHR"
}

@objc public protocol FanatoXPC: NSObjectProtocol {
    func update(_ request: Data, withReply reply: @escaping (Data) -> Void)
    func stop(withReply reply: @escaping (String?) -> Void)
}
