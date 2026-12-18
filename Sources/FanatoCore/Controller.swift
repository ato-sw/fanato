import Foundation

public enum ControlError: LocalizedError {
    case invalidInput, staleSample, stalled

    public var errorDescription: String? {
        switch self {
        case .invalidInput: "Check the cooling temperatures, CPU and GPU readings, and fan limits."
        case .staleSample: "The sampling interval is invalid or too long."
        case .stalled: "A fan failed to reach half its requested speed."
        }
    }
}

extension Snapshot {
    /// Describes an immediate maximum cooling trigger in these readings.
    /// Only the helper's decision trace can confirm the actual command.
    public func peakCoolingReason(fullSpeed: Double) -> String? {
        guard Settings.fullSpeedRange.contains(fullSpeed),
              Sensor.allCases.allSatisfy(hasValidReadings(for:)) else { return nil }
        if let peak = peaks.values.max(), peak >= Controller.peakOverride,
           let sensor = Sensor.allCases.first(where: { peaks[$0] == peak }) {
            let key = hottestKeys[sensor].map { " (\($0))" } ?? ""
            return "\(sensor.rawValue.uppercased()) peak\(key) at \(String(format: "%.1f", peak)) °C. Maximum cooling."
        }
        guard let mean = temperatures.values.max(), mean >= fullSpeed,
              let sensor = Sensor.allCases.first(where: { temperatures[$0] == mean }) else { return nil }
        return "\(sensor.rawValue.uppercased()) average at \(String(format: "%.1f", mean)) °C. Maximum cooling."
    }
}

/// Keep one instance per uninterrupted control session. Discard it on any failure.
public struct Controller: Sendable {
    public static let peakRampStart = 90.0
    public static let peakOverride = 100.0

    private struct State: Sendable {
        let time: TimeInterval
        let sensor: Sensor
        let raw: Double
        let otherMean: Double
        let cpuPeak: Double
        let gpuPeak: Double
        let learned: Double
        let filtered: Double
        let correction: Double
        let fans: [Fan]
        let rpms: [Double]
        let lag: [TimeInterval]
    }

    private var previous: State?

    public init() {}

    // Only integrate sustained load. Use the lower of the raw and smoothed
    // means so the correction drops promptly when the load ends.
    private func loadCorrection(settings: Settings, raw: Double, filtered: Double,
                                headroom: Double, fullSpeed: Bool, dt: Double) -> Double {
        // Re-clamp to any new thresholds rather than dropping airflow when
        // the user moves a slider under load.
        guard let previous, previous.sensor == settings.sensor else { return 0 }
        let excess = min(raw, filtered) - settings.target - 1
        guard excess > 0 else { return 0 }
        // A spike can temporarily reduce headroom. Pause accumulation at
        // that limit but preserve prior correction until the load eases.
        let limit = min(0.40, 0.10 * excess)
        let retained = min(limit, previous.correction)
        guard !fullSpeed, retained < headroom else { return retained }
        let lastExcess = min(previous.raw, previous.filtered) - settings.target - 1
        let sustained = max(0, min(excess, lastExcess))
        return min(limit, headroom, retained + 0.0025 * sustained * dt)
    }

