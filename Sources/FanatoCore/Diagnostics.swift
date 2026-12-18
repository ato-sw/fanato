/// Best-effort telemetry. Never used to choose a fan speed.
public struct Diagnostics: Sendable, Equatable {
    public let temperatures: [TemperatureReading]
    public let fans: [FanReading]
    public let ftst: Int?
    public let enumeratedKeyCount: Int
    public let partialScan: Bool
    public let profile: SensorProfile
    public var profileName: String { profile.name }

    public init(temperatures: [TemperatureReading], fans: [FanReading], ftst: Int? = nil,
                enumeratedKeyCount: Int = 0, partialScan: Bool = false, profile: SensorProfile = .generic) {
        var readings: [String: Double] = [:]
        for row in temperatures where row.group != nil && row.type == "flt " {
            readings[row.key] = row.celsius
        }
        let inactive = partialScan ? [] : profile.inactiveCPUKeys(readings)
        let confirmed = profile.confirmedForties(readings)
        self.profile = profile
        self.temperatures = temperatures.map { row in
            var tagged = row
            tagged.profile = profile
            tagged.confirmedForty = confirmed.contains(row.key)
            tagged.inactiveBank = row.group == .cpu && row.type == "flt " && inactive.contains(row.key)
            return tagged
        }
        self.fans = fans
        self.ftst = ftst
        self.enumeratedKeyCount = enumeratedKeyCount
        self.partialScan = partialScan
    }

    public func average(_ group: Sensor) -> Double? {
        var eligible: [String: Double] = [:]
        for row in temperatures where row.group == group && row.included {
            eligible[row.key] = row.celsius
        }
        return profile.average(group, readings: eligible)
    }

    public func peak(_ group: Sensor) -> TemperatureReading? {
        temperatures.filter { $0.group == group && $0.protective }.max { ($0.celsius ?? 0) < ($1.celsius ?? 0) }
    }
}

public struct FanReading: Sendable, Equatable {
    public let id: Int
    public let modeKey: String?
    public let mode: Int?
    public let rpm: Double?
    public let target: Double?
    public let minimum: Double?
    public let maximum: Double?

    var hasIdleMode: Bool {
        (0...1).contains(id) && modeKey == "F\(id)Md" && mode == 3
    }

    /// The stopped state observed on M1 Max and M2 Max. This does not
    /// establish that a fan has returned to automatic control.
    public var isIdle: Bool { hasIdleMode && rpm == 0 && target == 0 }

    public init(id: Int, modeKey: String?, mode: Int?, rpm: Double?, target: Double?,
                minimum: Double?, maximum: Double?) {
        self.id = id
        self.modeKey = modeKey
        self.mode = mode
        self.rpm = rpm
        self.target = target
        self.minimum = minimum
        self.maximum = maximum
    }
}

public struct TemperatureReading: Sendable, Equatable {
    public let key: String
    public let group: Sensor?
    public let celsius: Double?
    public let type: String
    fileprivate var inactiveBank = false
    fileprivate var confirmedForty = false
    fileprivate var profile: SensorProfile = .generic
    private var probe: SensorProfile.Probe { profile.probe(key, group: group) }
    public var category: String { probe.category }
    public var name: String? { probe.name }

    public init(key: String, group: Sensor?, celsius: Double?, type: String = "flt ") {
        self.key = key
        self.group = group
        self.celsius = celsius
        self.type = type
    }

    /// Eligibility for this sample alone. The controller also checks sensor history.
    public var included: Bool { protective && probe.averaged }

    public var protective: Bool {
        guard let celsius else { return false }
        return group != nil && type == "flt " && (15...125).contains(celsius) && (celsius != 40 || confirmedForty)
    }

    public var status: String {
        if inactiveBank { return "Inactive bank" }
        guard type == "flt " || type == "sp78" else { return type.isEmpty ? "Unavailable" : "Unsupported" }
        guard let celsius else { return "Invalid" }
        if celsius == 40 && !confirmedForty || celsius == 0 { return "Possible sentinel" }
        if !(15...125).contains(celsius) { return "Out of range" }
        if group == nil && name == nil { return "Unclassified" }
        if included { return "Average" }
        return protective ? "Peak only" : "Display only"
    }
}

/// Cache names only, on the same serial queue as the transport.
final class KeyCatalogue {
    struct Scan {
        var temperatures: Set<String> = []
        var count = 0
        var partial = true
    }

    private var cached: Scan?
    private var progress: (total: UInt32, scan: Scan)?


