import Foundation
import OSLog

struct FanControlError: LocalizedError {
    let errorDescription: String?
    let conflictingFan: Int?

    init(_ id: Int, _ detail: String, conflict: Bool = false) {
        conflictingFan = conflict ? id : nil
        let action = conflict
            ? "Check fan diagnostics and confirm both fans are on Auto before retrying."
            : "Leave cooling on automatic and check fan diagnostics."
        errorDescription = "Fan \(id + 1) \(detail). \(action)"
    }
}

/// Confine each instance to a single serial queue. The monitor has no journal
/// and cannot write. Only the helper supplies a durable ownership journal.
public final class SMCHardware {
    private static let sensorLog = Logger(subsystem: FanatoID.app, category: "sensor")
    let transport: SMCTransport
    let profile: SensorProfile
    private let wait: (TimeInterval) -> Void
    private let persist: ((Set<Int>) throws -> Void)?
    public private(set) var managed: Set<Int>
    private var needsRecovery: Bool
    private var pendingJournalRepair = false
    private var unconfirmed: Set<Int>
    private var released: Set<Int> = []
    private var verifiedTargets: [Int: Double] = [:]
    private var liveKeys: [Sensor: [String]] = [:]
    private var measured: Set<String> = []

    public convenience init() throws {
        try self.init(transport: AppleSMC(), recovering: [], profile: .current, persist: nil)
    }

    public convenience init(recovering: Set<Int>, persist: @escaping (Set<Int>) throws -> Void) throws {
        try self.init(transport: AppleSMC(), recovering: recovering, profile: .current, persist: persist)
    }

    init(transport: SMCTransport, recovering: Set<Int>, profile: SensorProfile = .generic,
         wait: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
         persist: ((Set<Int>) throws -> Void)?) {
        self.wait = wait
        self.transport = transport
        self.profile = profile
        self.persist = persist
        unconfirmed = recovering
        managed = recovering
        needsRecovery = !recovering.isEmpty
    }

    // Observed core keys only. Do not guess from every T* key: some are
    // headroom, static limits or unrelated board temperatures.
    static let candidates: [Sensor: [String]] = [
        .cpu: [
            "Tp00", "Tp01", "Tp04", "Tp05", "Tp06", "Tp08", "Tp09", "Tp0C", "Tp0D", "Tp0E",
            "Tp0G", "Tp0H", "Tp0K", "Tp0L", "Tp0M", "Tp0O", "Tp0P", "Tp0R", "Tp0T", "Tp0U",
            "Tp0V", "Tp0X", "Tp0Y", "Tp0a", "Tp0b", "Tp0c", "Tp0d", "Tp0e", "Tp0f", "Tp0g",
            "Tp0h", "Tp0i", "Tp0j", "Tp0m", "Tp0n", "Tp0o", "Tp0p", "Tp0u", "Tp0y", "Tp0z",
            "Tp10", "Tp1E", "Tp1F", "Tp1G", "Tp1Q", "Tp1R", "Tp1S", "Tp1h", "Tp1l", "Tp1p",
            "Tp1t", "Te04", "Te05", "Te06", "Te09", "Te0G", "Te0H", "Te0I", "Te0K", "Te0L",
            "Te0M", "Te0P", "Te0Q", "Te0R", "Te0S", "Te0T", "Te0U"
        ],
        .gpu: [
            "Tg04", "Tg05", "Tg0C", "Tg0D", "Tg0G", "Tg0H", "Tg0K", "Tg0L", "Tg0T",
            "Tg0d", "Tg0e", "Tg0f", "Tg0j", "Tg0k", "Tg1U", "Tg1k"
        ]
    ]

