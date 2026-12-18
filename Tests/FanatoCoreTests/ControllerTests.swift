@testable import FanatoCore
import Foundation
import Testing

struct ControllerTests {
    private let settings = Settings(sensor: .cpu, target: 70)
    private let fans = [
        Fan(id: 1, rpm: 0, minimum: 1000, maximum: 5000),
        Fan(id: 0, rpm: 0, minimum: 0, maximum: 6000),
    ]

    private func sample(_ cpu: Double, gpu: Double = 35, feedback: [Double]? = nil) -> Snapshot {
        Snapshot(temperatures: [.cpu: cpu, .gpu: gpu], fans: fans.enumerated().map { index, fan in
            Fan(id: fan.id, rpm: feedback?[index] ?? fan.rpm, minimum: fan.minimum, maximum: fan.maximum)
        })
    }

    @Test func warmUpHoldAndCooldown() throws {
        var controller = Controller()
        _ = try controller.step(snapshot: sample(32), settings: settings, now: 0)
        let cold = try controller.step(snapshot: sample(32), settings: settings, now: 1)
        #expect(cold.rpms == [1000, 0])
        let rising = try controller.step(snapshot: sample(50), settings: settings, now: 2)
        #expect(rising.rpms == [1000, 0])
        var held = rising
        for time in stride(from: 4.0, through: 600, by: 2) {
            held = try controller.step(snapshot: sample(70, feedback: held.rpms), settings: settings, now: time)
            #expect((1000...1400).contains(held.rpms[0]))
            #expect((0...600).contains(held.rpms[1]))
        }
        #expect(held.rpms.map { $0.rounded() } == [1400, 600])
        #expect(held.baseline < 33)
        let cooling = try controller.step(snapshot: sample(30), settings: settings, now: 602)
        #expect(cooling.rpms == [1000, 0])
        var cooled = cooling
        for time in stride(from: 604.0, through: 680, by: 2) {
            cooled = try controller.step(snapshot: sample(30, feedback: cooled.rpms), settings: settings, now: time)
        }
        #expect(cooled.baseline < 32)
        #expect(cooled.rpms[0] < 1100)
    }

    @Test func steadyCurveScalesAcrossEachFansRange() throws {
        for (temperature, fraction) in [(42.0, 0.0), (65, 0), (67.5, 0.05), (70, 0.10),
                                        (75, 0.325), (80, 0.55), (85, 0.775), (90, 1), (100, 1)] {
            var controller = Controller()
            let result = try controller.step(snapshot: sample(temperature), settings: settings, now: 0)
            #expect(result.rpms == [1000 + 4000 * fraction, 6000 * fraction])
        }
    }

    @Test func maintainsTakeoverSpeedThenSettlesQuietly() throws {
        var controller = Controller()
        let speed = [4000.0, 5400.0]
        let cool = sample(45, feedback: speed)
        #expect(try controller.step(snapshot: cool, settings: settings, now: 0).rpms == speed)
        #expect(try controller.step(snapshot: cool, settings: settings, now: 2).rpms == [3280, 4320])
    }

    @Test func fasterCooldownRequiresSelectedMeanAndBothRawPeaksBelowThresholds() throws {
        let custom = Settings(sensor: .gpu, target: 65, fullSpeed: 80)
        var takeover = Controller()
        let initial = sample(66, gpu: 64, feedback: [5000, 6000])
        _ = try takeover.step(snapshot: initial, settings: custom, now: 0)
        for (gpu, cpuPeak, gpuPeak, rate) in [
            (64.9, 71.9, 71.9, 0.09),
            (65.0, 71.9, 71.9, 0.06),
            (65.1, 71.9, 71.9, 0.06),
            (64.9, 72.0, 71.9, 0.06),
            (64.9, 71.9, 72.0, 0.06),
            (64.9, 73.0, 71.9, 0.06),
        ] {
            var controller = takeover
            let reading = Snapshot(temperatures: [.cpu: 66, .gpu: gpu], fans: initial.fans,
                                   peaks: [.cpu: cpuPeak, .gpu: gpuPeak])
            let result = try controller.step(snapshot: reading, settings: custom, now: 1)
            #expect(result.rpms == [5000 - 4000 * rate, 6000 - 6000 * rate])
        }
    }