    func scan(_ transport: DiagnosticTransport, deadline: ContinuousClock.Instant,
              now: () -> ContinuousClock.Instant = { .now }) -> Scan {
        if let cached { return cached }
        guard !Task.isCancelled, now() < deadline,
              let value = try? transport.diagnosticRead("#KEY"), value.type == "ui32",
              value.bytes.count == 4 else { return Scan() }
        let count = value.bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        var scan = progress?.total == count ? progress?.scan ?? Scan() : Scan()
        progress = nil
        var misses = 0
        for index in UInt32(scan.count)..<min(count, 8192) {
            guard !Task.isCancelled, now() < deadline else {
                // Resume only a contiguous prefix. Retry lost indices on the next scan.
                if scan.count == index { progress = (count, scan) }
                break
            }
            guard let key = try? transport.key(at: index) else {
                misses += 1
                if misses >= 16 { break }
                continue
            }
            misses = 0
            scan.count += 1
            if key.hasPrefix("T") { scan.temperatures.insert(key) }
        }
        scan.partial = count == 0 || scan.count != count
        if !scan.partial { cached = scan }
        return scan
    }
}

extension SMCHardware {
    public func diagnostics() throws -> Diagnostics {
        guard let source = transport as? DiagnosticTransport else { throw SMCError.unavailable }
        return try source.collectDiagnostics(profile: profile, deadline: .now + .seconds(1))
    }
}

private extension DiagnosticTransport {
    // The budget limits new requests. A synchronous IOKit call cannot be interrupted.
    func collectDiagnostics(profile: SensorProfile, deadline: ContinuousClock.Instant) throws -> Diagnostics {
        var partial = false
        func readFanKey(_ key: String) throws -> SMCValue? {
            try Task.checkCancellation()
            guard .now < deadline else { throw SMCError.unavailable }
            return try read(key)
        }

        let count = try? readFanKey("FNum")?.byte("FNum")
        if (count ?? 11) > 10 { partial = true }
        var fans: [FanReading] = []
        for id in 0..<min(count ?? 0, 10) {
            try Task.checkCancellation()
            guard .now < deadline else { partial = true; break }
            func speed(_ suffix: String) -> Double? {
                let key = "F\(id)\(suffix)"
                guard let speed = try? readFanKey(key)?.float(key) else {
                    partial = true
                    return nil
                }
                return speed
            }
            let upper = "F\(id)Md", lower = "F\(id)md"
            var modeKey: String?
            var mode: Int?
            do {
                let a = try readFanKey(upper), b = try readFanKey(lower)
                if (a == nil) != (b == nil) {
                    let key = a == nil ? lower : upper
                    modeKey = key
                    mode = try (a ?? b)?.byte(key)
                }
            } catch { partial = true }
            let fan = FanReading(id: id, modeKey: modeKey, mode: mode, rpm: speed("Ac"),
                                 target: speed("Tg"), minimum: speed("Mn"), maximum: speed("Mx"))
            if mode != 0 && mode != 1 && !fan.isIdle { partial = true }
            fans.append(fan)
        }
        var testMode: Int?
        do {
            testMode = try readFanKey("Ftst")?.byte("Ftst")
        } catch { partial = true }

        // Reserve the second half of the budget for values, prioritizing known keys.
        let scan = catalogue.scan(self, deadline: deadline - .milliseconds(500))
        let groups = Dictionary(uniqueKeysWithValues: profile.keys.flatMap { group, keys in
            keys.map { ($0, group) }
        })
        // Probe known keys even when the firmware omits them from enumeration.
        var temperatures: [TemperatureReading] = []
        let keys = groups.keys.sorted() + scan.temperatures.subtracting(groups.keys).sorted()
        for key in keys {
            try Task.checkCancellation()
            guard .now < deadline else { partial = true; break }
            let value: SMCValue?
            do {
                value = try diagnosticRead(key)
                if value == nil && !scan.temperatures.contains(key),
                   groups[key].map(profile.requiresAllKeys) != true { continue }
            } catch {
                value = nil
            }
            if value == nil { partial = true }
            let degrees: Double?
            if let value, value.type == "sp78", value.bytes.count == 2 {
                let bits = UInt16(value.bytes[0]) << 8 | UInt16(value.bytes[1])
                degrees = Double(Int16(bitPattern: bits)) / 256
            } else {
                degrees = try? value?.float(key)
            }
            temperatures.append(TemperatureReading(key: key, group: groups[key], celsius: degrees,
                                                   type: value?.type ?? ""))
        }
        try Task.checkCancellation()
        return Diagnostics(temperatures: temperatures.sorted { $0.key < $1.key }, fans: fans, ftst: testMode,
                           enumeratedKeyCount: scan.count, partialScan: partial || scan.partial, profile: profile)
    }
}