    // On Mac14,6 a whole Tp0 or Tp1 bank can switch from live readings to
    // zero and small calibration offsets while the other bank stays live.
    // A single dropped sensor or a partial transition is still a fault.
    static func inactiveCPUKeys(_ readings: [String: Double]) -> Set<String> {
        for (prefix, other) in [("Tp0", "Tp1"), ("Tp1", "Tp0")] {
            let bank = readings.filter { $0.key.hasPrefix(prefix) }
            guard bank.count >= 3, bank.values.contains(0),
                  bank.values.contains(where: { $0 > 0 }),
                  bank.values.allSatisfy({ (0..<10).contains($0) }) else { continue }
            let live = readings.filter { $0.key.hasPrefix(other) }
            guard live.count >= 3, live.values.allSatisfy({ (15...125).contains($0) && $0 != 40 }) else { continue }
            return Set(bank.keys)
        }
        return []
    }

    private enum SensorIssue: LocalizedError {
        case missing(String)
        case inactive(String, Double)
        case response(String)
        case malformed(String)
        case outOfRange(String, Double)
        case firmwareSpike(String, Double, affected: Int, scans: Int)

        var errorDescription: String? {
            switch self {
            case let .missing(key): "Sensor \(key) was unavailable after resampling."
            case let .inactive(key, value):
                "Sensor \(key) returned \(String(format: "%.1f", value)) °C after resampling. Could not confirm a valid temperature."
            case let .response(key): "The SMC returned an invalid response while reading sensor \(key)."
            case let .malformed(key): "Sensor \(key) returned malformed temperature data."
            case let .outOfRange(key, value):
                "Sensor \(key) returned an out-of-range temperature of \(String(format: "%.1f", value)) °C."
            case let .firmwareSpike(key, value, affected, scans):
                "Sensor \(key) returned an out-of-range temperature of \(String(format: "%.1f", value)) °C after \(scans) CPU scans (\(affected) affected)."
            }
        }
    }

    public static func sensorLogReason(_ error: any Error) -> String? {
        if canWaitForGPU(error) { return error.localizedDescription }
        return (error as? SensorIssue)?.errorDescription
    }

    /// Only a read-only startup check may wait. An active session must
    /// still stop and restore automatic control on this error.
    public static func canWaitForGPU(_ error: any Error) -> Bool {
        if case SMCError.inactiveGPU = error { return true }
        return false
    }

    private func readTemperature(_ key: String) throws -> Double? {
        let value: SMCValue?
        do { value = try transport.read(key) }
        catch SMCError.invalid { throw SensorIssue.response(key) }
        guard let value else { return nil }
        guard let temperature = try? value.float(key) else { throw SensorIssue.malformed(key) }
        guard temperature <= 125 || profile.isPossibleFirmwareSpike(key, temperature) else {
            throw SensorIssue.outOfRange(key, temperature)
        }
        return temperature
    }

