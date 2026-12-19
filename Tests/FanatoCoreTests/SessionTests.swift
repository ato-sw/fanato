import Foundation
import Testing
@testable import FanatoCore

private final class Fake: SessionHardware {
    var now = 0.0
    var hot = false
    var gpu = 51.0
    var gpuPeak: Double?
    var rpm = 2200.0
    var restores = 0
    var writes = 0
    var applied: [Double]?
    var failRestore = false
    var failWrite = false
    var delay = 0.0
    var duringSnapshot: (() -> Void)?
    var duringRestore: (() -> Void)?
    var beforeWrite: (() -> Void)?
    var request: Data { Data(#"{"version":7,"settings":{"sensor":"cpu","target":70,"fullSpeed":90}}"#.utf8) }
    func snapshot() throws -> Snapshot {
        now += delay
        duringSnapshot?()
        return Snapshot(temperatures: [.cpu: 54, .gpu: gpu],
                        fans: [Fan(id: 0, rpm: rpm, minimum: 1200, maximum: 5300)],
                        peaks: [.cpu: 62, .gpu: gpuPeak ?? gpu])
    }
    func apply(_ rpms: [Double], whileSafe: () -> Bool) throws {
        beforeWrite?()
        guard whileSafe() else { throw ControlError.staleSample }
        try apply(rpms)
    }
    func apply(_ rpms: [Double]) throws {
        writes += 1
        if failWrite { throw ControlError.invalidInput }
        applied = rpms
    }
    func restore() throws {
        restores += 1
        duringRestore?()
        if failRestore { throw ControlError.invalidInput }
        applied = nil
    }
    func session() -> Session {
        Session(open: { self }, now: { self.now }, safe: { !self.hot })
    }
}

struct SessionTests {
    @Test func regularRenewalsKeepOneSessionAliveForADay() {
        let hw = Fake(), session = hw.session(), client = session.connect()
        let request = hw.request
        let day = 24 * 60 * 60
        for second in stride(from: 0, through: day, by: 2) {
            hw.now = Double(second)
            session.tick()
            let reply = session.update(client, request)
            guard reply.decision != nil, reply.error == nil, reply.stopReason == nil else {
                Issue.record("Cooling stopped after \(second) seconds with \(String(describing: reply))")
                return
            }
        }
        #expect(hw.writes == day / 2 + 1)
        #expect(hw.restores == 1) // Initial recovery only.
        hw.now += 6
        session.tick()
        #expect(hw.restores == 2 && hw.applied == nil)
        #expect(session.stop(client) == Session.watchdogMessage)
    }

    @Test func recordsOneStartAndOneStopAcrossChangingPeaks() {
        let hw = Fake()
        var events: [Session.Event] = []
        let session = Session(open: { hw }, now: { hw.now }, safe: { true }, event: { events.append($0) })
        let client = session.connect()
        for _ in 0..<3 {
            #expect(session.update(client, hw.request).decision != nil)
            hw.now += 2
        }
        hw.gpuPeak = 91.25
        let result = session.update(client, hw.request)
        #expect(result.decision?.rpms == [1200])
        #expect(result.decision?.trace?.gpuPeak == 91.25)
        #expect(result.decision?.trace?.fans.first?.measuredRPM == hw.rpm)
        #expect(result.stopReason == nil)
        #expect(hw.writes == 4)
        #expect(session.stop(client) == nil)
        session.disconnect(client)
        #expect(events == [
            .started(cpuMean: 54, cpuPeak: 62, gpuMean: 51, gpuPeak: 51),
            .stopped(.clientStop)
        ])
    }

