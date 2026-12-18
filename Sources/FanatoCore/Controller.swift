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
    // Only a complete pair of consistent primary readings can establish
    // that the hottest probe is outside the averages. On generic hardware
    // every probe is primary, so this maximum equals the overall peak.
    fileprivate var primaryPeak: Double? {
        var hottest = 0.0
        for sensor in Sensor.allCases {
            guard let primary = primaryReadings?[sensor], primary.count > 0,
                  !primary.hottestKey.isEmpty, let mean = temperatures[sensor], let peak = peaks[sensor],
                  primary.peak >= mean, primary.peak <= peak else { return nil }
            if primary.peak < peak {
                guard let key = hottestKeys[sensor], !key.isEmpty, key != primary.hottestKey else { return nil }
            }
            hottest = max(hottest, primary.peak)
        }
        return hottest
    }

    public func peakCoolingReason(fullSpeed: Double) -> String? {
        guard let value = peaks.values.max(), value >= fullSpeed,
              let sensor = Sensor.allCases.first(where: { peaks[$0] == value }) else { return nil }
        let key = hottestKeys[sensor].map { " (\($0))" } ?? ""
        let reading = String(format: "%.1f", value)
        return "\(sensor.rawValue.uppercased())\(key) at \(reading) °C. Maximum cooling."
    }
}

/// Keep one instance per uninterrupted control session. Discard it on any failure.
public struct Controller: Sendable {
    private struct State: Sendable {
        let time: TimeInterval
        let sensor: Sensor
        let raw: Double
        let hottest: Double
        let fullSpeed: Double
        let secondaryFloor: Double?
        let learned: Double
        let filtered: Double
        let correction: Double
        let fans: [Fan]
        let rpms: [Double]
        let lag: [TimeInterval]
    }

    private var previous: State?

    public init() {}

    private func peakDemand(snapshot: Snapshot, hottest: Double, sustainedPeak: Double,
                            settings: Settings) -> Double {
        let full = settings.fullSpeed
        func ramp(_ temperature: Double) -> Double {
            max(0, 1 + (temperature - full) / min(8, full - settings.target))
        }

        if hottest < full {
            let normal = ramp(sustainedPeak)
            // A retreating secondary spike must not trigger a larger command
            // one poll late. Restore the usual ramp after this one interval.
            guard let previous, let floor = previous.secondaryFloor,
                  full >= previous.fullSpeed, let primary = snapshot.primaryPeak else { return normal }
            return min(normal, max(floor, ramp(primary)))
        }

        // Permit one intermediate step only for an isolated secondary peak.
        // The two-poll check spans both groups and survives sensor changes.
        let immediate = min(full + 5, 95)
        guard let previous, full >= previous.fullSpeed, sustainedPeak < full,
              hottest < immediate, let primary = snapshot.primaryPeak, primary < full else { return 1 }
        // From 40% at the threshold to 100% at the immediate override.
        // At settings ≥ 95 °C the guard already returned maximum cooling.
        let response = 0.40 + 0.60 * (hottest - full) / (immediate - full)
        return max(response, ramp(sustainedPeak), ramp(primary))
    }

    // Only integrate sustained load. Use the lower of the raw and smoothed
    // means so the correction drops promptly when the load ends.
    private func loadCorrection(settings: Settings, raw: Double, filtered: Double,
                                headroom: Double, peakFloor: Double, dt: Double) -> Double {
        // Re-clamp to any new thresholds rather than dropping airflow when
        // the user moves a slider under load.
        guard let previous, previous.sensor == settings.sensor else { return 0 }
        let excess = min(raw, filtered) - settings.target - 1
        guard excess > 0 else { return 0 }
        // A spike can temporarily reduce headroom. Pause accumulation at
        // that limit but preserve prior correction until the load eases.
        let limit = min(0.40, 0.10 * excess)
        let retained = min(limit, previous.correction)
        guard peakFloor < 1, retained < headroom else { return retained }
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
              let hottest = snapshot.peaks.values.max(),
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
        // Keep the raw two-poll minimum visible even when a peak overrides it.
        let sustainedPeak = min(hottest, previous?.hottest ?? hottest)
        let peakFloor = peakDemand(snapshot: snapshot, hottest: hottest, sustainedPeak: sustainedPeak,
                                   settings: settings)
        let secondaryFloor = hottest >= settings.fullSpeed && peakFloor < 1 ? peakFloor : nil
        let headroom = 0.80 * (1 - base)
        let correction = loadCorrection(settings: settings, raw: raw, filtered: filtered,
                                        headroom: headroom, peakFloor: peakFloor, dt: dt)
        let applied = min(correction, headroom)
        let demand = base + applied
        // Ease off faster after a burst only when the current mean is below
        // target and every probe is more than 8 °C from full speed.
        let fallRate = raw < settings.target && hottest < settings.fullSpeed - 8 ? 0.09 : 0.06

        var rpms: [Double] = []
        var fanTraces: [CoolingTrace.FanTrace] = []
        var lag = Array(repeating: 0.0, count: fans.count)
        for (index, fan) in fans.enumerated() {
            let span = fan.maximum - fan.minimum
            let regular = fan.minimum + demand * span
            var rpm = regular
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
                // Rise faster than we retreat. Scale both limits by elapsed seconds.
                rpm = min(commanded + span * 0.20 * dt, max(commanded - span * fallRate * dt, rpm))
            } else {
                // Avoid an abrupt drop when taking over from automatic cooling.
                rpm = max(fan.rpm, rpm)
            }
            // Either group's raw peak can bypass the normal upward rate limit.
            let minimum = fan.minimum + peakFloor * span
            let requested = min(fan.maximum, max(minimum, rpm))
            rpms.append(requested)

            // Attribute the final command to the overriding rule, or to the
            // curve components and any rate limit applied to their result.
            var reasons: [CoolingTrace.Reason]
            if peakFloor == 1 {
                reasons = [.fullPeak]
            } else if minimum > rpm {
                reasons = [secondaryFloor == nil ? .peakRamp : .secondaryPeak]
            } else if previous == nil && rpm > regular {
                reasons = [.takeoverHold]
            } else {
                reasons = [base == 0 ? .minimum : (excess <= 0 ? .nearTarget : .aboveTarget)]
                if lead > 0 { reasons.append(.rising) }
                if applied > 0 { reasons.append(.sustained) }
                if rpm < regular { reasons.append(.riseLimited) }
                if rpm > regular { reasons.append(.fallLimited) }
            }
            // Match the helper's integer SMC targets, preserving the fractional
            // command in controller state for subsequent rate calculations.
            func targetRPM(_ value: Double) -> Int {
                Int(min(fan.maximum.rounded(.down), max(fan.minimum.rounded(.up), value.rounded())))
            }
            fanTraces.append(.init(id: fan.id, minimumRPM: fan.minimum, maximumRPM: fan.maximum,
                                   measuredRPM: fan.rpm, previousRPM: previous.map { targetRPM($0.rpms[index]) },
                                   requestedRPM: targetRPM(requested), reasons: reasons))
        }
        previous = State(time: now, sensor: settings.sensor, raw: raw, hottest: hottest,
                         fullSpeed: settings.fullSpeed, secondaryFloor: secondaryFloor, learned: learned,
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
            sustainedPeak: sustainedPeak, peakFloor: peakFloor, fans: fanTraces
        )
        return Decision(baseline: baseline, rpms: rpms, trace: trace)
    }
}