    public func snapshot() throws -> Snapshot {
        var temperatures: [Sensor: Double] = [:]
        var peaks: [Sensor: Double] = [:]
        var hottestKeys: [Sensor: String] = [:]
        var primaryReadings: [Sensor: Snapshot.PrimaryReadings] = [:]
        var nextKeys = liveKeys
        var nextMeasured = measured
        var rejectedSpike: (key: String, value: Double)?
        var movedSpike: (from: String, to: String)?
        var inactiveGPU: SMCError?
        var cpuAttempts = 0
        for (sensor, candidates) in profile.keys {
            let requiresAll = profile.requiresAllKeys(sensor)
            let keys = liveKeys[sensor] ?? candidates
            var primaryPeak: (key: String, value: Double)?
            var beforeRefresh: SensorProfile.MirroredIdleSpike?
            // An ambiguous dropout gets one retry. A recognized CPU bank
            // transition or firmware spike gets one more after a refresh.
            // At most 1.2 seconds of waits per poll, below the 2s UI timeout.
            for attempt in 0...2 {
                var readings: [String: Double] = [:]
                var loss: SensorIssue?
                var spikes: [String] = []
                for key in keys {
                    guard let temperature = try readTemperature(key) else {
                        if requiresAll || liveKeys[sensor] != nil { loss = loss ?? .missing(key) }
                        continue
                    }
                    if temperature > 125 { spikes.append(key) }
                    readings[key] = temperature
                }
                if let key = spikes.first, let value = readings[key] {
                    rejectedSpike = (key, value)
                    loss = loss ?? .firmwareSpike(key, value, affected: spikes.count, scans: attempt + 1)
                }
                // Only a verified layout can establish an idle bank on a cold start.
                let inactive = sensor == .cpu ? profile.inactiveCPUKeys(readings.filter {
                    requiresAll || nextMeasured.contains($0.key) || ($0.value >= 15 && $0.value != 40)
                }) : []
                var valid: [String: Double] = [:]
                var primaryCount = 0
                let confirmed = profile.confirmedForties(readings)
                for key in keys {
                    guard let temperature = readings[key], temperature <= 125 else { continue }
                    guard temperature >= 15, temperature != 40 || confirmed.contains(key) else {
                        // Resample the entire GPU before disregarding a zero
                        // secondary channel. Every primary remains mandatory.
                        if attempt > 0, sensor == .gpu,
                           profile.isInactiveGPUReading(key, value: temperature, readings: readings) {
                            if profile.probe(key, group: sensor).averaged {
                                inactiveGPU = inactiveGPU ?? .inactiveGPU(key, temperature)
                            }
                        } else if requiresAll || nextMeasured.contains(key), !inactive.contains(key) {
                            loss = loss ?? .inactive(key, temperature)
                        }
                        continue
                    }
                    nextMeasured.insert(key)
                    valid[key] = temperature
                    if profile.probe(key, group: sensor).averaged {
                        primaryCount += 1
                        if temperature > (primaryPeak?.value ?? 0) { primaryPeak = (key, temperature) }
                    }
                    // Retain the highest valid observation across all scans.
                    if temperature > (peaks[sensor] ?? 0) {
                        peaks[sensor] = temperature
                        hottestKeys[sensor] = key
                    }
                }
                if attempt > 0, case .firmwareSpike = loss,
                   let spike = profile.mirroredIdleSpike(readings, valid: valid, spikes: spikes) {
                    if attempt == 1 {
                        beforeRefresh = spike
                    } else if let beforeRefresh, spike.moved(from: beforeRefresh) {
                        // Each C probe showed its idle offset in the other
                        // scan. Neither the spike nor its echo entered valid.
                        movedSpike = (beforeRefresh.key, spike.key)
                        loss = nil
                    }
                }
                if let loss {
                    if attempt == 0 {
                        wait(0.05)
                    } else if attempt == 1, sensor == .cpu,
                              profile.canWaitForRefresh(readings, valid: valid, spikes: spikes) {
                        wait(1.1)
                    } else {
                        throw loss
                    }
                    continue
                }
                if sensor == .cpu { cpuAttempts = attempt + 1 }
                temperatures[sensor] = profile.average(sensor, readings: valid)
                if let primaryPeak {
                    primaryReadings[sensor] = .init(count: primaryCount, peak: primaryPeak.value,
                                                    hottestKey: primaryPeak.key)
                }
                if liveKeys[sensor] == nil, !readings.isEmpty { nextKeys[sensor] = keys.filter { readings[$0] != nil } }
                break
            }
        }
        let currentFans = try fans()
        // Group iteration order is unspecified. A concurrent CPU or fan
        // fault must take precedence over waiting for the GPU to wake.
        if inactiveGPU != nil {
            guard !currentFans.isEmpty else { throw SMCError.invalid("FNum") }
            guard temperatures[.cpu] != nil else { throw SMCError.invalid("CPU") }
        }
        // Keep the independently verified CPU history while waiting, so
        // a probe lost during wake cannot be mistaken for an unused slot.
        liveKeys = nextKeys
        measured = nextMeasured
        if let inactiveGPU { throw inactiveGPU }
        if let movedSpike {
            Self.sensorLog.notice("Confirmed idle bank after the spike mirrored by TCMz moved from \(movedSpike.from, privacy: .public) to \(movedSpike.to, privacy: .public).")
        } else if let spike = rejectedSpike {
            Self.sensorLog.notice("Recovered after rejecting \(spike.key, privacy: .public) \(spike.value, format: .fixed(precision: 1), privacy: .public) °C in \(cpuAttempts, privacy: .public) CPU scans.")
        }
        var snapshot = Snapshot(temperatures: temperatures, fans: currentFans, hottestKeys: hottestKeys, peaks: peaks)
        snapshot.primaryReadings = primaryReadings
        return snapshot
    }