    @Test(arguments: [Session.StopReason.watchdog, .thermalPressure, .suspended, .disconnect,
                      .clientStop, .incompatible, .invalidInput, .recovery])
    func recordsSingleStopReason(reason: Session.StopReason) {
        let hw = Fake()
        var events: [Session.Event] = []
        let session = Session(open: { hw }, now: { hw.now }, safe: { !hw.hot }, event: { events.append($0) })
        let client = session.connect()
        if reason == .incompatible || reason == .invalidInput {
            hw.failWrite = reason == .invalidInput
            let reply = session.update(client, hw.failWrite ? hw.request : Data())
            #expect(reply.error != nil)
            #expect(reply.stopReason == reason.rawValue)
            #expect(reply.decision == nil)
            #expect(events == [.stopped(reason)])
        } else {
            #expect(session.update(client, hw.request).decision != nil)
            switch reason {
            case .watchdog: hw.now = 6
            case .thermalPressure: hw.hot = true
            case .suspended: _ = session.suspend()
            case .disconnect: session.disconnect(client)
            case .clientStop: _ = session.stop(client)
            case .recovery: hw.failRestore = true
            default: break
            }
            session.tick()
            _ = session.stop(client)
            #expect(events.count == 2)
        }
        session.disconnect(client)
        #expect(events.last == .stopped(reason))
    }