    public mutating func step(snapshot: Snapshot, settings: Settings, now: TimeInterval) throws -> Decision {
        let fans = snapshot.fans
        guard settings.isValid,
              let raw = snapshot.temperatures[settings.sensor],
              Sensor.allCases.allSatisfy(snapshot.hasValidReadings(for:)),
              let cpuMean = snapshot.temperatures[.cpu], let cpuPeak = snapshot.peaks[.cpu],
              let gpuMean = snapshot.temperatures[.gpu], let gpuPeak = snapshot.peaks[.gpu],
              (1...2).contains(fans.count),
              Set(fans.map(\.id)).count == fans.count,
              fans.allSatisfy({ fan in
                  (0...1).contains(fan.id) && (0...10_000).contains(fan.rpm)
                      && fan.minimum >= 0 && fan.maximum > fan.minimum && fan.maximum <= 10_000
              }) else { throw ControlError.invalidInput }
        let dt = previous.map { now - $0.time } ?? 0
        guard now.isFinite, now >= 0, previous == nil || (dt > 0 && dt <= 6) else {
            throw ControlError.staleSample
        }

        let hottest = max(cpuPeak, gpuPeak)
        let hottestMean = max(cpuMean, gpuMean)
        let history = previous?.sensor == settings.sensor ? previous : nil
        let baselineCap = min(50, settings.target - 10)
        let seed = history?.learned ?? 40
        // Learn upward at most 1 °C per two minutes, only while both groups are cool.
        let drift = history != nil && raw > seed && hottest <= baselineCap ? dt / 120 : 0
        // A cold start is provisional. Require two consecutive lows to lower the
        // learned baseline, so a single cold outlier cannot persist under load.
        let confirmedLow = max(raw, history?.raw ?? seed)
        let learned = min(confirmedLow, baselineCap, seed + drift)
        // Baseline is informational. A low idle reading should never make
        // holding the selected target noisier.
        let baseline = history == nil ? min(raw, learned) : learned
        let last = history?.filtered ?? raw
        let filtered = last + (raw - last) * (1 - exp(-dt / 3))
        let gap = settings.fullSpeed - settings.target
        let excess = filtered - settings.target
        let base: Double
        let lead: Double
        if excess <= 0 {
            // Stay at minimum until 5 °C below target, then ease up to 10%.
            lead = 0
            base = 0.10 * max(0, 1 + excess / 5)
        } else {
            // Ramp from 10% to 100%. Lead by at most three seconds of rise
            // capped by the current excess, 3 °C and the latest raw mean.
            let rise = dt > 0 ? (filtered - last) / dt : 0
            lead = max(0, min(3 * rise, 3, raw - filtered, excess))
            base = 0.10 + 0.90 * min(1, (excess + lead) / gap)
        }
        // Only a raw group average reaching the slider or an extreme
        // individual reading can override the rise limit, even on takeover.
        let fullSpeedReason: CoolingTrace.Reason?
        if hottest >= Self.peakOverride {
            fullSpeedReason = .fullPeak
        } else if hottestMean >= settings.fullSpeed {
            fullSpeedReason = .fullAverage
        } else {
            fullSpeedReason = nil
        }

        // Require consecutive readings from the same group. Switching the
        // selected sensor changes the curve, but preserves both groups' history.
        let sustainedPeak = previous.map {
            max(min(cpuPeak, $0.cpuPeak), min(gpuPeak, $0.gpuPeak))
        } ?? 0
        let peakFloor = fullSpeedReason == .fullPeak ? 1 :
            max(0, (sustainedPeak - Self.peakRampStart) / (Self.peakOverride - Self.peakRampStart))
        let otherMean = settings.sensor == .cpu ? gpuMean : cpuMean
        let sustainedMean = previous.map {
            min(otherMean, $0.sensor == settings.sensor ? $0.otherMean : $0.raw)
        } ?? 0
        let averageFloor = otherMean >= settings.fullSpeed ? 1 :
            max(0, 1 + (sustainedMean - settings.fullSpeed) / min(8, gap))

        let headroom = 0.80 * (1 - base)
        let correction = loadCorrection(settings: settings, raw: raw, filtered: filtered,
                                        headroom: headroom, fullSpeed: fullSpeedReason != nil, dt: dt)
        let applied = min(correction, headroom)
        let demand = base + applied
        let desired = max(demand, averageFloor, peakFloor)
        var reasons: [CoolingTrace.Reason]
        if let fullSpeedReason {
            reasons = [fullSpeedReason]
        } else if desired > demand {
            reasons = [averageFloor >= peakFloor ? .averageRamp : .peakRamp]
        } else {
            reasons = [base == 0 ? .minimum : (excess <= 0 ? .nearTarget : .aboveTarget)]
            if lead > 0 { reasons.append(.rising) }
            if applied > 0 { reasons.append(.sustained) }
        }
        let cool = raw < settings.target && hottestMean < settings.fullSpeed - 8
            && hottest < Self.peakRampStart
        let fallRate = cool ? 0.09 : 0.06

        var rpms: [Double] = []
        var fanTraces: [CoolingTrace.FanTrace] = []
        var lag = Array(repeating: 0.0, count: fans.count)
        for (index, fan) in fans.enumerated() {
            let span = fan.maximum - fan.minimum
            let target = fan.minimum + desired * span
            var requested = fan.maximum
            var fanReasons = reasons
            if let previous {
                guard fans.count == previous.fans.count,
                      fan.id == previous.fans[index].id,
                      fan.minimum == previous.fans[index].minimum,
                      fan.maximum == previous.fans[index].maximum else { throw ControlError.invalidInput }
                let commanded = previous.rpms[index]
                if commanded >= 500 && fan.rpm < commanded / 2 {
                    lag[index] = previous.lag[index] + dt
                    guard lag[index] < 10 else { throw ControlError.stalled }
                }
                if fullSpeedReason == nil {
                    // All gradual cooling demands share the same rate limits.
                    requested = min(commanded + span * 0.20 * dt, max(commanded - span * fallRate * dt, target))
                    if requested < target { fanReasons.append(.riseLimited) }
                    if requested > target { fanReasons.append(.fallLimited) }
                }
            } else if fullSpeedReason == nil {
                // Avoid an abrupt drop when taking over from automatic cooling.
                requested = max(fan.rpm, target)
                if requested > target { fanReasons = [.takeoverHold] }
            }
            rpms.append(min(fan.maximum, requested))

            // Match the helper's integer SMC targets, preserving the fractional
            // command in controller state for subsequent rate calculations.
            func targetRPM(_ value: Double) -> Int {
                Int(min(fan.maximum.rounded(.down), max(fan.minimum.rounded(.up), value.rounded())))
            }
            fanTraces.append(.init(id: fan.id, minimumRPM: fan.minimum, maximumRPM: fan.maximum,
                                   measuredRPM: fan.rpm, previousRPM: previous.map { targetRPM($0.rpms[index]) },
                                   requestedRPM: targetRPM(requested), reasons: fanReasons))
        }
        previous = State(time: now, sensor: settings.sensor, raw: raw, otherMean: otherMean,
                         cpuPeak: cpuPeak, gpuPeak: gpuPeak, learned: learned,
                         filtered: filtered, correction: correction, fans: fans, rpms: rpms, lag: lag)
        let cpu = snapshot.primaryReadings?[.cpu], gpu = snapshot.primaryReadings?[.gpu]
        let trace = CoolingTrace(
            settings: settings,
            cpuMean: cpuMean, cpuPeak: cpuPeak, cpuHottestKey: snapshot.hottestKeys[.cpu],
            cpuPrimaryPeak: cpu?.peak, cpuPrimaryHottestKey: cpu?.hottestKey, cpuPrimaryCount: cpu?.count,
            gpuMean: gpuMean, gpuPeak: gpuPeak, gpuHottestKey: snapshot.hottestKeys[.gpu],
            gpuPrimaryPeak: gpu?.peak, gpuPrimaryHottestKey: gpu?.hottestKey, gpuPrimaryCount: gpu?.count,
            intervalSeconds: dt, filteredMean: filtered, trendLead: lead, baseDemand: base,
            storedCorrection: correction, appliedCorrection: applied, regularDemand: demand,
            sustainedPeak: sustainedPeak, peakFloor: peakFloor, fans: fanTraces, averageFloor: averageFloor
        )
        return Decision(baseline: baseline, rpms: rpms, trace: trace)
    }
}