    private func required(_ key: String) throws -> SMCValue {
        guard let value = try transport.read(key) else { throw SMCError.invalid(key) }
        return value
    }

    private func rpm(_ key: String) throws -> Double {
        let value = try required(key).float(key)
        guard (0...10_000).contains(value) else { throw SMCError.invalid(key) }
        return value
    }

    private func fans() throws -> [Fan] {
        let count = try required("FNum").byte("FNum")
        guard count <= 2 else { throw SMCError.invalid("FNum") }
        return try (0..<count).map { id in
            let fan = try Fan(id: id, rpm: rpm("F\(id)Ac"), minimum: rpm("F\(id)Mn"), maximum: rpm("F\(id)Mx"))
            guard fan.minimum < fan.maximum else { throw SMCError.invalid("F\(id)Mx") }
            return fan
        }
    }

    private func modeByte(_ id: Int) throws -> (key: String, value: Int) {
        guard (0...1).contains(id) else { throw SMCError.invalid("FNum") }
        let upper = "F\(id)Md", lower = "F\(id)md"
        let a = try transport.read(upper), b = try transport.read(lower)
        guard (a == nil) != (b == nil), let value = a ?? b else {
            let status = a == nil ? "both absent" : "both present"
            throw FanControlError(id, "has unsupported mode keys (\(upper) and \(lower) \(status))")
        }
        let key = a == nil ? lower : upper
        guard let state = try? value.byte(key) else {
            throw FanControlError(id, "has unsupported mode \(key)=\(value.bytes) of type \(value.type)")
        }
        return (key, state)
    }

    public static func conflictingFan(_ error: any Error) -> Int? {
        (error as? FanControlError)?.conflictingFan
    }

    /// Read-only check before requesting control. An idle fan can wait for
    /// macOS to wake it only if every other fan is idle or automatic.
    public func waitingForFanWake() throws -> Bool {
        let current = try fans()
        guard !current.isEmpty else { throw SMCError.invalid("FNum") }
        var waiting = false
        for fan in current {
            let id = fan.id
            var state = try modeByte(id)
            let target = try rpm("F\(id)Tg")
            let reading = FanReading(id: id, modeKey: state.key, mode: state.value, rpm: fan.rpm,
                                     target: target, minimum: fan.minimum, maximum: fan.maximum)
            if reading.isIdle {
                waiting = true
                continue
            }
            if reading.hasIdleMode {
                // macOS may wake the fan between the mode and target reads.
                // Recheck once and require the same key to report Auto.
                let latest = try modeByte(id)
                guard latest.key == state.key else {
                    throw FanControlError(id, "changed mode keys during startup")
                }
                state = latest
            }
            if state.value == 1 {
                throw FanControlError(id, "was already in manual mode (\(state.key)=1)", conflict: true)
            }
            guard state.value == 0 else {
                throw FanControlError(id, "has unsupported mode \(state.key)=\(state.value) at \(fan.rpm) RPM with target \(target) RPM")
            }
        }
        return waiting
    }

    // Acquisition, verification and recovery only accept Auto and manual.
    private func mode(_ id: Int) throws -> (key: String, manual: Bool) {
        let state = try modeByte(id)
        guard state.value <= 1 else {
            throw FanControlError(id, "has unsupported mode \(state.key)=\(state.value)")
        }
        return (state.key, state.value == 1)
    }