    @Test func rejectUnknownAndLegacySettingsBeforeReadingHardware() throws {
        let settings = Settings(sensor: .cpu, target: 70)
        let encoder = JSONEncoder()
        for request in [
            try encoder.encode(settings),
            try encoder.encode(CoolingRequest(version: 1, settings: settings)),
            try encoder.encode(CoolingRequest(version: 2, settings: settings)),
            try encoder.encode(CoolingRequest(version: 3, settings: settings)),
            try encoder.encode(CoolingRequest(version: 4, settings: settings)),
            try encoder.encode(CoolingRequest(version: 5, settings: settings)),
            try encoder.encode(CoolingRequest(version: 6, settings: settings)),
            try encoder.encode(CoolingRequest(version: 8, settings: settings)),
            try encoder.encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 70, fullSpeed: 74))),
            try encoder.encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 70, fullSpeed: 101))),
            Data(#"{"version":3,"settings":{"sensor":"cpu","target":70}}"#.utf8),
            Data(#"{"version":4,"settings":{"sensor":"cpu","target":70}}"#.utf8),
            Data(#"{"version":5,"settings":{"sensor":"cpu","target":70}}"#.utf8),
            Data(#"{"version":6,"settings":{"sensor":"cpu","target":70}}"#.utf8),
            Data(#"{"version":7,"settings":{"sensor":"cpu","target":70}}"#.utf8),
            Data(#"{"settings":{"sensor":"cpu","target":70}}"#.utf8)
        ] {
            let hw = Fake(), session = hw.session()
            var sampled = false
            hw.duringSnapshot = { sampled = true }
            let reply = session.update(session.connect(), request)
            #expect(reply.error != nil)
            #expect(!sampled)
            #expect(hw.writes == 0)
        }
    }

    @Test func fullSpeedRequestsCannotUseLegacyHelpers() throws {
        let settings = Settings(sensor: .cpu, target: 70)
        let payload = try JSONEncoder().encode(CoolingRequest(settings: settings))
        // Older helpers ignore unknown fields, so the version must change.
        struct OldSettings: Decodable { let sensor: Sensor; let target: Double }
        struct OldRequest: Decodable { let version: Int; let settings: OldSettings }
        let old = try JSONDecoder().decode(OldRequest.self, from: payload)
        #expect(old.version == 7)
        #expect(old.settings.sensor == settings.sensor)
        #expect(old.settings.target == settings.target)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(OldSettings.self, from: payload) }
    }

    @Test func averageAndLegacyTraceReasonsSurviveDecoding() throws {
        let payload = Data(#"["fullAverage","averageRamp","secondaryPeak"]"#.utf8)
        let reasons = try JSONDecoder().decode([CoolingTrace.Reason].self, from: payload)
        #expect(reasons.map(\.rawValue) == ["fullAverage", "averageRamp", "secondaryPeak"])
    }

    @Test(arguments: [true, false])
    func revokedDuringApplyCancelsWrite(expired: Bool) {
        let hw = Fake(), session = hw.session()
        hw.beforeWrite = { [unowned hw] in
            if expired { hw.now = 6 } else { hw.hot = true }
        }
        let reply = session.update(session.connect(), hw.request)
        #expect(reply.error == (expired ? Session.revokedMessage : Session.pressureMessage))
        #expect(reply.stopReason == (expired ? "watchdog" : "thermalPressure"))
        #expect(hw.writes == 0)
        #expect(hw.restores == 2)
    }

    @Test func successfulDelayedWritesFitWatchdog() {
        let hw = Fake(), session = hw.session(), client = session.connect()
        hw.beforeWrite = { [unowned hw] in hw.now += 2.4 }
        for _ in 0..<4 {
            #expect(session.update(client, hw.request).decision != nil)
            hw.now += 0.5
        }
        #expect(hw.writes == 4)
    }

    @Test func legacyReplyHasNoRecoveryHints() throws {
        let reply = try JSONDecoder().decode(ControlReply.self, from: Data(#"{"error":"old helper"}"#.utf8))
        #expect(reply.conflictingFan == nil)
        #expect(reply.stopReason == nil)
        let unknown = Data(#"{"error":"failed","stopReason":"some arbitrary error text"}"#.utf8)
        #expect(try JSONDecoder().decode(ControlReply.self, from: unknown).stopReason == nil)
    }

    @Test(arguments: [true, false], [true, false])
    func hotSampleCannotMaskRevocation(duringRestore: Bool, timeout: Bool) {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.now = 2
        hw.gpu = 90
        let revoke = { [unowned hw] in
            if timeout { hw.now = 6 } else { hw.hot = true }
        }
        if duringRestore {
            hw.gpu = .nan // Missing telemetry triggers a handoff.
            hw.duringRestore = revoke
        } else {
            hw.duringSnapshot = revoke
        }
        let reply = s.update(a, hw.request)
        let reason = timeout ? Session.revokedMessage : Session.pressureMessage
        #expect(reply.error == reason)
        #expect(hw.restores == 2)
        #expect(hw.writes == 1)
        hw.hot = false
        // A healthy read delayed past the deadline can recover. A missing
        // sensor that triggers a slow restore must never authorize a retry.
        #expect(s.stop(a) == (timeout && !duringRestore ? Session.watchdogMessage : reason))
    }

    @Test(arguments: [true, false], [true, false])
    func stopPreservesRevocationAfterPressureClears(timerFirst: Bool, timeout: Bool) {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        if timeout { hw.now = 6 } else { hw.hot = true }
        if timerFirst {
            s.tick()
            hw.hot = false
        }
        #expect(s.stop(a) == (timeout ? Session.watchdogMessage : Session.pressureMessage))
        #expect(hw.restores == 2)
        #expect(hw.writes == 1)
    }

    @Test func pressureWithFailedReleaseRequiresRecovery() {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.now = 2
        hw.gpu = 90
        hw.hot = true
        hw.failRestore = true
        let reply = s.update(a, hw.request)
        #expect(reply.error?.contains("recovery") == true)
        #expect(reply.stopReason == "recovery")
        #expect(reply.decision == nil)
    }

    @Test func exclusiveUntilDisconnect() {
        let hw = Fake(), s = hw.session()
        let a = s.connect(), b = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        s.disconnect(s.connect())
        #expect(s.update(b, hw.request).stopReason == "busy")
        s.disconnect(b)
        #expect(s.stop(b) == nil)
        #expect(hw.restores == 1)
        hw.now += 2
        #expect(s.update(a, hw.request).decision != nil)
        #expect(s.stop(a) == nil)
        #expect(hw.restores == 2)
        #expect(s.update(a, hw.request).error != nil)
        #expect(s.update(s.connect(), hw.request).decision != nil)
    }

    @Test func duplicateDisconnectDoesNotReleaseAgain() {
        let hw = Fake(), s = hw.session(), owner = s.connect()
        #expect(s.update(owner, hw.request).decision != nil)
        s.disconnect(owner)
        #expect(hw.restores == 2)
        #expect(hw.applied == nil)
        s.disconnect(owner)
        #expect(hw.restores == 2)

        let next = s.connect()
        #expect(s.update(next, hw.request).decision != nil)
        s.disconnect(owner)
        #expect(hw.restores == 2)
        #expect(hw.applied != nil)
    }

    @Test func failedDisconnectRestorationRetriesUntilSuccess() {
        let hw = Fake()
        var faults = 0
        var stops: [Session.StopReason] = []
        let s = Session(open: { hw }, now: { hw.now }, safe: { true },
                        fault: { _ in faults += 1 }, event: { event in
            if case .stopped(let reason) = event { stops.append(reason) }
        })
        let owner = s.connect()
        #expect(s.update(owner, hw.request).decision != nil)
        hw.failRestore = true
        s.disconnect(owner)
        #expect(hw.restores == 2)
        #expect(hw.applied != nil)
        #expect(faults == 1)
        s.tick()
        #expect(hw.restores == 3)
        #expect(hw.applied != nil)
        hw.failRestore = false
        s.tick()
        #expect(hw.restores == 4)
        #expect(hw.applied == nil)
        s.tick()
        #expect(hw.restores == 4)
        #expect(faults == 1)
        #expect(stops == [.recovery])
        #expect(s.update(s.connect(), hw.request).decision != nil)
    }

    @Test(arguments: [true, false])
    func expiredConnectionCannotRenew(timerFirst: Bool) {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.now = 6
        if timerFirst { s.tick() }
        let reply = s.update(a, hw.request)
        #expect(reply.error == Session.revokedMessage && reply.stopReason == "watchdog")
        #expect(reply.decision == nil && hw.applied == nil)
        #expect(s.stop(a) == Session.watchdogMessage)
        #expect(hw.restores == 2)
        #expect(hw.writes == 1)
    }

    @Test(arguments: [true, false], [true, false])
    func sleepPreventsWatchdogRetry(expiredBeforeSleep: Bool, wokeBeforeStop: Bool) {
        let hw = Fake(), session = hw.session(), client = session.connect()
        #expect(session.update(client, hw.request).decision != nil)
        if expiredBeforeSleep {
            hw.now = 6
            session.tick()
            #expect(session.update(client, hw.request).stopReason == "watchdog")
        }
        #expect(session.suspend())
        hw.now += 60
        if wokeBeforeStop { session.wake() }
        #expect(session.stop(client) == Session.revokedMessage)
        #expect(hw.applied == nil && hw.writes == 1)
    }

    @Test(arguments: ["noDecision", "sensor", "write", "pressure", "failedRestore", "otherOwner", "disconnect"])
    func watchdogCannotAuthorizeRetryAfterFault(_ cause: String) throws {
        let hw = Fake(), session = hw.session(), client = session.connect()
        if cause != "noDecision" {
            try #require(session.update(client, hw.request).decision != nil)
        }
        hw.now = 2
        switch cause {
        case "sensor", "write":
            if cause == "sensor" {
                hw.gpu = .nan
                hw.duringSnapshot = { [unowned hw] in hw.now = 6 }
            } else {
                hw.failWrite = true
                hw.duringRestore = { [unowned hw] in hw.now = 6 }
            }
            #expect(session.update(client, hw.request).decision == nil)
        default:
            hw.now = 6
            hw.failRestore = cause == "failedRestore"
            hw.hot = cause == "pressure"
            session.tick()
            hw.hot = false
            hw.failRestore = false
            session.tick()
            if cause == "otherOwner" {
                let other = session.connect()
                #expect(session.update(other, hw.request).decision != nil)
            }
            if cause == "disconnect" { session.disconnect(client) }
        }
        let message = try #require(session.stop(client))
        #expect(message != Session.watchdogMessage)
        #expect((hw.applied != nil) == (cause == "otherOwner"))
    }

    @Test func recoveryBlocksWritesAndRetries() {
        let hw = Fake()
        hw.failRestore = true
        let s = hw.session()
        #expect(hw.restores == 1)
        #expect(s.update(s.connect(), hw.request).error != nil)
        #expect(hw.writes == 0)
        hw.failRestore = false
        s.tick()
        let a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.failRestore = true
        #expect(s.stop(a) != nil)
        hw.failRestore = false
        s.tick()
        #expect(s.update(s.connect(), hw.request).decision != nil)
    }

    @Test func retryPreservesReleaseStateUntilRecoverySucceeds() {
        let hw = Fake()
        var opens = 0
        let s = Session(open: { opens += 1; return hw }, now: { hw.now }, safe: { true })
        let a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        let initial = opens
        hw.failRestore = true
        #expect(s.stop(a) != nil)
        s.tick()
        hw.failRestore = false
        s.tick()
        #expect(opens == initial)
        #expect(s.update(s.connect(), hw.request).decision != nil)
        #expect(opens == initial + 1)
    }

    @Test func faultsTerminateOwnership() {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.now = 2
        #expect(s.update(a, Data()).error != nil)
        #expect(hw.restores == 2)
        hw.failWrite = true
        #expect(s.update(s.connect(), hw.request).error != nil)
        #expect(hw.restores == 3)
        hw.failWrite = false
        let b = s.connect()
        #expect(s.update(b, hw.request).decision != nil)
        hw.hot = true
        s.tick()
        #expect(hw.restores == 4)
        hw.hot = false
        #expect(s.update(b, hw.request).error != nil)
    }

    @Test func sustainedPeaksRampUntilEmergencyThenPressureRevokesConnection() throws {
        let hw = Fake(), s = hw.session(), a = s.connect()
        for peak in [80.0, 96, 96, 100, 102] {
            hw.gpuPeak = peak
            let decision = try #require(s.update(a, hw.request).decision)
            let rpm = try #require(decision.rpms.first)
            if peak >= 100 {
                #expect(rpm == 5300)
                #expect(decision.trace?.fans.first?.reasons == [.fullPeak])
            } else if hw.now == 4 {
                #expect(rpm > 1200 && rpm < 5300)
                #expect(decision.trace?.fans.first?.reasons == [.peakRamp, .riseLimited])
            } else {
                #expect(rpm < 5300)
            }
            hw.rpm = rpm
            hw.now += 2
        }
        #expect(hw.restores == 1)
        hw.hot = true
        let reply = s.update(a, hw.request)
        #expect(reply.error == Session.pressureMessage)
        #expect(reply.decision == nil)
        #expect(s.stop(a) == Session.pressureMessage)
        #expect(hw.restores == 2)
        hw.hot = false
        #expect(s.update(a, hw.request).error != nil)
        #expect(hw.writes == 5)
    }

    @Test func canceledIdleSleepKeepsOwner() {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.now = 2
        s.wake()
        #expect(s.update(a, hw.request).decision != nil)
        #expect(hw.restores == 1)
    }

    @Test(arguments: [true, false])
    func suspendRetriesWithinDeadline(transient: Bool) {
        let hw = Fake(), s = hw.session(), a = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        hw.failRestore = true
        let confirmed = s.suspend(retryFor: 0.5) { seconds in
            hw.now += seconds
            if transient { hw.failRestore = false }
        }
        #expect(confirmed == transient)
        #expect(hw.now <= 0.5)
        #expect(hw.restores >= 3)
        #expect(s.update(s.connect(), hw.request).error != nil)
        hw.failRestore = false
        s.wake()
        #expect(s.update(a, hw.request).error != nil)
        #expect(s.update(s.connect(), hw.request).decision != nil)
    }

    @Test func repeatedRecoveryFaultReportedOncePerOutage() {
        let hw = Fake()
        hw.failRestore = true
        var faults = 0
        let s = Session(open: { hw }, now: { hw.now }, safe: { true }, fault: { _ in faults += 1 })
        s.tick()
        s.tick()
        #expect(faults == 1)
        hw.failRestore = false
        s.tick()
        #expect(s.update(s.connect(), hw.request).decision != nil)
        hw.failRestore = true
        #expect(!s.suspend())
        #expect(faults == 2)
    }

    @Test func sleepRevokesEvenQueuedRequests() {
        let hw = Fake(), s = hw.session(), a = s.connect(), b = s.connect()
        #expect(s.update(a, hw.request).decision != nil)
        #expect(s.suspend())
        #expect(s.stop(a) == Session.revokedMessage)
        #expect(hw.restores == 2)
        #expect(s.update(s.connect(), hw.request).error != nil)
        s.wake()
        #expect(s.update(a, hw.request).error != nil)
        #expect(s.update(b, hw.request).error != nil)
        hw.delay = 7
        #expect(s.update(s.connect(), hw.request).error != nil)
        #expect(hw.writes == 1)
    }
}