    @Test func cooldownAfterSpikeScalesWithElapsedTimeAndAllowsImmediateReheat() throws {
        var controller = Controller()
        let spike = try controller.step(snapshot: sample(80, gpu: 90), settings: settings, now: 0)
        #expect(spike.rpms == [5000, 6000])
        let first = try controller.step(snapshot: sample(50, feedback: spike.rpms), settings: settings, now: 0.5)
        #expect(try #require(first.trace).filteredMean > settings.target)
        #expect(first.rpms == [4820, 5730])
        let next = try controller.step(snapshot: sample(50, feedback: first.rpms), settings: settings, now: 6.5)
        #expect(next.rpms == [2660, 2490])
        let idle = try controller.step(snapshot: sample(50, feedback: next.rpms), settings: settings, now: 12.5)
        #expect(idle.rpms == [1000, 0])
        let hot = try controller.step(snapshot: sample(50, gpu: 90), settings: settings, now: 12.6)
        #expect(hot.rpms == spike.rpms)
        #expect(hot.trace?.fans.first?.reasons == [.fullPeak])
    }

    @Test func traceReportsIntegerTargetsWithoutRoundingControllerState() throws {
        var controller = Controller()
        let fan = Fan(id: 1, rpm: 1555.5, minimum: 1000.2, maximum: 5000.9)
        let cool = Snapshot(temperatures: [.cpu: 58, .gpu: 45], fans: [fan])
        let first = try controller.step(snapshot: cool, settings: settings, now: 0)
        let initial = try #require(first.trace?.fans.first)
        #expect(initial.id == 1 && initial.measuredRPM == fan.rpm)
        #expect(initial.minimumRPM == fan.minimum && initial.maximumRPM == fan.maximum)
        #expect(initial.previousRPM == nil && initial.requestedRPM == 1556)
        #expect(initial.reasons == [.takeoverHold])
        #expect(first.rpms == [1555.5])

        let lower = try controller.step(snapshot: cool, settings: settings, now: 1)
        let step = try #require(lower.trace?.fans.first)
        #expect(lower.rpms == [1555.5 - 0.09 * (5000.9 - 1000.2)])
        #expect(step.previousRPM == 1556 && step.requestedRPM == 1195)
        #expect(step.reasons == [.minimum, .fallLimited])
        let floor = try controller.step(snapshot: cool, settings: settings, now: 4)
        #expect(floor.trace?.fans.first?.requestedRPM == 1001)
        let hot = Snapshot(temperatures: cool.temperatures, fans: [fan], peaks: [.cpu: 59, .gpu: 91])
        let peak = try controller.step(snapshot: hot, settings: settings, now: 6)
        #expect(peak.trace?.fans.first?.requestedRPM == 5000)
        #expect(peak.trace?.fans.first?.reasons == [.fullPeak])
        #expect(peak.rpms == [fan.maximum])
    }