    private func checkedMode(_ id: Int) throws -> (key: String, manual: Bool) {
        let state = try mode(id)
        guard state.manual == managed.contains(id) else {
            if state.manual {
                throw FanControlError(id, "was already in manual mode (\(state.key)=1)", conflict: true)
            }
            throw FanControlError(id, "lost manual mode before update (\(state.key)=0)")
        }
        return state
    }

    public func apply(_ rpms: [Double]) throws {
        try apply(rpms, whileSafe: { true })
    }

    // SMC writes may be acknowledged a second before readback catches up.
    // Share each polling budget across both fans. Never retry a manual write.
    private static let interval = 0.05
    private static let polls = 23
    private static let releasePolls = 25
    private static let ambiguousPolls = 34

    public func apply(_ rpms: [Double], whileSafe: () -> Bool) throws {
        func checkSafety() throws {
            guard whileSafe() else { throw SMCError.readOnly }
        }
        guard let persist, !needsRecovery else { throw SMCError.readOnly }
        do {
            let current = try fans()
            guard !current.isEmpty, current.count == rpms.count,
                  managed.isSubset(of: current.indices) else { throw SMCError.invalid("FNum") }
            // Preflight all fans before touching the first one.
            let targets = try zip(current, rpms).map { fan, target -> Float in
                let key = "F\(fan.id)Tg"
                let low = fan.minimum.rounded(.up)
                let high = fan.maximum.rounded(.down)
                guard (fan.minimum...fan.maximum).contains(target), low <= high else {
                    throw SMCError.invalid(key)
                }
                let actual = try rpm(key)
                if try checkedMode(fan.id).manual, verifiedTargets[fan.id] != actual {
                    let expected = verifiedTargets[fan.id].map { String($0) } ?? "unverified"
                    throw FanControlError(fan.id, "target changed before update (\(key)=\(actual), expected \(expected) RPM)")
                }
                return Float(min(high, max(low, target.rounded())))
            }
            var acquired: [Int] = []
            for id in current.indices where !managed.contains(id) {
                try checkSafety()
                _ = try checkedMode(id)
                let next = managed.union([id])
                // Recheck after the durable save. Until we actually attempt a
                // write, rollback repairs only the journal for this fan.
                pendingJournalRepair = true
                try persist(next)
                let state = try checkedMode(id)
                try checkSafety()
                pendingJournalRepair = false
                managed = next
                unconfirmed.insert(id)
                do {
                    try transport.write(state.key, .byte(1))
                } catch {
                    throw FanControlError(id, "manual mode write failed (\(state.key)=1). \(error.localizedDescription)")
                }
                acquired.append(id)
            }
            let initial = try confirmManual(acquired, checkSafety: checkSafety)
            unconfirmed.subtract(acquired)
            var previous: [Double] = []
            for id in current.indices {
                let key = "F\(id)Tg"
                let actual = try rpm(key)
                if let expected = verifiedTargets[id] ?? initial[id], actual != expected {
                    throw FanControlError(id, "target changed before update (\(key)=\(actual), expected \(expected) RPM)")
                }
                previous.append(actual)
                _ = try checkedMode(id)
                try checkSafety()
                do {
                    try transport.write(key, .float(targets[id]))
                } catch {
                    throw FanControlError(id, "target write failed (\(key)=\(targets[id]) RPM). \(error.localizedDescription)")
                }
            }
            try confirmTargets(targets, previous: previous, checkSafety: checkSafety)
            for id in current.indices { verifiedTargets[id] = Double(targets[id]) }
        } catch {
            try restore()
            throw error
        }
    }

