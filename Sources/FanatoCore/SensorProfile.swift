import Foundation

/// The same SMC key can represent different sensors on different chips.
public enum SensorProfile: Sendable {
    case generic
    case m1Max
    case m2Max

    static let current: SensorProfile = {
        var buffer = [UInt8](repeating: 0, count: 128)
        var size = buffer.count
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return .generic }
        return profile(for: String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self))
    }()

    static func profile(for model: String) -> SensorProfile {
        switch model {
        case "MacBookPro18,2": .m1Max
        case "Mac14,6": .m2Max
        default: .generic
        }
    }

    var name: String {
        switch self {
        case .generic: "Generic Apple silicon"
        case .m1Max: "M1 Max · MacBookPro18,2"
        case .m2Max: "M2 Max · Mac14,6"
        }
    }

    // MacBookPro18,2 reports four pairs with the second channel about
    // 9.2 °C warmer. Use that channel for the mean and both for protection.
    private static let m1Graphics = [
        ["Tg04", "Tg05"], ["Tg0C", "Tg0D"], ["Tg0K", "Tg0L"], ["Tg0S", "Tg0T"]
    ]

    func isInactiveGPUReading(_ key: String, value: Double, readings: [String: Double]) -> Bool {
        guard self == .m1Max, let pair = Self.m1Graphics.first(where: { $0.contains(key) }) else { return false }
        // The offset was observed to one decimal place. It can only
        // explain an unavailable primary, never supply a temperature.
        return value == 0 || (key == pair[1] && readings[pair[0]] == 0 && abs(value - 9.2) < 0.05)
    }

    // Observed on Mac14,6. Each triplet/pair is a set of correlated readings,
    // not three/two separate cores. The middle CPU and second GPU readings
    // match the ftP*, ftE* and ftG* firmware index. These are probe numbers
    // within a bank, not physical core IDs. Never poll the aliases as well.
    private static let performance = [
        [
            ["Tp00", "Tp01", "Tp02"], ["Tp04", "Tp05", "Tp06"],
            ["Tp08", "Tp09", "Tp0A"], ["Tp0C", "Tp0D", "Tp0E"],
            ["Tp0W", "Tp0X", "Tp0Y"], ["Tp0a", "Tp0b", "Tp0c"],
            ["Tp0e", "Tp0f", "Tp0g"], ["Tp0i", "Tp0j", "Tp0k"]
        ],
        [
            ["Tp1A", "Tp1B", "Tp1C"], ["Tp1E", "Tp1F", "Tp1G"],
            ["Tp1I", "Tp1J", "Tp1K"], ["Tp1M", "Tp1N", "Tp1O"],
            ["Tp1g", "Tp1h", "Tp1i"], ["Tp1k", "Tp1l", "Tp1m"],
            ["Tp1o", "Tp1p", "Tp1q"], ["Tp1s", "Tp1t", "Tp1u"]
        ]
    ]
    private static let efficiency = ["Te04", "Te05", "Te06"]
    private static let auxiliary = [["Tp16", "Tp17", "Tp18"], ["Tp2G", "Tp2H", "Tp2I"]]
    private static let graphics = [
        ["Tg0W", "Tg0X"], ["Tg0e", "Tg0f"], ["Tg0i", "Tg0j"], ["Tg1g", "Tg1h"],
        ["Tg1k", "Tg1l"], ["Tg2W", "Tg2X"], ["Tg2e", "Tg2f"], ["Tg3Y", "Tg3Z"]
    ]

    private static let banks = performance.indices.map { performance[$0] + [auxiliary[$0]] }
    private static let m2Keys: [Sensor: [String]] = [
        .cpu: banks.flatMap { $0.joined() } + efficiency + ["TCMz"],
        .gpu: graphics.flatMap { $0 }
    ]

    var keys: [Sensor: [String]] {
        switch self {
        case .generic: SMCHardware.candidates
        case .m1Max: [.cpu: SMCHardware.candidates[.cpu, default: []], .gpu: Self.m1Graphics.flatMap { $0 }]
        case .m2Max: Self.m2Keys
        }
    }

    // The M1 CPU still uses generic discovery. Only a known layout
    // requires every key to be present on the very first poll.
    func requiresAllKeys(_ group: Sensor) -> Bool {
        self == .m2Max || (self == .m1Max && group == .gpu)
    }

    struct Probe: Sendable {
        let category: String
        let name: String?
        let averaged: Bool
    }

    private static let m2Probes: [String: Probe] = {
        var result: [String: Probe] = [:]
        func register(_ keys: [String], _ category: String, _ name: String, averaged: Bool = true) {
            for (index, key) in keys.enumerated() {
                let suffix = [" · A", "", " · C"][index]
                result[key] = Probe(category: category, name: name + suffix, averaged: averaged && index == 1)
            }
        }
        for (bank, probes) in performance.enumerated() {
            for (index, keys) in probes.enumerated() {
                register(keys, "CPU performance", "Bank \(bank + 1) · Probe \(index + 1)")
            }
        }
        register(efficiency, "CPU efficiency", "Efficiency probe")
        for (index, keys) in auxiliary.enumerated() {
            register(keys, "CPU auxiliary", "Auxiliary probe \(index + 1)", averaged: false)
        }
        for (index, keys) in graphics.enumerated() {
            register(keys, "GPU", "GPU probe \(index + 1)")
        }
        result["TCMz"] = Probe(category: "CPU", name: "Firmware peak", averaged: false)
        result["TCMb"] = Probe(category: "CPU", name: "Firmware reading", averaged: false)
        return result
    }()

    func probe(_ key: String, group: Sensor?) -> Probe {
        if self == .m1Max, group == .gpu, let index = Self.m1Graphics.firstIndex(where: { $0.contains(key) }) {
            let primary = Self.m1Graphics[index][1] == key
            return Probe(category: "GPU", name: "GPU probe \(index + 1)" + (primary ? "" : " · A"), averaged: primary)
        }
        if self == .m2Max, let probe = Self.m2Probes[key] { return probe }
        if ["TB0T", "TB1T", "TB2T"].contains(key) {
            return Probe(category: "Battery", name: "Battery temperature", averaged: false)
        }
        let category: String
        switch group {
        case .cpu: category = key.hasPrefix("Te") ? "CPU efficiency" : "CPU performance"
        case .gpu: category = "GPU"
        case nil: category = "Other"
        }
        return Probe(category: category, name: nil, averaged: group.map { !requiresAllKeys($0) } ?? false)
    }

    /// Give each active four-core bank one vote. A simple mean across all
    /// probes would give the efficiency bank just 1/17 of the CPU average.
    func average(_ group: Sensor, readings: [String: Double]) -> Double? {
        func mean(_ values: [Double]) -> Double? {
            values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        if self == .m1Max, group == .gpu {
            let values = Self.m1Graphics.compactMap { readings[$0[1]] }
            return values.count == Self.m1Graphics.count ? mean(values) : nil
        }
        guard self == .m2Max else { return mean(readings.keys.sorted().compactMap { readings[$0] }) }
        if group == .gpu { return mean(Self.graphics.compactMap { readings[$0[1]] }) }
        var averages = Self.performance.compactMap { bank in mean(bank.compactMap { readings[$0[1]] }) }
        if let efficiency = readings[Self.efficiency[1]] { averages.append(efficiency) }
        return mean(averages)
    }

    // An awake bank reports B = A + a fixed calibration. Inactive banks
    // instead report zero for A and just the calibration offsets for B/C.
    private static func idleValues(_ index: Int) -> [Double] {
        if index == 8 { return [0, 6.033, 7.425] }
        return index.isMultiple(of: 2) ? [0, 6.700, 8.425] : [0, 4.633, 5.325]
    }

    /// Exactly 40 °C can also be a placeholder. Require independent
    /// corroboration within this scan, including for the peak channels.
    func confirmedForties(_ readings: [String: Double]) -> Set<String> {
        guard self == .m2Max, readings.values.contains(40) else { return [] }
        var confirmed: Set<String> = []
        func check(_ keys: [String], offset: Double) {
            guard let a = readings[keys[0]], let b = readings[keys[1]],
                  (15...125).contains(a), (15...125).contains(b),
                  abs(b - a - offset) < 0.001 else { return }
            if a == 40 { confirmed.insert(keys[0]) }
            if b == 40 { confirmed.insert(keys[1]) }
            // C is consistently warmer than its calibrated companion B.
            if keys.count == 3, readings[keys[2]] == 40, b < 40 { confirmed.insert(keys[2]) }
        }
        for bank in Self.banks {
            for (index, keys) in bank.enumerated() {
                check(keys, offset: Self.idleValues(index)[1])
            }
        }
        check(Self.efficiency, offset: 6.100)
        if readings["TCMz"] == 40 {
            let triplets = Self.banks.flatMap { $0 } + [Self.efficiency]
            if triplets.contains(where: { confirmed.contains($0[2]) }),
               triplets.joined().allSatisfy({ key in
                   guard let value = readings[key] else { return false }
                   return value < 40 || confirmed.contains(key)
               }) {
                confirmed.insert("TCMz")
            }
        }
        for keys in Self.graphics {
            check(keys, offset: keys[0].hasSuffix("W") ? 6.567 : 5.700)
        }
        return confirmed
    }

    private static let idleOffsets = Dictionary(uniqueKeysWithValues: banks.flatMap { bank in
        bank.enumerated().flatMap { index, keys in
            zip(keys, idleValues(index))
        }
    })

    private static func matchesIdle(_ key: String, readings: [String: Double]) -> Bool {
        guard let offset = idleOffsets[key], let value = readings[key] else { return false }
        return abs(value - offset) < 0.001
    }

    // Mac14,6 reported 260.6 °C on Tp18. Each bank's auxiliary triplet
    // sleeps with its performance probes and shares their C-channel spikes.
    private static let bankByCKey = Dictionary(uniqueKeysWithValues: banks.enumerated().flatMap { index, bank in
        bank.map { ($0[2], index) }
    })

    func isPossibleFirmwareSpike(_ key: String, _ value: Double) -> Bool {
        self == .m2Max && (256..<270).contains(value) && (key == "TCMz" || Self.bankByCKey[key] != nil)
    }

    struct MirroredIdleSpike {
        let key: String
        let value: Double
        let bank: Int

        func moved(from previous: Self) -> Bool {
            bank == previous.bank && key != previous.key && value != previous.value
        }
    }

    // Mac14,6 showed a spike and its exact TCMz echo moving from Tp1q to
    // Tp1K at a firmware refresh. Require every other channel to corroborate
    // a complete layout on each side of the refresh.
    func mirroredIdleSpike(_ readings: [String: Double], valid: [String: Double],
                           spikes: [String]) -> MirroredIdleSpike? {
        guard self == .m2Max, spikes.count == 2, spikes.contains("TCMz"),
              let key = spikes.first(where: { $0 != "TCMz" }), let bank = Self.bankByCKey[key],
              let value = readings[key], value == readings["TCMz"],
              Self.banks[bank].joined().allSatisfy({ $0 == key || Self.matchesIdle($0, readings: readings) }),
              Self.efficiency.allSatisfy({ valid[$0] != nil }) else { return nil }
        let other = Self.banks[1 - bank].joined()
        guard other.allSatisfy({ valid[$0] != nil }) ||
              other.allSatisfy({ Self.matchesIdle($0, readings: readings) }) else { return nil }
        return MirroredIdleSpike(key: key, value: value, bank: bank)
    }

    /// A split refresh can leave a mix of live readings, idle offsets and
    /// spikes. This only authorizes waiting for a new, fully validated scan.
    func canWaitForRefresh(_ readings: [String: Double], valid: [String: Double], spikes: [String]) -> Bool {
        guard self == .m2Max, let cpuKeys = Self.m2Keys[.cpu] else { return false }
        if !spikes.isEmpty {
            return cpuKeys.allSatisfy { key in
                valid[key] != nil || spikes.contains(key) || Self.matchesIdle(key, readings: readings)
            }
        }
        // A mixed bank merits a little more time to refresh, never acceptance.
        return Self.banks.contains { bank in
            var idleCount = 0
            for keys in bank {
                if keys.allSatisfy({ Self.matchesIdle($0, readings: readings) }) {
                    idleCount += 1
                } else if !keys.allSatisfy({ (15...125).contains(readings[$0] ?? 0) }) {
                    return false
                }
            }
            return idleCount > 0 && idleCount < bank.count
        }
    }

    func inactiveCPUKeys(_ readings: [String: Double]) -> Set<String> {
        guard self == .m2Max else { return SMCHardware.inactiveCPUKeys(readings) }
        // Recognize only complete, model-specific idle patterns. Never infer
        // a sleeping bank from a lone zero, absent key or partial refresh.
        guard let efficiency = readings["Te05"], (15...125).contains(efficiency),
              efficiency != 40 || confirmedForties(readings).contains("Te05") else { return [] }
        var inactive: Set<String> = []
        for bank in Self.banks {
            let asleep = bank.joined().allSatisfy { Self.matchesIdle($0, readings: readings) }
            if asleep { inactive.formUnion(bank.joined()) }
        }
        return inactive
    }
}