    @Test func traceAndOlderVersionFourRepliesAreCompatible() throws {
        struct OldDecision: Decodable { let baseline: Double; let rpms: [Double] }
        struct OldReply: Decodable { let decision: OldDecision?; let error: String? }
        var controller = Controller()
        let decision = try controller.step(snapshot: sample(70), settings: settings, now: 0)
        let reply = ControlReply(decision: decision, error: nil)
        let data = try JSONEncoder().encode(reply)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(ControlReply.self, from: data) == reply)
        let old = try decoder.decode(OldReply.self, from: data)
        #expect(old.decision?.baseline == decision.baseline && old.decision?.rpms == decision.rpms)
        #expect(old.error == nil)
        let legacy = Data(#"{"decision":{"baseline":39,"rpms":[1500,1600]}}"#.utf8)
        let legacyReply = try decoder.decode(ControlReply.self, from: legacy)
        #expect(legacyReply.decision == Decision(baseline: 39, rpms: [1500, 1600]))
        #expect(legacyReply.stopReason == nil)
        let future = Data(#""newReason""#.utf8)
        #expect(try decoder.decode(CoolingTrace.Reason.self, from: future) == .unknown)
    }

    @Test func incompatibleTraceDoesNotInvalidateAnOtherwiseValidDecision() throws {
        let decoder = JSONDecoder()
        for trace in [#"{"cpuMean":70}"#, #""future format""#, "null"] {
            let data = Data(#"{"decision":{"baseline":39,"rpms":[1500],"trace":\#(trace)}}"#.utf8)
            let reply = try decoder.decode(ControlReply.self, from: data)
            #expect(reply.decision == Decision(baseline: 39, rpms: [1500], trace: nil))
        }
        for invalid in [#"{"decision":{"rpms":[1500],"trace":{}}}"#,
                        #"{"decision":{"baseline":39,"trace":{}}}"#,
                        #"{"decision":{"baseline":39,"rpms":"1500","trace":{}}}"#] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(ControlReply.self, from: Data(invalid.utf8))
            }
        }
    }

    @Test(arguments: [1.0, 2.0, 4.0])
    func sustainedLoadAddsCoolingUntilItSettles(interval: Double) throws {
        var controller = Controller()
        var result = try controller.step(snapshot: sample(75), settings: settings, now: 0)
        #expect(result.rpms == [2300, 1950]) // 32.5% of each usable range
        for time in stride(from: interval, through: 60, by: interval) {
            result = try controller.step(snapshot: sample(75, feedback: result.rpms),
                                         settings: settings, now: time)
            // At 5 °C above target, add one percentage point per second up to 40.
            let demand = 0.325 + min(0.40, time * 0.01)
            #expect(result.rpms.map { $0.rounded() } == [1000 + 4000 * demand, 6000 * demand].map { $0.rounded() })
        }
        for time in stride(from: 62.0, through: 100, by: 2) {
            result = try controller.step(snapshot: sample(70, feedback: result.rpms),
                                         settings: settings, now: time)
        }
        #expect(result.rpms.map { $0.rounded() } == [1400, 600])
    }

    @Test func noCreepNearTargetAndHeadroomBelowFullSpeed() throws {
        for (temperature, fraction) in [(71.0, 0.145), (72, 0.29), (80, 0.91), (89, 0.991)] {
            var controller = Controller()
            var result = try controller.step(snapshot: sample(temperature), settings: settings, now: 0)
            for time in stride(from: 2.0, through: 120, by: 2) {
                result = try controller.step(snapshot: sample(temperature, feedback: result.rpms),
                                             settings: settings, now: time)
            }
            #expect(result.rpms[1].rounded() == (6000 * fraction).rounded())
        }
    }

    @Test func correctionResetsOnSensorSwitch() throws {
        var loaded = Controller()
        var result = try loaded.step(snapshot: sample(75), settings: settings, now: 0)
        for time in stride(from: 2.0, through: 24, by: 2) {
            result = try loaded.step(snapshot: sample(75, feedback: result.rpms),
                                     settings: settings, now: time)
        }
        #expect(result.rpms[0].rounded() == 3260)
        let gpu = Settings(sensor: .gpu, target: 70)
        let update = try loaded.step(snapshot: sample(75, gpu: 75, feedback: result.rpms),
                                     settings: gpu, now: 29)
        #expect(update.rpms == [2300, 1950])
    }

    @Test func tighterThresholdsNeverReduceSustainedCooling() throws {
        var controller = Controller()
        var result = try controller.step(snapshot: sample(80), settings: settings, now: 0)
        for time in stride(from: 2.0, through: 20, by: 2) {
            result = try controller.step(snapshot: sample(80, feedback: result.rpms),
                                         settings: settings, now: time)
        }
        #expect(result.rpms[0].rounded() == 4640)
        var adjusted = settings
        for time in stride(from: 22.0, through: 32, by: 2) {
            if time == 22 { adjusted.setFullSpeed(89) }
            if time == 28 { adjusted.setTarget(69) }
            let previous = result.rpms
            result = try controller.step(snapshot: sample(80, feedback: previous),
                                         settings: adjusted, now: time)
            #expect(result.rpms[0] >= previous[0])
        }
        adjusted.setTarget(85)
        for time in stride(from: 34.0, through: 50, by: 2) {
            result = try controller.step(snapshot: sample(80, feedback: result.rpms),
                                         settings: adjusted, now: time)
        }
        #expect(result.rpms == [1000, 0])
    }

    @Test(arguments: [true, false])
    func briefSpikeOrSliderMovePreservesSustainedCooling(spike: Bool) throws {
        var controller = Controller()
        var result = try controller.step(snapshot: sample(80), settings: settings, now: 0)
        for time in stride(from: 2.0, through: 20, by: 2) {
            result = try controller.step(snapshot: sample(80, feedback: result.rpms),
                                         settings: settings, now: time)
        }
        let settled = result.rpms[0]
        #expect(settled.rounded() == 4640)
        var temporary = settings
        if !spike { temporary.setFullSpeed(81) }
        result = try controller.step(snapshot: sample(spike ? 88 : 80, feedback: result.rpms),
                                     settings: temporary, now: 22)
        #expect(result.rpms[0] > settled)
        let trace = try #require(result.trace)
        #expect(trace.storedCorrection > trace.appliedCorrection)
        #expect(trace.regularDemand == trace.baseDemand + trace.appliedCorrection)
        #expect(trace.fans.allSatisfy { $0.reasons.contains(.sustained) })
        for time in stride(from: 24.0, through: 52, by: 2) {
            result = try controller.step(snapshot: sample(80, feedback: result.rpms),
                                         settings: settings, now: time)
            #expect(result.rpms[0] >= settled)
        }
        #expect(result.rpms[0].rounded() == settled.rounded())
    }

    @Test func hotterPeaksCannotReduceSustainedAirflow() throws {
        // With an 80 °C mean, 86.5 °C puts the peak floor just above the 55%
        // base. That floor must not prevent the mean from building toward 91%.
        for (peaks, fraction) in [([86.0], 0.91), ([86.5], 0.91), ([86.5, 87, 88, 89], 0.91),
                                  ([89.5], 0.9375), ([89.9], 0.9875), ([90], 1)] {
            var controller = Controller()
            var rpm = 0.0
            for poll in 0...20 {
                let reading = Snapshot(temperatures: [.cpu: 80, .gpu: 35],
                                       fans: [Fan(id: 0, rpm: rpm, minimum: 0, maximum: 6000)],
                                       peaks: [.cpu: peaks[poll % peaks.count], .gpu: 35])
                rpm = try controller.step(snapshot: reading, settings: settings, now: Double(poll * 2)).rpms[0]
                if poll >= 8 { #expect(rpm.rounded() == (6000 * fraction).rounded()) }
            }
        }
    }

    @Test(arguments: [90.0, 95.0])
    func fullSpeedOverrideDoesNotAccumulateExtraDemand(peak: Double) throws {
        var controller = Controller()
        let hot = Snapshot(temperatures: [.cpu: 75, .gpu: 65], fans: [
            Fan(id: 0, rpm: 5000, minimum: 1000, maximum: 5000)
        ], peaks: [.cpu: 75, .gpu: peak])
        for time in stride(from: 0.0, through: 60, by: 2) {
            #expect(try controller.step(snapshot: hot, settings: settings, now: time).rpms == [5000])
        }
        let warm = Snapshot(temperatures: hot.temperatures, fans: hot.fans)
        for time in stride(from: 62.0, through: 72, by: 2) {
            let result = try controller.step(snapshot: warm, settings: settings, now: time)
            if time == 72 { #expect(result.rpms[0].rounded() == 2780) }
        }
    }

    @Test func jitterLimitsRateByElapsedTime() throws {
        var controller = Controller()
        let near = try controller.step(snapshot: sample(70), settings: settings, now: 0)
        #expect(near.trace?.intervalSeconds == 0)
        #expect(near.trace?.fans.first?.reasons == [.nearTarget])
        let quick = try controller.step(snapshot: sample(82), settings: settings, now: 0.1)
        #expect(quick.rpms == [1480, 720])
        let trace = try #require(quick.trace)
        #expect(trace.intervalSeconds == 0.1 && trace.trendLead > 0)
        #expect(trace.filteredMean > 70 && trace.filteredMean < 82)
        #expect(trace.fans.map(\.id) == [1, 0])
        #expect(trace.fans.map(\.requestedRPM) == [1480, 720])
        #expect(trace.fans.allSatisfy { $0.reasons == [.aboveTarget, .rising, .riseLimited] })
        let slow = try controller.step(snapshot: sample(82), settings: settings, now: 3.4)
        #expect(slow.rpms[0] > 3300 && slow.rpms[0] < 3560)
    }

    @Test func rejectsMissingOrUnsafeTelemetry() {
        var controller = Controller()
        for snapshot in [
            sample(.nan), sample(0), sample(40, gpu: .infinity),
            Snapshot(temperatures: [.cpu: 50], fans: fans),
            Snapshot(temperatures: [.gpu: 50], fans: fans),
            Snapshot(temperatures: sample(32).temperatures, fans: []),
            Snapshot(temperatures: sample(32).temperatures, fans: [fans[0], fans[0]]),
        ] {
            #expect(throws: (any Error).self) {
                try controller.step(snapshot: snapshot, settings: settings, now: 0)
            }
        }
    }

    @Test func invalidFanData() {
        for fan in [
            Fan(id: 0, rpm: .nan, minimum: 0, maximum: 5000),
            Fan(id: 0, rpm: -1, minimum: 0, maximum: 5000),
            Fan(id: 0, rpm: 10, minimum: -1, maximum: 5000),
            Fan(id: 0, rpm: 10, minimum: 1000, maximum: 1000),
            Fan(id: 0, rpm: 10, minimum: 0, maximum: .infinity),
        ] {
            var controller = Controller()
            let snapshot = Snapshot(temperatures: sample(32).temperatures, fans: [fan])
            #expect(throws: (any Error).self) {
                try controller.step(snapshot: snapshot, settings: settings, now: 0)
            }
        }
    }

    @Test func rejectsBadTargetsAndClock() throws {
        for target in [44.99, 85.01, Double.nan, .infinity] {
            var controller = Controller()
            #expect(throws: (any Error).self) {
                try controller.step(snapshot: sample(40), settings: Settings(sensor: .gpu, target: target), now: 0)
            }
        }
        for fullSpeed in [49.99, 74.99, 100.01, Double.nan, .infinity] {
            var controller = Controller()
            let bad = Settings(sensor: .cpu, target: 70, fullSpeed: fullSpeed)
            #expect(throws: ControlError.invalidInput) {
                try controller.step(snapshot: sample(40), settings: bad, now: 0)
            }
        }
        for time in [0, 1, 8, Double.nan, .infinity] {
            var controller = Controller()
            _ = try controller.step(snapshot: sample(40), settings: settings, now: 1)
            #expect(throws: (any Error).self) {
                try controller.step(snapshot: sample(40), settings: settings, now: time)
            }
        }
    }

    @Test func stalledFanAfterSpinUp() throws {
        var controller = Controller()
        for time in stride(from: 0.0, through: 8, by: 2) {
            _ = try controller.step(snapshot: sample(80, feedback: [5000, 0]), settings: settings, now: time)
        }
        #expect(throws: (any Error).self) {
            try controller.step(snapshot: sample(80, feedback: [5000, 0]), settings: settings, now: 10)
        }
    }

    @Test func sensorSwitchDiscardsTemperatureHistoryButKeepsSlewLimit() throws {
        var controller = Controller()
        let snapshot = sample(26, gpu: 80)
        let cold = try controller.step(snapshot: snapshot, settings: settings, now: 0)
        let gpu = Settings(sensor: .gpu, target: 70)
        let switched = try controller.step(snapshot: snapshot, settings: gpu, now: 2)
        #expect(cold.baseline == 26)
        #expect(switched.baseline == 40)
        #expect(switched.rpms == [2600, 2400])
    }

    @Test func hottestGroupOverridesSelectedGroup() throws {
        var controller = Controller()
        let hot = try controller.step(snapshot: sample(30, gpu: 90), settings: settings, now: 0)
        #expect(hot.rpms == [5000, 6000])
    }

    @Test func averageDrivesCurveWhilePeakProtectsBothGroups() throws {
        let averaged = Snapshot(temperatures: [.cpu: 70, .gpu: 32], fans: fans, peaks: [.cpu: 81, .gpu: 65])
        var cpu = Controller(), gpu = Controller()
        let cpuResult = try cpu.step(snapshot: averaged, settings: settings, now: 0)
        #expect(cpuResult.rpms == [1400, 600])
        let gpuSettings = Settings(sensor: .gpu, target: 70)
        let gpuResult = try gpu.step(snapshot: averaged, settings: gpuSettings, now: 0)
        #expect(gpuResult.baseline == 32)
        #expect(gpuResult.rpms == [1000, 0])

        let boost = Snapshot(temperatures: averaged.temperatures, fans: fans, peaks: [.cpu: 90, .gpu: 65])
        #expect(try gpu.step(snapshot: boost, settings: gpuSettings, now: 2).rpms == [5000, 6000])
        let spike = Snapshot(temperatures: averaged.temperatures, fans: fans, hottestKeys: [.gpu: "Tg04"],
                             peaks: [.cpu: 71, .gpu: 90])
        #expect(spike.peakCoolingReason(fullSpeed: 90)?.contains("GPU (Tg04) at 90.0") == true)
        #expect(spike.peakCoolingReason(fullSpeed: 95) == nil)
        #expect(try cpu.step(snapshot: spike, settings: settings, now: 4).rpms == [5000, 6000])
    }

    @Test func peakBlocksLearning() throws {
        var controller = Controller()
        let warm = Snapshot(temperatures: [.cpu: 46, .gpu: 35], fans: fans, peaks: [.cpu: 51, .gpu: 35])
        _ = try controller.step(snapshot: warm, settings: settings, now: 0)
        #expect(try controller.step(snapshot: warm, settings: settings, now: 2).baseline == 40)

        #expect(warm.peakCoolingReason(fullSpeed: 90) == nil)
    }

    @Test func untrustworthyPeaksFailClosed() {
        var controller = Controller()
        for peaks: [Sensor: Double] in [[.cpu: 51], [.cpu: 51, .gpu: .nan], [.cpu: 30, .gpu: 45]] {
            let snapshot = Snapshot(temperatures: [.cpu: 46, .gpu: 35], fans: fans, peaks: peaks)
            #expect(MenuState.blocker(snapshot, hot: false) != nil)
            #expect(throws: ControlError.invalidInput) {
                try controller.step(snapshot: snapshot, settings: settings, now: 0)
            }
        }
    }

    private func hotspot(_ peak: Double, group: Sensor = .cpu, primary: Double = 77.84,
                         feedback: [Double]? = nil) -> Snapshot {
        let cpu = group == .cpu
        var reading = Snapshot(temperatures: [.cpu: 69, .gpu: 55], fans: sample(69, feedback: feedback).fans,
                               hottestKeys: [.cpu: cpu ? "Tp0g" : "Tp0f", .gpu: cpu ? "Tg0X" : "Tg0W"],
                               peaks: [.cpu: cpu ? peak : 74, .gpu: cpu ? 62 : peak])
        reading.primaryReadings = [
            .cpu: .init(count: 17, peak: cpu ? primary : 74, hottestKey: "Tp0f"),
            .gpu: .init(count: 8, peak: cpu ? 62 : primary, hottestKey: "Tg0X"),
        ]
        return reading
    }

    @Test func briefCompanionSpikeDoesNotSurgeOnTheWayDown() throws {
        let custom = Settings(sensor: .cpu, target: 68, fullSpeed: 90)
        var controller = Controller()
        var result = try controller.step(snapshot: hotspot(80), settings: custom, now: 0)
        // Mac14,6 Tp0g sequence. The first crossing bypasses the rise limit,
        // then the falling peak holds that floor for at most one more poll.
        for (time, peak, fraction) in [(0.1, 90.47, 0.4564), (2.1, 87.96, 0.4564), (4.1, 83.58, 0.3364)] {
            result = try controller.step(snapshot: hotspot(peak, feedback: result.rpms), settings: custom, now: time)
            let trace = try #require(result.trace)
            #expect(abs(result.rpms[0] - (1000 + 4000 * fraction)) < 0.001)
            #expect(abs(result.rpms[1] - 6000 * fraction) < 0.001)
            #expect(abs(trace.regularDemand - (0.10 + 0.90 / 22)) < 0.0001)
            if time == 0.1 {
                #expect(trace.cpuPrimaryPeak == 77.84 && trace.cpuPeak == 90.47)
                #expect(trace.sustainedPeak == 80)
                #expect(trace.fans.allSatisfy { $0.reasons == [.secondaryPeak] })
            } else if time == 2.1 {
                #expect(trace.sustainedPeak == 87.96)
                #expect(abs(trace.peakFloor - fraction) < 0.0001)
            } else {
                #expect(trace.fans.allSatisfy { $0.reasons.contains(.fallLimited) })
            }
        }
    }

    @Test(arguments: Sensor.allCases, Sensor.allCases)
    func anySecondHotGroupRequestsMaximum(first: Sensor, second: Sensor) throws {
        var controller = Controller()
        _ = try controller.step(snapshot: hotspot(80), settings: settings, now: 0)
        let spike = try controller.step(snapshot: hotspot(90, group: first), settings: settings, now: 1)
        #expect(spike.rpms == [2600, 2400])
        let switched = Settings(sensor: .gpu, target: 70)
        let next = try controller.step(snapshot: hotspot(90, group: second), settings: switched, now: 2)
        #expect(next.rpms == [5000, 6000])
        #expect(next.trace?.fans.first?.reasons == [.fullPeak])
    }

    @Test func secondaryPeakRespectsOtherCoolingFloors() throws {
        var controller = Controller()
        _ = try controller.step(snapshot: hotspot(80), settings: settings, now: 0)
        var primary = controller
        let hot = try primary.step(snapshot: hotspot(90, group: .gpu, primary: 89), settings: settings, now: 1)
        #expect(hot.rpms == [4500, 5250])
        var sustained = controller
        _ = try sustained.step(snapshot: hotspot(89), settings: settings, now: 1)
        #expect(try sustained.step(snapshot: hotspot(90), settings: settings, now: 2).rpms == hot.rpms)
        _ = try controller.step(snapshot: hotspot(90), settings: settings, now: 1)
        let next = try controller.step(snapshot: hotspot(89.5, primary: 89), settings: settings, now: 2)
        #expect(next.rpms == hot.rpms)
    }

    @Test func secondaryFloorNeverCapsRegularDemand() throws {
        var controller = Controller()
        var steady = Snapshot(temperatures: [.cpu: 80, .gpu: 55], fans: fans,
                              peaks: [.cpu: 81, .gpu: 62])
        steady.primaryReadings = hotspot(81, primary: 81).primaryReadings
        _ = try controller.step(snapshot: steady, settings: settings, now: 0)
        var spike = Snapshot(temperatures: steady.temperatures, fans: fans,
                             hottestKeys: [.cpu: "Tp0g"], peaks: [.cpu: 90, .gpu: 62])
        spike.primaryReadings = steady.primaryReadings
        let result = try controller.step(snapshot: spike, settings: settings, now: 2)
        let trace = try #require(result.trace)
        #expect(trace.peakFloor == 0.40)
        #expect(trace.regularDemand > 0.55)
        #expect(result.rpms[1] == trace.regularDemand * 6000)
        #expect(trace.fans.first?.reasons == [.aboveTarget, .sustained])
    }

    @Test func immediateMaximumOnTakeoverTighterSliderOrUncertainPrimaryData() throws {
        let spike = hotspot(90)
        var controller = Controller()
        #expect(try controller.step(snapshot: spike, settings: settings, now: 0).rpms == [5000, 6000])
        controller = Controller()
        let high = Settings(sensor: .cpu, target: 70, fullSpeed: 92)
        _ = try controller.step(snapshot: hotspot(80), settings: high, now: 0)
        #expect(try controller.step(snapshot: spike, settings: settings, now: 1).rpms == [5000, 6000])

        for invalid: Snapshot.PrimaryReadings? in [
            nil, .init(count: 0, peak: 62, hottestKey: "Tg0X"),
            .init(count: 8, peak: 54, hottestKey: "Tg0X"),
            .init(count: 8, peak: 63, hottestKey: "Tg0X"),
            .init(count: 8, peak: 60, hottestKey: "Tg0X"),
            .init(count: 8, peak: .nan, hottestKey: "Tg0X"),
        ] {
            var reading = spike
            reading.primaryReadings?[.gpu] = invalid
            controller = Controller()
            _ = try controller.step(snapshot: hotspot(80), settings: settings, now: 0)
            #expect(try controller.step(snapshot: reading, settings: settings, now: 1).rpms == [5000, 6000])
        }
    }

    @Test func secondaryPeakRequiresAnIdentifiableProbe() throws {
        let spike = hotspot(90)
        for keys: [Sensor: String] in [[.gpu: "Tg0X"], [.gpu: "Tg0X", .cpu: ""]] {
            var reading = Snapshot(temperatures: spike.temperatures, fans: fans,
                                   hottestKeys: keys, peaks: spike.peaks)
            reading.primaryReadings = spike.primaryReadings
            var controller = Controller()
            _ = try controller.step(snapshot: hotspot(80), settings: settings, now: 0)
            #expect(try controller.step(snapshot: reading, settings: settings, now: 1).rpms == [5000, 6000])
        }
    }

    @Test(arguments: [85.0, 90, 93, 95, 100])
    func secondaryPeakEmergencyBoundary(full: Double) throws {
        let custom = Settings(sensor: .cpu, target: 70, fullSpeed: full)
        var controller = Controller()
        _ = try controller.step(snapshot: hotspot(80), settings: custom, now: 0)
        let limit = max(full, min(full + 5, 95))
        var below = controller
        let warm = try below.step(snapshot: hotspot(limit - 0.5), settings: custom, now: 1)
        #expect(warm.rpms[0] < 5000)
        for reading in [hotspot(limit), hotspot(full, primary: full), hotspot(full, group: .gpu, primary: full)] {
            var copy = controller
            #expect(try copy.step(snapshot: reading, settings: custom, now: 1).rpms == [5000, 6000])
        }
    }

    @Test func subThresholdPeaksNeedTwoReadingsButUnclassifiedFullSpeedIsImmediate() throws {
        func load(_ peak: Double) -> Snapshot {
            Snapshot(temperatures: [.cpu: 66, .gpu: 40], fans: fans, peaks: [.cpu: peak, .gpu: 40])
        }
        var controller = Controller()
        let quiet = try controller.step(snapshot: load(77), settings: settings, now: 0)
        let single = try controller.step(snapshot: load(89), settings: settings, now: 1)
        #expect(single.rpms == quiet.rpms)
        let cooled = try controller.step(snapshot: load(77), settings: settings, now: 2)
        #expect(cooled.rpms == quiet.rpms)
        var spike = controller
        #expect(try spike.step(snapshot: load(90), settings: settings, now: 3).rpms == [5000, 6000])
        #expect(try controller.step(snapshot: load(86), settings: settings, now: 3).rpms == quiet.rpms)
        let ramp = try controller.step(snapshot: load(89), settings: settings, now: 4)
        #expect(ramp.rpms == [3000, 3000])
        #expect(ramp.trace?.sustainedPeak == 86)
        #expect(ramp.trace?.peakFloor == 0.5)
        #expect(ramp.trace?.fans.first?.reasons == [.peakRamp])
        #expect(try controller.step(snapshot: load(89), settings: settings, now: 5).rpms == [4500, 5250])
        // The first sample on a hot launch should already protect the other group.
        var first = Controller()
        #expect(try first.step(snapshot: sample(30, gpu: 86), settings: settings, now: 0).rpms == [3000, 3000])
    }

    @Test(arguments: [75.0, 90, 100])
    func peakSpikesCoolImmediatelyThenReturnToTarget(fullSpeed: Double) throws {
        let custom = Settings(sensor: .cpu, target: 70, fullSpeed: fullSpeed)
        var controller = Controller()
        let quiet = try controller.step(snapshot: sample(70), settings: custom, now: 0)
        #expect(quiet.rpms == [1400, 600])
        let spike = Snapshot(temperatures: [.cpu: 70, .gpu: 35], fans: fans,
                             peaks: [.cpu: fullSpeed, .gpu: 35])
        var result = try controller.step(snapshot: spike, settings: custom, now: 0.1)
        #expect(result.rpms == [5000, 6000])
        for tick in 1...8 {
            result = try controller.step(snapshot: sample(70, feedback: result.rpms),
                                         settings: custom, now: 0.1 + Double(tick * 2))
            if tick == 1 { #expect(result.rpms == [4520, 5280]) }
        }
        #expect(result.rpms == quiet.rpms)
    }

    @Test func changingFullSpeedAppliesOnTheNextPoll() throws {
        var controller = Controller()
        let cool = sample(45, gpu: 90)
        let high = Settings(sensor: .cpu, target: 70, fullSpeed: 100)
        #expect(try controller.step(snapshot: cool, settings: high, now: 0).rpms == [1000, 0])
        #expect(try controller.step(snapshot: cool, settings: settings, now: 1).rpms == [5000, 6000])
    }

    @Test func recordedCPUPeaksMaintainMaximumCoolingForBothSensorSelections() throws {
        // Paired group maxima from five read-only host sweeps, two seconds apart.
        let peaks = [(103.35, 77.57), (98.32, 75.33), (90.68, 72.89), (93.83, 71.88), (106.24, 76.18)]
        for sensor in Sensor.allCases {
            let selection = Settings(sensor: sensor, target: 70)
            var controller = Controller()
            var feedback: [Double]?
            for (index, pair) in peaks.enumerated() {
                let snapshot = sample(pair.0, gpu: pair.1, feedback: feedback)
                let result = try controller.step(snapshot: snapshot, settings: selection, now: Double(index * 2))
                #expect(result.rpms == [5000, 6000])
                feedback = result.rpms
            }
            let cooled = try controller.step(snapshot: sample(50, feedback: feedback), settings: selection, now: 10)
            #expect(cooled.rpms == [4280, 4920])
        }
    }

    @Test func loneColdReadingDoesNotLowerLearnedBaseline() throws {
        for trace in [[15.0, 60, 60], [60, 60, 15, 60, 60]] {
            var controller = Controller()
            var feedback: [Double]?
            for (index, cpu) in trace.enumerated() {
                let snapshot = sample(cpu, feedback: feedback)
                let result = try controller.step(snapshot: snapshot, settings: settings, now: Double(index * 2))
                if index > 0 { #expect(result.baseline == 40) }
                feedback = result.rpms
            }
        }
    }

    @Test func lagTimerResetsAfterRecovery() throws {
        var controller = Controller()
        for time in stride(from: 0.0, through: 18, by: 2) {
            let feedback = time == 10 ? [5000.0, 6000.0] : [0.0, 6000.0]
            _ = try controller.step(snapshot: sample(82, feedback: feedback), settings: settings, now: time)
        }
    }

    @Test func changedFanTopologyFailsClosed() throws {
        var controller = Controller()
        _ = try controller.step(snapshot: sample(40), settings: settings, now: 0)
        let changed = Snapshot(temperatures: sample(40).temperatures, fans: [fans[1]])
        #expect(throws: ControlError.invalidInput) {
            try controller.step(snapshot: changed, settings: settings, now: 2)
        }
    }

    @Test func requestAndReplyRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let request = try decoder.decode(Settings.self, from: encoder.encode(settings))
        #expect(request == settings)
        let reply = ControlReply(decision: Decision(baseline: 32, rpms: [1200, 1300]), error: nil)
        let decoded = try decoder.decode(ControlReply.self, from: encoder.encode(reply))
        #expect(decoded == reply)
    }

    @Test func learnsWarmIdleButFreezesUnderLoad() throws {
        var controller = Controller()
        let idle = sample(46)
        var decision = try controller.step(snapshot: idle, settings: settings, now: 0)
        #expect(decision.baseline == 40)
        for time in stride(from: 2.0, through: 900, by: 2) {
            let snapshot = sample(46, feedback: decision.rpms)
            decision = try controller.step(snapshot: snapshot, settings: settings, now: time)
        }
        #expect(decision.baseline == 46)
        #expect(decision.rpms == [1000, 0])
        for time in stride(from: 902.0, through: 1800, by: 2) {
            let snapshot = sample(64, feedback: decision.rpms)
            decision = try controller.step(snapshot: snapshot, settings: settings, now: time)
        }
        #expect(decision.baseline == 46)
    }
}