    private func confirmManual(_ acquired: [Int], checkSafety: () throws -> Void) throws -> [Int: Double] {
        guard !acquired.isEmpty else { return [:] }
        var initial: [Int: Double] = [:]
        for attempt in 0...Self.polls {
            if attempt > 0 { wait(Self.interval) }
            try checkSafety()
            var stable = true
            for id in acquired {
                let state = try mode(id)
                let key = "F\(id)Tg"
                if let expected = initial[id] {
                    guard state.manual else {
                        throw FanControlError(id, "lost manual mode during setup (\(state.key)=0)")
                    }
                    let actual = try rpm(key)
                    guard actual == expected else {
                        throw FanControlError(id, "target changed during setup (\(key)=\(actual), expected \(expected) RPM)")
                    }
                } else {
                    guard attempt < Self.polls else {
                        let value = state.manual ? 1 : 0
                        throw FanControlError(id, "rejected manual mode (\(state.key)=\(value), expected stable 1)")
                    }
                    if state.manual { initial[id] = try rpm(key) }
                    stable = false
                }
            }
            if stable { break }
        }
        return initial
    }

    private func confirmTargets(_ targets: [Float], previous: [Double], checkSafety: () throws -> Void) throws {
        for attempt in 0...Self.polls {
            if attempt > 0 { wait(Self.interval) }
            try checkSafety()
            var complete = true
            for id in targets.indices {
                let key = "F\(id)Tg"
                let actual = try rpm(key)
                let result = try mode(id)
                guard result.manual else {
                    throw FanControlError(id, "lost manual mode after target write (\(result.key)=0)")
                }
                if actual != Double(targets[id]) {
                    // Only the stale prior value can be a delayed write.
                    guard actual == previous[id], attempt < Self.polls else {
                        throw FanControlError(id, "target readback failed (\(key)=\(actual), requested \(targets[id]) RPM)")
                    }
                    complete = false
                }
            }
            if complete { break }
        }
    }

    /// Attempt every owned fan even if one fails. A failed journal update
    /// remains pending so the next watchdog tick can retry it.
    public func restore() throws {
        guard let persist else { return }
        // A crash or throwing write can leave a pending manual transition
        // behind an apparently automatic reading. Observe those fans for the
        // full window. Other fans need three consecutive automatic readings.
        var pending = managed.subtracting(released)
        var commanded = Set<Int>()
        let observing = unconfirmed
        var automatic: [Int: Int] = [:]
        for attempt in 0...Self.ambiguousPolls {
            if pending.isEmpty { break }
            if attempt > 0 { wait(Self.interval) }
            for id in pending.sorted() {
                do {
                    let ambiguous = observing.contains(id)
                    let state = try mode(id)
                    if attempt == 0, ambiguous, !state.manual {
                        // Queue Auto behind a possibly accepted manual write.
                        // A later observed transition to manual still needs
                        // an explicit release, even after this compensation.
                        try transport.write(state.key, .byte(0))
                    }
                    if state.manual {
                        automatic[id] = 0
                        if commanded.insert(id).inserted {
                            try transport.write(state.key, .byte(0))
                            // Adoption was observed. Retries need only verify
                            // release and must not enqueue another compensation.
                            unconfirmed.remove(id)
                        }
                    } else {
                        automatic[id, default: 0] += 1
                        if automatic[id, default: 0] >= 3, !ambiguous || attempt == Self.ambiguousPolls {
                            // Never touch this mode again on a journal retry.
                            unconfirmed.remove(id)
                            released.insert(id)
                            verifiedTargets[id] = nil
                            pending.remove(id)
                        }
                    }
                    if !ambiguous, attempt >= Self.releasePolls { pending.remove(id) }
                } catch {
                    pending.remove(id) // Retain ownership for watchdog recovery.
                }
            }
        }
        for id in released.sorted() {
            do {
                let remaining = managed.subtracting([id])
                try persist(remaining)
                pendingJournalRepair = false
                managed = remaining
                released.remove(id)
            } catch {
                continue
            }
        }
        if pendingJournalRepair {
            needsRecovery = true
            let remaining = managed.subtracting(released)
            try persist(remaining)
            managed = remaining
            released.removeAll()
            pendingJournalRepair = false
        }
        needsRecovery = !managed.isEmpty
        if needsRecovery { throw SMCError.restore }
    }
}
