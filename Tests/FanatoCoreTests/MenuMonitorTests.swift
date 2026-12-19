import Foundation
import Security
@testable import FanatoCore
import Testing
@testable import Fanato

@Test @MainActor func menuTemperatureFollowsSelectedAverageWithoutStartingControl() async {
    let model = Monitor(demo: true)
    #expect(model.statusTemperature == nil)
    model.showTemperature = true
    #expect(model.statusTemperature?.text == "62°")
    #expect(model.statusTemperature?.accessibilityLabel.contains("CPU average") == true)
    model.settings.sensor = .gpu
    #expect(model.statusTemperature?.text == "49°")
    let sample = Snapshot(temperatures: [.gpu: 99.6], fans: [], peaks: [.gpu: 105])
    await model.readSample { sample }
    #expect(model.statusTemperature?.text == "100°")
    #expect(model.statusTemperature?.accessibilityLabel == "Fanato, GPU average, 100 degrees Celsius")
    model.settings.sensor = .cpu
    #expect(model.statusTemperature?.text == "—")
    #expect(model.statusTemperature?.accessibilityLabel.contains("unavailable") == true)
    model.showTemperature = false
    #expect(model.statusTemperature == nil)
    #expect(!model.state.enabled)
}

@Test @MainActor func menuPersistsDisplayAndBothTemperaturesSeparatelyFromControl() throws {
    let name = "FanatoMenuTests." + UUID().uuidString
    let store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    let model = Monitor(demo: true, preferences: store)
    #expect(!model.showTemperature)
    #expect(model.settings.target == 70 && model.settings.fullSpeed == 90)
    model.start()
    model.settings.sensor = .gpu
    model.settings.setTarget(81)
    model.settings.setFullSpeed(99)
    model.showTemperature = true
    let restored = Monitor(demo: true, preferences: store)
    #expect(restored.statusTemperature?.text == "49°")
    #expect(restored.settings == Settings(sensor: .gpu, target: 81, fullSpeed: 99))
    #expect(!restored.state.enabled)
    restored.showTemperature = false
    #expect(!Monitor(demo: true, preferences: store).showTemperature)
}

@Test @MainActor func menuDemoWake() {
    let model = Monitor(demo: true)
    let initial = model.sample
    #expect(initial != nil)
    model.start()
    #expect(model.state.enabled)
    model.suspend()
    model.resume()
    #expect(!model.state.enabled)
    #expect(model.sample == initial)
}

@MainActor private final class FakeLink: NSObject, HelperLink, @preconcurrency FanatoXPC {
    var proxy: FanatoXPC? { self }
    var lost: (@Sendable () -> Void)?
    var reply: ((Data) -> Void)?
    var stopped: ((String?) -> Void)?
    var invalidated = false
    var updates = 0
    var request: Data?

    func activate(onLoss: @escaping @Sendable () -> Void) { lost = onLoss }
    func invalidate() { invalidated = true }
    func update(_ request: Data, withReply reply: @escaping (Data) -> Void) {
        self.request = request
        updates += 1
        self.reply = reply
    }
    func stop(withReply reply: @escaping (String?) -> Void) { stopped = reply }
}

@MainActor private func waitUntil(_ completed: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !completed(), ContinuousClock.now < deadline { await Task.yield() }
    #expect(completed())
}

@MainActor private struct RelaunchPreferences {
    private let name: String
    let store: UserDefaults
    var armed: Bool { store.bool(forKey: "resumeAdaptiveCooling") }

    init() throws {
        let name = "FanatoRelaunchTests." + UUID().uuidString
        self.name = name
        store = try #require(UserDefaults(suiteName: name))
    }

    func clear() { store.removePersistentDomain(forName: name) }

    func launch(_ link: FakeLink, timeout: Duration = .seconds(5),
                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) -> Monitor {
        Monitor(demo: true, helperTimeout: timeout, preferences: store, demoLink: { link }, now: now)
    }

    func arm() throws {
        let settings = Settings(sensor: .cpu, target: 68, fullSpeed: 90)
        store.set(try JSONEncoder().encode(settings), forKey: "settings")
        store.set(true, forKey: "resumeAdaptiveCooling")
    }
}

@Test @MainActor func signatureFailureBlocksCoolingAndRetryDoesNotResume() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    // A different team fails the Ato requirement. It isn't necessarily unsigned.
    var results: [SignatureCheck] = [.failed(.checkValidity, errSecCSReqFailed),
                                     .failed(.checkValidity, errSecCSUnsigned), .verified]
    let model = Monitor(demo: false, preferences: prefs.store, location: .applications,
                        checkSignature: { results.removeFirst() })
    let panel = DiagnosticsPanel(model: model)
    #expect(!model.signed && !model.resumePending && !prefs.armed)
    #expect(panel.report.contains("SecCodeCheckValidity · OSStatus -67050"))
    #expect(!panel.report.contains("unsigned"))
    #expect(panel.report.contains("Fanato \(model.updates.currentVersion) (\(model.updates.currentBuild))"))
    #expect(panel.report.contains("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"))
    #expect(!panel.report.contains(Bundle.main.bundlePath))
    await model.readSample { thermalSample(67) }
    model.start()
    #expect(!model.state.enabled)
    model.retryVerification()
    #expect(!model.signed)
    #expect(panel.report.contains("unsigned"))
    #expect(panel.report.contains("SecCodeCheckValidity · OSStatus -67062"))
    model.retryVerification()
    #expect(model.signed)
    #expect(panel.report.contains("Ato signature verified"))
    #expect(!panel.report.contains("OSStatus"))
    #expect(!model.state.enabled && !model.resumePending && !prefs.armed)
    model.retryVerification()
    #expect(results.isEmpty)
}

@Test @MainActor func signatureDiagnosticsKeepStagesAndSkipDemo() {
    #expect(SignatureCheck.failed(.copySelf, -1).report.contains("SecCodeCopySelf · OSStatus -1"))
    #expect(SignatureCheck.failed(.createRequirement, -2).report.contains("SecRequirementCreateWithString · OSStatus -2"))
    let demo = Monitor(demo: true, location: .readOnly, checkSignature: {
        Issue.record("Demo must not verify the running app")
        return .verified
    })
    demo.retryVerification()
    #expect(!demo.signed && demo.signature == .demo)
    #expect(!demo.location.needsInstallation)
}

@Test func appLocationDetectsReadOnlyVolumesAndTranslocation() {
    let drive = URL(fileURLWithPath: "/Volumes/Personal/Fanato.app")
    let temporary = URL(fileURLWithPath: "/private/var/folders/abc/AppTranslocation/\(UUID())/d/Fanato.app")
    #expect(AppLocation(bundle: drive, readOnly: true) == .readOnly)
    #expect(AppLocation(bundle: drive, readOnly: false) == .other)
    #expect(AppLocation(bundle: temporary, readOnly: false) == .translocated)
    #expect(AppLocation(bundle: temporary, readOnly: true) == .translocated)
    #expect(AppLocation(bundle: URL(fileURLWithPath: "/Applications/Fanato.app"), readOnly: false) == .applications)
    #expect(AppLocation(bundle: URL(fileURLWithPath: "/Users/somebody/Downloads/Fanato.app"), readOnly: false) == .other)
    #expect(AppLocation(bundle: URL(fileURLWithPath: "/Volumes/AppTranslocation/Fanato.app"), readOnly: false) == .other)
}

@Test func appLocationFallsBackToStatfsAndProtectsUnknownMountedVolumes() {
    let drive = URL(fileURLWithPath: "/Volumes/Personal/Fanato.app")
    let writable = AppLocation(bundle: drive, readOnly: nil) { _ in false }
    let readOnly = AppLocation(bundle: drive, readOnly: nil) { _ in true }
    let unknown = AppLocation(bundle: drive, readOnly: nil) { _ in nil }
    #expect(!writable.needsInstallation)
    #expect(readOnly == .readOnly)
    #expect(unknown == .unknownVolume && unknown.needsInstallation)
    #expect(AppLocation(bundle: URL(fileURLWithPath: "/Applications/Fanato.app"), readOnly: nil,
                        fallback: { _ in nil }) == .applications)
}

@Test @MainActor func temporaryAppLocationNeverRecommendsInstallingAnUnverifiedCopy() throws {
    var results: [SignatureCheck] = [.failed(.checkValidity, errSecCSReqFailed), .verified]
    let model = Monitor(demo: false, location: .readOnly, checkSignature: { results.removeFirst() })
    let warning = try #require(model.installationAdvice)
    #expect(warning.contains("Don’t install this copy"))
    #expect(warning.contains("official link"))
    #expect(!warning.contains("drag"))
    model.retryVerification()
    #expect(model.installationAdvice?.contains("Applications") == true)
    #expect(!model.canUseHelper)
}

@Test @MainActor func temporaryAppLocationOnlyMonitorsAndPreservesInstalledPreferences() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    for location in [AppLocation.readOnly, .translocated, .unknownVolume] {
        let model = Monitor(demo: false, preferences: prefs.store, location: location, checkSignature: { .verified })
        #expect(model.location.needsInstallation && model.signed && !model.canUseHelper)
        #expect(!model.resumePending && model.updates.isDemo && !model.updates.canInstall)
        #expect(DiagnosticsPanel(model: model).report.contains(location.rawValue))
        await model.readSample { thermalSample(67) }
        #expect(model.sample != nil && !model.canRequestCooling)
        model.start()
        #expect(!model.state.enabled)
        model.showTemperature = true
        model.beginQuit()
        model.willTerminate()
        #expect(prefs.armed && !prefs.store.bool(forKey: "showTemperature"))
    }
}

@MainActor private func confirmFanCommand(_ model: Monitor, _ link: FakeLink) async throws {
    await model.readSample { thermalSample(67) }
    let reply = try #require(link.reply)
    let decision = Decision(baseline: 40, rpms: [2250])
    reply(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    await waitUntil { model.state.decision == decision }
}

@Test @MainActor func menuRelaunchRequiresConfirmedHandoffAndFreshReadings() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let settings = Settings(sensor: .gpu, target: 66, fullSpeed: 92)
    for launch in 1...3 {
        let link = FakeLink()
        let model = prefs.launch(link)
        #expect(!model.state.enabled && link.lost == nil && !prefs.armed)
        #expect(model.resumePending == (launch > 1))
        await model.readSample { thermalSample(61) }
        if launch == 1 {
            #expect(!model.state.enabled)
            model.settings = settings
            model.start()
        }
        #expect(!model.resumePending && model.state.enabled)
        #expect(link.updates == (launch == 1 ? 0 : 1))
        try await confirmFanCommand(model, link)
        let request = try #require(link.request)
        let payload = try JSONDecoder().decode(CoolingRequest.self, from: request)
        #expect(payload.settings == settings)
        #expect(!prefs.armed)

        // Turning off before quit cancels the next launch even with stop in flight.
        if launch == 3 { model.stop() }
        let quit = Task { await model.shouldQuit { false } }
        await waitUntil { link.stopped != nil }
        #expect(model.stopping && !model.state.enabled && !prefs.armed)
        link.stopped?(nil)
        let accepted = await quit.value
        #expect(accepted && link.invalidated && !model.uncertain && !prefs.armed)
        model.willTerminate()
        #expect(prefs.armed == (launch < 3))
    }
    let last = FakeLink()
    let off = prefs.launch(last)
    await off.readSample { thermalSample(61) }
    #expect(!off.state.enabled && last.lost == nil && off.settings == settings)
}

@Test(arguments: ["off", "sensor", "lost"], ["beforeStart", "duringControl", "afterStop"])
@MainActor func menuRelaunchClearsStaleRequestsFromOverlappingInstances(
    _ cause: String, _ firstExit: String
) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let firstLink = FakeLink()
    let first = prefs.launch(firstLink)
    first.start()
    try await confirmFanCommand(first, firstLink)
    let quit = Task { await first.shouldQuit { false } }
    await waitUntil { firstLink.stopped != nil }
    firstLink.stopped?(nil)
    let approved = await quit.value
    #expect(approved && firstLink.invalidated && !prefs.armed)

    // A second copy opens after handoff but before the first app terminates.
    let link = FakeLink()
    let second = prefs.launch(link)
    if firstExit == "beforeStart" {
        first.willTerminate()
        #expect(prefs.armed)
    }
    // Loss also covers a session that never edits its settings.
    if cause != "lost" { second.settings = Settings(sensor: .gpu, target: 67, fullSpeed: 93) }
    let expectedSettings = second.settings
    second.start()
    try await confirmFanCommand(second, link)
    #expect(!prefs.armed)
    if firstExit == "duringControl" {
        first.willTerminate()
        #expect(!prefs.armed)
    }
    switch cause {
    case "off": second.stop()
    case "sensor": await second.readSample { nil }
    default: link.lost?()
    }
    await waitUntil { !second.state.enabled }
    #expect(!prefs.armed)
    if cause != "lost" {
        await waitUntil { link.stopped != nil }
        link.stopped?(nil)
    }
    let accepted = await second.shouldQuit { true }
    #expect(accepted && link.invalidated)
    if firstExit == "afterStop" {
        // A delayed termination must not overwrite the later Off or fault.
        first.willTerminate()
        #expect(!prefs.armed)
    }
    second.willTerminate()
    #expect(!prefs.armed)
    let next = prefs.launch(FakeLink())
    await next.readSample { thermalSample(61) }
    #expect(!next.resumePending && !next.state.enabled && next.settings == expectedSettings)
}

@Test @MainActor func menuRelaunchPreservesCleanEarlyQuitAndIsolatesDemo() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    let demo = Monitor(demo: true, preferences: prefs.store)
    await demo.readSample { thermalSample(66) }
    #expect(!demo.resumePending && !demo.state.enabled)
    demo.start()
    demo.stop()
    demo.beginQuit()
    demo.willTerminate()
    #expect(prefs.armed)

    let link = FakeLink()
    let model = prefs.launch(link)
    #expect(model.resumePending && !prefs.armed)
    let reader = BlockedReader()
    let poll = Task { await model.readSample { await reader.read() } }
    await waitUntil { reader.pending != nil }
    model.beginQuit()
    reader.pending?.resume(returning: thermalSample(63))
    await poll.value
    #expect(link.lost == nil && !model.state.enabled)
    model.willTerminate()
    #expect(prefs.armed)

    let starting = prefs.launch(link)
    await starting.readSample { thermalSample(66) }
    #expect(starting.state.enabled && link.updates == 1)
    let quit = Task { await starting.shouldQuit { false } }
    await waitUntil { link.stopped != nil }
    let decision = Decision(baseline: 40, rpms: [2250])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    link.stopped?(nil)
    let accepted = await quit.value
    #expect(accepted && link.invalidated && !prefs.armed)
    starting.willTerminate()
    #expect(prefs.armed)
}

@Test(arguments: ["invalidSettings", "missingSettings", "invalidFlag", "missingSample", "missingGPU",
                  "noFans", "sleep", "off"])
@MainActor func menuRelaunchCannotRetryARejectedOrCancelledStart(_ cause: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    if cause == "invalidSettings" { prefs.store.set(Data("{}".utf8), forKey: "settings") }
    if cause == "missingSettings" { prefs.store.removeObject(forKey: "settings") }
    if cause == "invalidFlag" { prefs.store.set("true", forKey: "resumeAdaptiveCooling") }
    let link = FakeLink()
    let model = prefs.launch(link)
    switch cause {
    case "missingSample": await model.readSample { nil }
    case "missingGPU":
        await model.readSample { Snapshot(temperatures: [.cpu: 64], fans: thermalSample(62).fans) }
    case "noFans": await model.readSample { Snapshot(temperatures: [.cpu: 64, .gpu: 60], fans: []) }
    case "sleep": model.suspend()
    case "off": model.stop()
    default: break
    }
    for _ in 0..<3 { await model.readSample { thermalSample(62) } }
    #expect(!model.resumePending && !model.state.enabled && link.lost == nil)
    model.beginQuit()
    model.willTerminate()
    #expect(!prefs.armed)
}

@Test(arguments: ["accepted", "rejected", "malformed", "late"])
@MainActor func menuRelaunchRequiresAnyOutstandingCommandToSucceedBeforeStop(_ outcome: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let link = FakeLink()
    let model = prefs.launch(link)
    model.start()
    try await confirmFanCommand(model, link)
    await model.readSample { thermalSample(71) }
    #expect(link.updates == 2)
    let reply = try #require(link.reply)
    let decision = Decision(baseline: 40, rpms: [2500])
    let success = try JSONEncoder().encode(ControlReply(decision: decision, error: nil))
    let quit = Task { await model.shouldQuit { false } }
    await waitUntil { link.stopped != nil }
    switch outcome {
    case "accepted": reply(success)
    case "rejected": reply(try JSONEncoder().encode(ControlReply(decision: nil, error: "Mode changed")))
    case "malformed": reply(Data())
    default: break
    }
    await Task.yield()
    link.stopped?(nil)
    let accepted = await quit.value
    #expect(accepted && link.invalidated && !prefs.armed)
    if outcome == "late" {
        reply(success)
        await Task.yield()
    }
    #expect(model.state.decision == nil && !model.state.enabled)
    model.willTerminate()
    #expect(prefs.armed == (outcome == "accepted"))
    if prefs.armed {
        let fresh = prefs.launch(FakeLink())
        #expect(fresh.resumePending && fresh.settings == model.settings)
    }
}

@Test(arguments: ["failure", "cancel", "revoked", "pressure", "lost", "timeout", "stale"])
@MainActor func menuRelaunchCannotArmAfterAnInterruptedQuit(_ cause: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let link = FakeLink()
    var instant = ContinuousClock.now
    // The setup command and the handoff share the same helper timeout.
    let timeout: Duration = cause == "timeout" ? .seconds(2) : .seconds(5)
    let model = prefs.launch(link, timeout: timeout, now: { instant })
    model.start()
    try await confirmFanCommand(model, link)
    if cause == "stale" { instant += .seconds(6) }
    let quitStarted = ContinuousClock.now
    let quit = Task { await model.shouldQuit { cause != "cancel" } }
    await waitUntil { link.stopped != nil }
    switch cause {
    case "revoked": link.stopped?(Session.revokedMessage)
    case "pressure": link.stopped?(Session.pressureMessage)
    case "lost": link.lost?()
    case "stale": link.stopped?(nil)
    case "timeout": break
    default: link.stopped?("Handoff failed")
    }
    let accepted = await quit.value
    #expect(accepted == (cause != "cancel"))
    #expect(link.invalidated && !model.state.enabled)
    if cause == "timeout" {
        #expect(ContinuousClock.now - quitStarted >= timeout)
        #expect(model.uncertain && !model.stopping)
    }
    link.stopped?(nil)
    await Task.yield()
    if accepted { model.willTerminate() }
    #expect(!prefs.armed)
}

@Test(arguments: ["starting", "sensor", "sleep", "lost", "rejected"])
@MainActor func menuRelaunchDoesNotRestoreStoppedOrUnconfirmedSessions(_ cause: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let link = FakeLink()
    let model = prefs.launch(link)
    model.start()
    if cause != "starting" { try await confirmFanCommand(model, link) }
    await model.readSample { thermalSample(67) }
    switch cause {
    case "sensor": await model.readSample { nil }
    case "sleep": model.suspend()
    case "lost": link.lost?()
    case "rejected": link.reply?(try JSONEncoder().encode(ControlReply(decision: nil, error: "Mode changed")))
    default: break
    }
    if cause != "starting" { await waitUntil { !model.state.enabled } }
    let quit = Task { await model.shouldQuit { true } }
    if cause != "lost" {
        await waitUntil { link.stopped != nil }
        let stale = ControlReply(decision: Decision(baseline: 40, rpms: [2250]), error: nil)
        link.reply?(try JSONEncoder().encode(stale))
        link.stopped?(nil)
    }
    let accepted = await quit.value
    #expect(accepted && !model.state.enabled && model.state.decision == nil)
    model.willTerminate()
    #expect(!prefs.armed)
}

private struct MenuLogRow: Decodable {
    struct Sample: Decodable {
        struct Values: Decodable {
            let mean: Double?
            let peak: Double?
            let key: String?
        }
        let cpu: Values
    }
    let event: String
    let timestamp: String
    let session: UUID?
    let settings: Settings
    let reason: String?
    let thermal: String
    let latencyMS: Double?
    let sample: Sample?
    let decision: Decision?
    let traceAvailable: Bool?
}

@MainActor private func temporaryCoolingLog(byteLimit: Int = 16 * 1024 * 1024) -> CoolingLog {
    // Use a physical parent. The log writer rejects symlinks such as /tmp.
    let parent = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
    return CoolingLog(directory: parent.appendingPathComponent(UUID().uuidString), byteLimit: byteLimit)
}

@MainActor private func rows(in log: CoolingLog) async throws -> [MenuLogRow] {
    await log.flush()
    #expect(log.error == nil)
    let data = try Data(contentsOf: log.directory.appendingPathComponent("cooling.jsonl"))
    return try data.split(separator: 0x0A).map { try JSONDecoder().decode(MenuLogRow.self, from: $0) }
}

@Test @MainActor func menuLogsRequestContextAndHelperTraceEvenWhenUIChanges() async throws {
    let log = temporaryCoolingLog()
    defer { try? FileManager.default.removeItem(at: log.directory) }
    let link = FakeLink()
    var clock = ContinuousClock.now
    let model = Monitor(demo: true, coolingLog: log, demoLink: { link }, now: { clock })
    let settings = Settings(sensor: .cpu, target: 68, fullSpeed: 90)
    model.settings = settings
    model.logCoolingData = true
    model.start()
    let app = Snapshot(temperatures: [.cpu: 67, .gpu: 45], fans: thermalSample(45).fans,
                       hottestKeys: [.cpu: "Tp01"], peaks: [.cpu: 76, .gpu: 50])
    await model.readSample { app }
    var controller = Controller()
    let helper = Snapshot(temperatures: [.cpu: 69, .gpu: 46], fans: app.fans,
                          hottestKeys: [.cpu: "Tp0A"], peaks: [.cpu: 101, .gpu: 50])
    let decision = try controller.step(snapshot: helper, settings: settings, now: 0)
    let reply = try JSONEncoder().encode(ControlReply(decision: decision, error: nil))
    model.settings = Settings(sensor: .gpu, target: 75, fullSpeed: 95)
    clock += .milliseconds(140)
    await model.readSample { thermalSample(61) }
    #expect(link.updates == 1)
    link.reply?(reply)
    link.reply?(reply)
    await waitUntil { model.state.pending == nil }
    #expect(!model.helperDetailUnavailable)

    model.update()
    link.reply?(Data(#"{"decision":{"baseline":40,"rpms":[2400]}}"#.utf8))
    await waitUntil { model.state.pending == nil }
    #expect(model.helperDetailUnavailable)
    model.stop()
    link.stopped?(nil)
    await waitUntil { link.invalidated }

    let records = try await rows(in: log)
    #expect(records.map(\.event) == ["enabled", "start", "decision", "decision", "stop", "handoff"])
    let session = try #require(records.first { $0.event == "start" }?.session)
    #expect(records.dropFirst().allSatisfy { $0.session == session })
    let decisions = records.filter { $0.event == "decision" }
    let first = try #require(decisions.first)
    #expect(first.settings == settings)
    #expect(first.latencyMS == 140)
    #expect(!first.timestamp.isEmpty && !first.thermal.isEmpty)
    #expect(first.sample?.cpu.mean == 67 && first.sample?.cpu.peak == 76)
    #expect(first.sample?.cpu.key == "Tp01")
    #expect(first.traceAvailable == true)
    let trace = try #require(first.decision?.trace)
    #expect(trace.cpuMean == 69 && trace.cpuPeak == 101 && trace.cpuHottestKey == "Tp0A")
    #expect(trace.fans.first?.reasons.contains(.fullPeak) == true)
    #expect(decisions.last?.traceAvailable == false)
    #expect(decisions.last?.settings == model.settings)
    #expect(decisions.last?.decision?.rpms == [2400])
    #expect(records.first { $0.event == "stop" }?.reason == "user")
}

@Test @MainActor func menuLogsMonitoringOnlyByOptInAndAtBoundedCadence() async throws {
    let name = "FanatoLogTests." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: name))
    let log = temporaryCoolingLog()
    defer {
        try? FileManager.default.removeItem(at: log.directory)
        prefs.removePersistentDomain(forName: name)
    }
    var clock = ContinuousClock.now
    let model = Monitor(demo: true, preferences: prefs, coolingLog: log, now: { clock })
    #expect(!model.logCoolingData)
    await model.readSample { thermalSample(45) }
    await log.flush()
    #expect(!FileManager.default.fileExists(atPath: log.directory.path))
    model.logCoolingData = true
    #expect(Monitor(demo: true, preferences: prefs, coolingLog: log).logCoolingData)
    #expect(!Monitor(demo: true, preferences: prefs).logCoolingData)
    for _ in 0..<6 {
        await model.readSample { thermalSample(55) }
        clock += .seconds(2)
    }
    await model.readSample { nil }
    await model.readSample { nil }
    await model.readSample { thermalSample(46) }
    model.logCoolingData = false
    clock += .seconds(30)
    await model.readSample { thermalSample(75) }
    #expect(!prefs.bool(forKey: "logCoolingData"))
    let records = try await rows(in: log)
    #expect(records.map(\.event) == ["enabled", "monitor", "monitor", "failure", "monitor", "disabled"])
    #expect(records.compactMap(\.reason) == ["sensor"])
    #expect(records.allSatisfy { $0.session == nil })
}

@Test @MainActor func menuLogsBoundedFailureReasonsAndDiscardsLateReplies() async throws {
    let log = temporaryCoolingLog()
    defer { try? FileManager.default.removeItem(at: log.directory) }
    var clock = ContinuousClock.now
    let model = Monitor(demo: true, coolingLog: log, now: { clock })
    model.logCoolingData = true
    let link = FakeLink()
    model.connect(link)
    model.update()
    model.logCoolingData = false
    model.logCoolingData = true
    link.reply?(Data(#"{"decision":{"baseline":39,"rpms":[2400]}}"#.utf8))
    await waitUntil { model.state.pending == nil }
    model.update()
    let rejected = ControlReply(decision: nil, error: "Private detail", stopReason: .fanVerification)
    link.reply?(try JSONEncoder().encode(rejected))
    await waitUntil { model.stopping }
    link.stopped?("Private handoff")
    await waitUntil { link.invalidated }
    let second = FakeLink()
    model.connect(second)
    second.lost?()
    await waitUntil { second.invalidated }
    let third = FakeLink()
    model.connect(third)
    clock += .seconds(7)
    await model.readSample { thermalSample(70) }
    third.stopped?(nil)
    await waitUntil { third.invalidated }
    let records = try await rows(in: log)
    #expect(records.compactMap(\.reason) == ["fanVerification", "handoffUnconfirmed", "lost", "stale"])
    #expect(!records.contains { $0.event == "decision" })
    let text = try String(contentsOf: log.directory.appendingPathComponent("cooling.jsonl"), encoding: .utf8)
    #expect(!text.contains("Private"))
}

@Test @MainActor func menuWriterFailureDoesNotDisarmOrDelayHandoff() async throws {
    // A one-byte file limit rejects every record before touching the filesystem.
    let log = temporaryCoolingLog(byteLimit: 1)
    let link = FakeLink()
    let model = Monitor(demo: true, coolingLog: log, demoLink: { link })
    model.logCoolingData = true
    model.start()
    await model.readSample { thermalSample(50) }
    let decision = Decision(baseline: 39, rpms: [2450])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    await waitUntil { model.state.decision == decision }
    await log.flush()
    #expect(model.coolingLog?.error != nil)
    #expect(model.state.enabled && model.error == nil)
    model.stop()
    #expect(link.stopped != nil)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    #expect(!model.uncertain)
}

@Test @MainActor func menuMonitorSwitchAndSuspend() async throws {
    let link = FakeLink()
    let model = Monitor(demo: true)
    model.connect(link)
    model.update()
    model.settings.sensor = .gpu
    let decision = Decision(baseline: 36, rpms: [2300, 2200])
    let response = try JSONEncoder().encode(ControlReply(decision: decision, error: nil))
    link.reply?(response)
    await waitUntil { model.state.pending == nil }
    #expect(model.state.decision == decision)
    #expect(model.baseline == nil)
    model.update()
    model.suspend()
    #expect(model.stopping)
    link.reply?(response)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    #expect(link.invalidated)
    #expect(!model.stopping)
    #expect(!model.uncertain)
    #expect(model.baseline == nil)
    #expect(!model.state.enabled)
}

@Test @MainActor func menuMonitorTimeoutAndInterruption() async {
    let model = Monitor(demo: true)
    let link = FakeLink()
    model.connect(link)
    model.update()
    model.update()
    #expect(link.updates == 1)
    #expect(!model.stopping)
    link.reply?(Data())
    await waitUntil { model.stopping }
    #expect(model.stopping)
    #expect(model.error != nil)
    model.start()
    #expect(!model.state.enabled)
    link.lost?()
    await waitUntil { !model.stopping }
    #expect(!model.stopping)
    #expect(model.uncertain)
    #expect(link.invalidated)
    let second = FakeLink()
    model.connect(second)
    link.stopped?(nil)
    model.update()
    second.reply?(Data())
    await waitUntil { model.stopping }
    #expect(!second.invalidated)
    second.stopped?(nil)
    await waitUntil { second.invalidated }
    #expect(!model.uncertain)
}

@MainActor private final class BlockedReader {
    var pending: CheckedContinuation<Snapshot?, Never>?
    func read() async -> Snapshot? {
        await withCheckedContinuation { pending = $0 }
    }
}

@Test @MainActor func menuBlockedReadExpiresAndFencesLateResult() async throws {
    let model = Monitor(demo: true, readTimeout: .milliseconds(650))
    model.showTemperature = true
    let initial = model.sample
    let link = FakeLink()
    model.connect(link)
    model.update()
    let response = ControlReply(decision: Decision(baseline: 37, rpms: [2200, 2300]), error: nil)
    let data = try JSONEncoder().encode(response)
    link.reply?(data)
    await waitUntil { model.baseline == 37 }
    model.update()
    let reader = BlockedReader()
    let poll = Task { await model.readSample { await reader.read() } }
    await waitUntil { reader.pending != nil }
    await waitUntil { model.sample == nil }
    #expect(model.statusTemperature?.text == "—")
    #expect(model.error == "Sensor readings timed out.")
    #expect(!model.state.enabled)
    #expect(link.stopped != nil)
    link.reply?(data)
    link.stopped?(nil)
    reader.pending?.resume(returning: initial)
    await poll.value
    await waitUntil { link.invalidated }
    #expect(model.sample == nil)
    #expect(model.statusTemperature?.text == "—")
    #expect(model.baseline == nil)
    #expect(link.updates == 2)
}

@Test @MainActor func menuQuitAfterTimeout() async {
    let model = Monitor(demo: true, helperTimeout: .milliseconds(50))
    let link = FakeLink()
    model.connect(link)
    var warned = false
    let quit = await model.shouldQuit {
        warned = true
        return true
    }
    #expect(warned)
    #expect(quit)
    #expect(link.invalidated)
    #expect(model.uncertain)
}

@Test @MainActor func menuQuitCancelledAfterFailure() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let reader = BlockedReader()
    let model = Monitor(demo: false, preferences: prefs.store, read: { await reader.read() })
    let link = FakeLink()
    model.connect(link)
    let quit = Task { await model.shouldQuit { false } }
    await waitUntil { link.stopped != nil }
    link.stopped?("Handoff failed")
    let approved = await quit.value
    #expect(!approved)
    #expect(!model.state.enabled)
    #expect(model.uncertain)
    await waitUntil { reader.pending != nil }
    var warnedAgain = false
    let retry = await model.shouldQuit {
        warnedAgain = true
        return true
    }
    reader.pending?.resume(returning: nil)
    #expect(warnedAgain)
    #expect(retry)
}

@Test @MainActor func menuMissingUpdateExpiresWithoutNewPoll() async {
    let model = Monitor(demo: true, helperTimeout: .milliseconds(50))
    let link = FakeLink()
    model.connect(link)
    model.update()
    await waitUntil { link.stopped != nil }
    #expect(!model.state.enabled)
    #expect(model.error != nil)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

private func thermalSample(_ gpu: Double) -> Snapshot {
    Snapshot(temperatures: [.cpu: 63, .gpu: gpu],
             fans: [Fan(id: 0, rpm: 2300, minimum: 1200, maximum: 5600)],
             hottestKeys: [.gpu: "Tg05"])
}

@Test func menuDiagnosticsDistinguishesIdleFromUnknownModes() {
    func label(_ mode: Int, target: Double = 0) -> String {
        FanReading(id: 1, modeKey: "F1Md", mode: mode, rpm: 0, target: target,
                   minimum: 1200, maximum: 5600).modeLabel
    }
    #expect(label(3) == "Idle · F1Md=3")
    #expect(label(3, target: 1200) == "Unknown · F1Md=3")
    #expect(label(0) == "Auto · F1Md=0")
    #expect(label(1) == "Manual · F1Md=1")
}

@Test @MainActor func menuWaitsWithoutHelperUntilFreshAutoCheck() async throws {
    let link = FakeLink()
    let log = temporaryCoolingLog()
    defer { try? FileManager.default.removeItem(at: log.directory) }
    var clock = ContinuousClock.now
    var checks = 0
    let model = Monitor(demo: true, coolingLog: log, demoLink: { link }, now: { clock },
                        waitingForFanWake: { checks += 1; return checks <= 3 })
    await model.readSample { thermalSample(60) }
    #expect(checks == 0)
    model.logCoolingData = true
    model.start()
    for _ in 0..<3 {
        await model.readSample { thermalSample(95) }
        #expect(model.waitingForFans && model.state.enabled)
        #expect(model.notice?.contains("macOS controls") == true)
        #expect(model.state.pending == nil && model.state.decision == nil)
        #expect(link.lost == nil && link.updates == 0 && link.stopped == nil)
        clock += .seconds(5)
    }
    model.settings.sensor = .gpu
    model.update()
    #expect(model.state.decision == nil && link.lost == nil)
    try await confirmFanCommand(model, link)
    #expect(!model.waitingForFans && model.notice == nil)
    #expect(checks == 4 && link.updates == 1)
    let request = try #require(link.request)
    #expect(try JSONDecoder().decode(CoolingRequest.self, from: request).settings.sensor == .gpu)
    await model.readSample { thermalSample(71) }
    #expect(checks == 4 && link.updates == 2)
    // A failure from an actual write is final, even if it mentions mode 3.
    let failure = ControlReply(decision: nil, error: "Unexpected F0Md=3", stopReason: .fanVerification)
    link.reply?(try JSONEncoder().encode(failure))
    await waitUntil { model.stopping }
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    await model.readSample { thermalSample(62) }
    #expect(model.error == failure.error && !model.state.enabled && checks == 4)
    let entries = try await rows(in: log)
    #expect(entries.prefix(4).map(\.event) == ["enabled", "waiting", "waiting", "start"])
    #expect(entries.filter { $0.event == "waiting" }.allSatisfy { $0.session == nil })
}

@Test(arguments: ["switch", "relaunch"])
@MainActor func menuInactiveGPUWaitsForFreshSensorsAndAuto(_ start: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    if start == "relaunch" { try prefs.arm() }
    let link = FakeLink()
    let autoCheck = start == "switch" ? 5 : 4
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store, demoLink: { link },
                        waitingForFanWake: { checks += 1; return checks < autoCheck })
    model.showTemperature = true
    if start == "switch" {
        await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
        #expect(!model.state.enabled && !model.waitingForFans)
        model.start()
    }
    for _ in 0..<2 {
        await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
        #expect(model.waitingForFans && model.state.enabled && !model.resumePending)
        #expect(model.sample == nil && model.statusTemperature?.text == "—")
        #expect(model.error == nil && model.notice?.contains("GPU") == true)
        #expect(model.state.pending == nil && model.state.decision == nil)
        #expect(link.lost == nil && link.updates == 0 && !prefs.armed)
    }
    await model.readSample { thermalSample(67) }
    #expect(model.waitingForFans && model.blocker == nil && link.lost == nil)
    try await confirmFanCommand(model, link)
    #expect(checks == autoCheck)
    #expect(!model.waitingForFans && link.updates == 1)
    // Once control begins the same fault requires an immediate handoff.
    await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
    #expect(model.stopping && !model.state.enabled && link.updates == 1)
    #expect(checks == autoCheck)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test(arguments: [true, false])
@MainActor func menuInactiveGPUShowsFanFaultWhileMonitoring(manual: Bool) async throws {
    let log = temporaryCoolingLog()
    defer { try? FileManager.default.removeItem(at: log.directory) }
    let link = FakeLink()
    let model = Monitor(demo: true, coolingLog: log, demoLink: { link }, waitingForFanWake: {
        if manual { throw FanControlError(1, "was already in manual mode", conflict: true) }
        throw FanControlError(0, "has unsupported mode F0Md=2")
    })
    model.logCoolingData = true
    await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
    #expect(model.notice?.contains(manual ? "manual mode" : "F0Md=2") == true)
    #expect(!model.canRequestCooling && !model.state.enabled && link.lost == nil)
    let entries = try await rows(in: log)
    #expect(entries.last?.reason == (manual ? "manualMode" : "hardware"))
}

@Test(arguments: ["quit", "cancel", "timeout", "sleep"])
@MainActor func menuInactiveGPUCannotOutlivePreflight(_ action: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    let link = FakeLink()
    let reader = BlockedReader()
    let model = Monitor(demo: true, readTimeout: .milliseconds(300), preferences: prefs.store,
                        demoLink: { link }, waitingForFanWake: { _ = await reader.read(); return true })
    let poll = Task { await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) } }
    await waitUntil { reader.pending != nil || !model.resumePending }
    #expect(model.sample == nil && !model.canRequestCooling)
    switch action {
    case "quit": model.beginQuit()
    case "cancel": model.stop()
    case "sleep": model.suspend()
    default: await waitUntil { !model.resumePending }
    }
    reader.pending?.resume(returning: nil)
    await poll.value
    model.beginQuit()
    model.willTerminate()
    #expect(!prefs.armed && !model.waitingForFans && link.lost == nil)
}

@Test(arguments: ["recover", "restart", "manual", "quit"])
@MainActor func menuAutoBeforeGPURequiresIdleInTheSameRequest(_ action: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    let link = FakeLink()
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store, demoLink: { link }, waitingForFanWake: {
        checks += 1
        if checks == 4 && action == "manual" { throw FanControlError(1, "manual", conflict: true) }
        return checks == 1
    })
    await model.readSample { thermalSample(67) }
    #expect(model.waitingForFans)
    for _ in 0..<2 {
        await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
        #expect(model.waitingForGPU && model.state.enabled && model.sample == nil && model.error == nil)
        #expect(model.notice?.contains("GPU") == true && link.lost == nil && link.updates == 0)
    }
    switch action {
    case "recover":
        try await confirmFanCommand(model, link)
        #expect(!model.waitingForGPU && checks == 4 && link.updates == 1)
        model.stop()
        link.stopped?(nil)
        await waitUntil { link.invalidated }
    case "quit":
        model.beginQuit()
        model.willTerminate()
        #expect(!prefs.armed && link.lost == nil)
    default:
        if action == "restart" {
            model.stop()
            #expect(!model.canRequestCooling)
            await model.readSample { thermalSample(67) }
            model.start()
        }
        await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
        #expect(!model.state.enabled && model.error != nil && link.lost == nil)
        if action == "manual" { #expect(model.error?.contains(Monitor.manualAdvice) == true) }
    }
}

@Test(arguments: ["manual", "unsupported", "unknown", "missing", "settings", "quit"])
@MainActor func menuInactiveGPUCannotMaskFaultsOrArmRelaunch(_ cause: String) async throws {
    struct UnrelatedError: LocalizedError {
        var errorDescription: String? { SMCError.inactiveGPU("Tg05", 0).localizedDescription }
    }
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    let link = FakeLink()
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store, demoLink: { link }, waitingForFanWake: {
        checks += 1
        if checks == 1 { return true }
        if cause == "manual" { throw FanControlError(1, "manual", conflict: true) }
        if cause == "unsupported" { throw FanControlError(0, "has unsupported mode F0Md=2") }
        return true
    })
    await model.readSample { throw SMCError.inactiveGPU("Tg05", 0) }
    #expect(model.waitingForFans)
    if cause != "quit" {
        if cause == "settings" { model.settings = Settings(sensor: .cpu, target: 100) }
        await model.readSample {
            if cause == "unknown" { throw UnrelatedError() }
            if cause == "missing" { return Snapshot(temperatures: [.cpu: 55], fans: thermalSample(60).fans) }
            throw SMCError.inactiveGPU("Tg05", 0)
        }
        #expect(!model.state.enabled && !model.waitingForFans && model.error != nil)
        if cause == "manual" { #expect(model.error?.contains(Monitor.manualAdvice) == true) }
        if cause == "unsupported" { #expect(model.error?.contains("F0Md=2") == true) }
        await model.readSample { thermalSample(67) }
    }
    model.beginQuit()
    model.willTerminate()
    #expect(!prefs.armed && link.lost == nil && link.updates == 0)
}

@Test(arguments: ["off", "sleep", "sensor", "manual", "unsupported", "superseded"])
@MainActor func menuWaitingDisarmsWithoutRetry(_ cause: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    try prefs.arm()
    let link = FakeLink()
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store, demoLink: { link }, waitingForFanWake: {
        checks += 1
        if checks == 1 { return true }
        if cause == "manual" { throw FanControlError(1, "manual", conflict: true) }
        if cause == "unsupported" { throw FanControlError(0, "has unsupported mode F0Md=2") }
        return false
    })
    await model.readSample { thermalSample(70) }
    #expect(model.waitingForFans && !prefs.armed)
    switch cause {
    case "off": model.stop()
    case "sleep": model.suspend()
    case "sensor": await model.readSample { nil }
    case "superseded":
        let other = prefs.launch(FakeLink())
        other.start()
    default: break
    }
    for _ in 0..<3 { await model.readSample { thermalSample(70) } }
    if cause == "manual" { #expect(model.error?.contains("Fan 2 was already in manual mode") == true) }
    if cause == "unsupported" { #expect(model.error?.contains("F0Md=2") == true) }
    #expect(!model.state.enabled && !model.waitingForFans && !model.stopping)
    #expect(link.lost == nil && link.updates == 0 && link.stopped == nil)
    model.beginQuit()
    model.willTerminate()
    #expect(!prefs.armed)
}

@Test @MainActor func menuWaitingCanResumeAfterCleanQuit() async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let link = FakeLink()
    let model = Monitor(demo: true, preferences: prefs.store, demoLink: { link }, waitingForFanWake: { true })
    model.start()
    await model.readSample { thermalSample(63) }
    #expect(model.waitingForFans)
    model.beginQuit()
    #expect(!model.stopping && !model.waitingForFans && link.lost == nil && !prefs.armed)
    model.willTerminate()
    #expect(prefs.armed)
    let next = prefs.launch(link)
    try await confirmFanCommand(next, link)
    #expect(link.updates == 1 && !prefs.armed)
    next.stop()
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test(arguments: ["restart", "timeout", "sleep", "quit"])
@MainActor func menuLateAutoCheckCannotStartCooling(_ cause: String) async throws {
    let link = FakeLink()
    let reader = BlockedReader()
    let model = Monitor(demo: true, readTimeout: .milliseconds(300), demoLink: { link },
                        waitingForFanWake: { _ = await reader.read(); return false })
    model.start()
    let poll = Task { await model.readSample { thermalSample(63) } }
    await waitUntil { reader.pending != nil }
    switch cause {
    case "restart": model.stop(); model.start()
    case "timeout": await waitUntil { model.sample == nil }
    case "sleep": model.suspend()
    default: model.beginQuit()
    }
    reader.pending?.resume(returning: nil)
    await poll.value
    #expect(model.state.enabled == (cause == "restart"))
    #expect(link.lost == nil && link.updates == 0)
}

@Test(arguments: ["idle", "manual", "unsupported"])
@MainActor func menuNonAutoFansCannotConfirmFailedHandoff(_ cause: String) async {
    let first = FakeLink()
    let next = FakeLink()
    let model = Monitor(demo: true, demoLink: { next }, waitingForFanWake: {
        if cause == "idle" { return true }
        throw FanControlError(0, cause, conflict: cause == "manual")
    })
    model.connect(first)
    model.stop()
    first.stopped?("Could not restore automatic mode.")
    await waitUntil { model.uncertain }
    model.start()
    await model.readSample { thermalSample(60) }
    #expect(model.uncertain && !model.waitingForFans && !model.state.enabled)
    #expect(model.error?.contains("unconfirmed") == true && next.lost == nil)
    #expect(model.error?.contains(Monitor.manualAdvice) == false)
}

@Test @MainActor func menuHotStartContinuesWithoutGuessingWhyFansAreAtMaximum() async throws {
    let link = FakeLink()
    let model = Monitor(demo: true, demoLink: { link })
    let hot = Snapshot(temperatures: [.cpu: 60, .gpu: 67], fans: thermalSample(62).fans,
                       hottestKeys: [.gpu: "Tg05"], peaks: [.cpu: 79, .gpu: 98])
    await model.readSample { hot }
    #expect(model.blocker == nil)
    #expect(model.notice == nil)
    model.start()
    #expect(model.state.enabled)
    #expect(link.updates == 0)
    await model.readSample { hot }
    await model.readSample { hot }
    #expect(link.updates == 1)
    #expect(model.notice == nil)
    let max = Decision(baseline: 36, rpms: [5600])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: max, error: nil)))
    await waitUntil { model.state.decision == max }
    #expect(model.notice == nil)
    await model.readSample { hot }
    #expect(link.updates == 2)
    // A legacy helper could attribute a command to a sub-100 °C peak.
    let legacy = Data("""
        {"decision":{"baseline":36,"rpms":[5600],"trace":{
          "settings":{"sensor":"cpu","target":70,"fullSpeed":90},
          "cpuMean":60,"cpuPeak":79,"gpuMean":67,"gpuPeak":98,"gpuHottestKey":"Tg05",
          "intervalSeconds":2,"filteredMean":60,"trendLead":0,"baseDemand":0,
          "storedCorrection":0,"appliedCorrection":0,"regularDemand":0,"sustainedPeak":98,"peakFloor":1,
          "fans":[{"id":0,"minimumRPM":1200,"maximumRPM":5600,"measuredRPM":2300,
                   "requestedRPM":5600,"reasons":["fullPeak"]}]
        }}}
        """.utf8)
    link.reply?(legacy)
    await waitUntil { model.state.pending == nil }
    #expect(model.state.decision?.trace?.gpuPeak == 98)
    #expect(model.notice == nil)
    #expect(!model.stopping)
    model.stop()
    #expect(model.notice == nil)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test(arguments: [Sensor.cpu, .gpu])
@MainActor func menuExplainsTheConfirmedAverageDespiteNewReadingsAndSettings(_ group: Sensor) async throws {
    let link = FakeLink()
    let model = Monitor(demo: true, demoLink: { link })
    model.settings.setFullSpeed(85)
    model.start()
    await model.readSample { thermalSample(60) }
    var controller = Controller()
    let helper = Snapshot(temperatures: group == .cpu ? [.cpu: 85, .gpu: 68] : [.cpu: 64, .gpu: 86],
                          fans: thermalSample(60).fans, peaks: [.cpu: 98, .gpu: 88])
    let result = try controller.step(snapshot: helper, settings: model.settings, now: 0)
    model.settings.setFullSpeed(99)
    await model.readSample { thermalSample(102) }
    #expect(model.notice == nil)
    link.reply?(try JSONEncoder().encode(ControlReply(decision: result, error: nil)))
    await waitUntil { model.state.decision == result }
    let notice = try #require(model.notice)
    #expect(notice.contains(group == .cpu ? "CPU average" : "GPU average"))
    #expect(notice.contains(group == .cpu ? "85.0" : "86.0"))
    #expect(notice.contains("Maximum cooling"))
    #expect(!notice.contains("Tg05"))
    model.stop()
    #expect(model.notice == nil)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test @MainActor func menuAttributesPeakOverrideToTheHelpersHottestProbe() async throws {
    let link = FakeLink()
    let model = Monitor(demo: true, demoLink: { link })
    model.start()
    await model.readSample { thermalSample(98) }
    var controller = Controller()
    let helper = Snapshot(temperatures: [.cpu: 72, .gpu: 92], fans: thermalSample(60).fans,
                          hottestKeys: [.cpu: "Tp0A"], peaks: [.cpu: 100, .gpu: 94])
    let result = try controller.step(snapshot: helper, settings: model.settings, now: 0)
    link.reply?(try JSONEncoder().encode(ControlReply(decision: result, error: nil)))
    await waitUntil { model.state.decision == result }
    let notice = try #require(model.notice)
    #expect(notice.contains("CPU") && notice.contains("Tp0A") && notice.contains("100.0"))
    #expect(notice.contains("Maximum cooling"))
    model.stop()
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test @MainActor func menuDoesNotAnnounceMaximumCoolingForIntermediateResponse() async throws {
    let link = FakeLink()
    let model = Monitor(demo: true, demoLink: { link })
    let spike = Snapshot(temperatures: [.cpu: 69, .gpu: 55], fans: thermalSample(55).fans,
                         hottestKeys: [.cpu: "Tp0g"], peaks: [.cpu: 90, .gpu: 62])
    model.start()
    await model.readSample { spike }
    let intermediate = Decision(baseline: 36, rpms: [2960])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: intermediate, error: nil)))
    await waitUntil { model.state.decision == intermediate }
    #expect(model.notice == nil)
    model.stop()
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test @MainActor func menuHotFaultsDisarm() async {
    for cancellation in ["sleep", "off", "lost", "failure", "missing"] {
        let link = FakeLink()
        let model = Monitor(demo: true)
        model.connect(link)
        await model.readSample { thermalSample(91) }
        switch cancellation {
        case "sleep": model.suspend()
        case "off": model.stop()
        case "missing": await model.readSample { nil }
        case "lost": link.lost?()
        default:
            model.stop()
            link.stopped?("Restore failed")
        }
        if !["lost", "failure"].contains(cancellation) { link.stopped?(nil) }
        await waitUntil { link.invalidated }
        for _ in 0..<4 { await model.readSample { thermalSample(65) } }
        #expect(!model.state.enabled)
        #expect(model.uncertain == ["lost", "failure"].contains(cancellation))
    }
}

@Test @MainActor func menuHelperModeReplies() async throws {
    for reply in [
        ControlReply(decision: nil, error: "Manual mode", conflictingFan: 0),
        ControlReply(decision: nil, error: "Fan mode changed or another utility controls cooling."),
        ControlReply(decision: nil, error: "Unexpected error")
    ] {
        let model = Monitor(demo: true)
        let link = FakeLink()
        model.connect(link)
        model.update()
        link.reply?(try JSONEncoder().encode(reply))
        await waitUntil { model.stopping }
        link.stopped?(nil)
        await waitUntil { link.invalidated }
        await model.readSample { thermalSample(94) }
        #expect(model.error != nil)
        if reply.conflictingFan != nil || reply.error?.contains("mode") == true {
            #expect(model.error?.contains("Auto") == true)
        }
        #expect(!model.state.enabled)
    }
}

@Test @MainActor func menuHandoffTimeout() async {
    let link = FakeLink()
    let model = Monitor(demo: true, helperTimeout: .milliseconds(100))
    model.connect(link)
    await model.readSample { thermalSample(90) }
    model.stop()
    await waitUntil { link.invalidated }
    link.stopped?(nil)
    for _ in 0..<4 { await model.readSample { thermalSample(60) } }
    #expect(!model.state.enabled)
    #expect(model.uncertain)
}

@MainActor private func rejectForWatchdog(_ model: Monitor, _ link: FakeLink) async throws {
    await model.readSample { thermalSample(68) }
    let reply = try #require(link.reply)
    let expired = ControlReply(decision: nil, error: Session.revokedMessage, stopReason: .watchdog)
    reply(try JSONEncoder().encode(expired))
    await waitUntil { link.stopped != nil }
}

@Test(arguments: ["watchdog", "stale", "staleClean"])
@MainActor func menuReconnectsAfterTimingGap(_ gap: String) async throws {
    let reason = gap == "watchdog" ? "watchdog" : "stale"
    let handoff = gap == "staleClean" ? nil : Session.watchdogMessage
    let prefs = try RelaunchPreferences()
    let log = temporaryCoolingLog()
    defer {
        prefs.clear()
        try? FileManager.default.removeItem(at: log.directory)
    }
    let first = FakeLink(), next = FakeLink()
    var clock = ContinuousClock.now
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store, coolingLog: log,
                        demoLink: { first.lost == nil ? first : next }, now: { clock },
                        waitingForFanWake: { checks += 1; return checks == 2 })
    let settings = Settings(sensor: .gpu, target: 66, fullSpeed: 92)
    model.settings = settings
    model.logCoolingData = true
    model.start()
    try await confirmFanCommand(model, first)
    if reason == "watchdog" {
        try await rejectForWatchdog(model, first)
    } else {
        clock += .seconds(6)
        await model.readSample { thermalSample(68) }
    }
    let updates = reason == "watchdog" ? 2 : 1
    #expect(model.stopping && model.state.decision == nil && model.state.pending == nil)
    #expect(model.coolingRequested && model.reconnecting)
    // A poll started before the handoff cannot supply the new session.
    let reader = BlockedReader()
    let poll = Task { await model.readSample { await reader.read() } }
    await waitUntil { reader.pending != nil }
    #expect(first.updates == updates && next.lost == nil && checks == 1)
    first.stopped?(handoff)
    await waitUntil { first.invalidated }
    reader.pending?.resume(returning: thermalSample(69))
    await poll.value
    try #require(model.state.enabled)
    #expect(!model.uncertain && !model.stopping && !prefs.armed)
    #expect(next.lost == nil && checks == 1)

    // The first fresh reading finds idle fans. Wait for an explicit Auto check.
    await model.readSample { thermalSample(70) }
    #expect(model.reconnecting && model.waitingForFans && next.lost == nil && checks == 2)
    await model.readSample { thermalSample(71) }
    #expect(!model.waitingForFans && next.updates == 1 && checks == 3)
    #expect(first.updates == updates && model.reconnecting && model.state.decision == nil)
    let request = try #require(next.request)
    #expect(try JSONDecoder().decode(CoolingRequest.self, from: request).settings == settings)

    // Old callbacks must not complete the replacement request or close its link.
    first.lost?()
    first.stopped?("Late failure")
    first.reply?(try JSONEncoder().encode(ControlReply(decision: nil, error: "Late rejection")))
    let decision = Decision(baseline: 38, rpms: [2500])
    next.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    await waitUntil { model.state.pending == nil }
    #expect(model.state.enabled && model.state.decision == decision && model.error == nil)
    #expect(!next.invalidated && !prefs.armed && !model.reconnecting && model.settings == settings)
    model.stop()
    next.stopped?(nil)
    await waitUntil { next.invalidated }

    let records = try await rows(in: log)
    let starts = records.filter { $0.event == "start" }
    let stop = try #require(records.first { $0.event == "stop" })
    #expect(stop.reason == reason)
    if reason == "watchdog" { #expect(stop.latencyMS == 0) }
    #expect(records.first { $0.event == "handoff" }?.reason == (handoff == nil ? nil : "watchdog"))
    #expect(starts.count == 2 && starts.last?.reason == "reconnect")
    #expect(starts.first?.session != starts.last?.session)
}

@Test @MainActor func menuReconnectsWhenHelperExpiresDuringFanWrite() async throws {
    final class Hardware: SessionHardware {
        var milliseconds = 0
        var writes = 0
        var automatic = true

        func snapshot() -> Snapshot { thermalSample(67) }
        func apply(_ rpms: [Double]) { writes += 1; automatic = false }
        func apply(_ rpms: [Double], whileSafe: () -> Bool) throws {
            if milliseconds == 4_000 { milliseconds = 6_470 }
            guard whileSafe() else { throw SMCError.readOnly }
            apply(rpms)
        }
        func restore() { automatic = true }
    }
    let hw = Hardware()
    let session = Session(open: { hw }, now: { Double(hw.milliseconds) / 1000 }, safe: { true })
    let first = FakeLink(), next = FakeLink()
    let start = ContinuousClock.now
    let model = Monitor(demo: true, demoLink: { first.lost == nil ? first : next },
                        now: { start + .milliseconds(hw.milliseconds) }, waitingForFanWake: {
        #expect(hw.automatic)
        return false
    })
    func send(_ link: FakeLink, _ client: Session.Client) async throws -> ControlReply {
        await model.readSample { hw.snapshot() }
        let request = try #require(link.request)
        let result = session.update(client, request)
        let reply = try #require(link.reply)
        reply(try JSONEncoder().encode(result))
        await waitUntil { model.state.pending == nil }
        return result
    }

    model.start()
    let client = session.connect()
    let initial = try await send(first, client)
    #expect(initial.decision != nil && model.state.decision == initial.decision && !hw.automatic)
    hw.milliseconds = 4_000
    let expired = try await send(first, client)
    #expect(expired.stopReason == "watchdog" && model.reconnecting && hw.automatic && hw.writes == 1)
    first.stopped?(session.stop(client))
    await waitUntil { first.invalidated }
    hw.milliseconds = 8_000
    let replacement = session.connect()
    let recovered = try await send(next, replacement)
    #expect(recovered.decision != nil && model.state.decision == recovered.decision)
    #expect(!model.reconnecting && !hw.automatic && hw.writes == 2)
    model.stop()
    next.stopped?(session.stop(replacement))
    await waitUntil { next.invalidated }
    #expect(hw.automatic)
}

@Test @MainActor func menuReconnectsAgainAfterAnotherConfirmedSession() async throws {
    var links: [FakeLink] = []
    let model = Monitor(demo: true, demoLink: {
        let link = FakeLink()
        links.append(link)
        return link
    })
    model.start()
    for index in 0...2 {
        await model.readSample { thermalSample(67) }
        try #require(links.count == index + 1)
        let link = links[index]
        try await confirmFanCommand(model, link)
        #expect(link.updates == 1 && !model.reconnecting)
        if index < 2 {
            try await rejectForWatchdog(model, link)
            link.stopped?(Session.watchdogMessage)
        } else {
            model.stop()
            link.stopped?(nil)
        }
        await waitUntil { link.invalidated }
    }
    #expect(!model.state.enabled && !model.reconnecting)
}

@Test(arguments: ["off", "sleep", "quit", "sensor", "otherCopy"], ["handoff", "waiting", "replacement"])
@MainActor func menuReconnectCancellation(_ cause: String, _ phase: String) async throws {
    let prefs = try RelaunchPreferences()
    defer { prefs.clear() }
    let first = FakeLink(), next = FakeLink()
    var checks = 0
    let model = Monitor(demo: true, preferences: prefs.store,
                        demoLink: { first.lost == nil ? first : next }, waitingForFanWake: {
        checks += 1
        return phase == "waiting" && checks == 2
    })
    model.start()
    try await confirmFanCommand(model, first)
    try await rejectForWatchdog(model, first)
    if phase != "handoff" {
        first.stopped?(Session.watchdogMessage)
        await waitUntil { first.invalidated }
        await model.readSample { thermalSample(70) }
        #expect(model.waitingForFans == (phase == "waiting"))
        #expect((model.state.pending != nil) == (phase == "replacement"))
    }
    #expect(model.coolingRequested && model.reconnecting)
    switch cause {
    case "off": model.stop()
    case "sleep": model.suspend()
    case "quit": model.beginQuit()
    case "sensor": await model.readSample { nil }
    default: prefs.launch(FakeLink()).start()
    }
    if phase == "handoff" {
        first.stopped?(Session.watchdogMessage)
        await waitUntil { first.invalidated }
    } else if phase == "replacement" {
        let decision = Decision(baseline: 38, rpms: [2500])
        next.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
        await waitUntil { next.stopped != nil }
        next.stopped?(nil)
        await waitUntil { next.invalidated }
    }
    if cause == "sleep" { model.resume() }
    for _ in 0..<3 { await model.readSample { thermalSample(68) } }
    #expect(!model.coolingRequested && !model.reconnecting && !model.waitingForFans)
    #expect(first.updates == 2 && next.updates == (phase == "replacement" ? 1 : 0))
    if cause == "off" { #expect(model.error == nil) }
    model.beginQuit()
    model.willTerminate()
    #expect(!prefs.armed)
}

@Test(arguments: ["lost", "pressure", "unconfirmed", "manual", "missingGPU", "revoked", "staleRevoked", "nil"])
@MainActor func menuReconnectRequiresSafeHandoffAndPreflight(_ cause: String) async throws {
    let first = FakeLink(), next = FakeLink()
    var clock = ContinuousClock.now
    var checks = 0
    let model = Monitor(demo: true, demoLink: { first.lost == nil ? first : next }, now: { clock }, waitingForFanWake: {
        checks += 1
        if checks == 2 && cause == "manual" { throw FanControlError(0, "Manual", conflict: true) }
        return false
    })
    model.start()
    try await confirmFanCommand(model, first)
    if cause == "staleRevoked" {
        clock += .seconds(6)
        await model.readSample { thermalSample(68) }
    } else {
        try await rejectForWatchdog(model, first)
    }
    switch cause {
    case "lost": first.lost?()
    case "pressure": first.stopped?(Session.pressureMessage)
    case "unconfirmed": first.stopped?("Restore failed")
    case "revoked", "staleRevoked": first.stopped?(Session.revokedMessage)
    case "nil": first.stopped?(nil)
    default: first.stopped?(Session.watchdogMessage)
    }
    await waitUntil { first.invalidated }
    first.stopped?(nil) // A late success must not undo a failed handoff.
    await model.readSample {
        if cause == "missingGPU" { return Snapshot(temperatures: [.cpu: 63], fans: thermalSample(60).fans) }
        return thermalSample(67)
    }
    await model.readSample { thermalSample(68) }
    #expect(!model.state.enabled && !model.reconnecting && next.lost == nil)
    #expect(model.uncertain == (cause == "lost" || cause == "unconfirmed"))
    #expect(model.error != nil)
}

@Test(arguments: ["firstUpdate", "legacy", "suspended", "pressure", "busy", "manual", "pending", "inconsistent"])
@MainActor func menuReconnectRequiresConfirmedTimingFailure(_ cause: String) async throws {
    let first = FakeLink(), next = FakeLink()
    var clock = ContinuousClock.now
    let model = Monitor(demo: true, demoLink: { first.lost == nil ? first : next }, now: { clock })
    model.start()
    if cause != "firstUpdate" { try await confirmFanCommand(model, first) }
    await model.readSample { thermalSample(68) }
    let reply = try #require(first.reply)
    if cause == "pending" {
        clock += .seconds(6)
        await model.readSample { thermalSample(69) }
    }
    let reason: Session.StopReason? = switch cause {
    case "legacy": nil
    case "suspended": .suspended
    case "pressure": .thermalPressure
    case "busy": .busy
    default: .watchdog
    }
    let inconsistent = cause == "inconsistent"
    let failure = ControlReply(decision: inconsistent ? Decision(baseline: 38, rpms: [2500]) : nil,
                               error: inconsistent ? nil : Session.revokedMessage,
                               conflictingFan: cause == "manual" ? 0 : nil, stopReason: reason)
    reply(try JSONEncoder().encode(failure))
    await waitUntil { first.stopped != nil }
    #expect(!model.reconnecting)
    first.stopped?(Session.watchdogMessage)
    await waitUntil { first.invalidated }
    await model.readSample { thermalSample(67) }
    #expect(!model.state.enabled && !model.reconnecting && next.lost == nil)
}

@Test @MainActor func menuStaleSamplesDisarm() async throws {
    var instant = ContinuousClock.now
    let model = Monitor(demo: true, now: { instant })
    let link = FakeLink()
    model.connect(link)
    model.update()
    let decision = Decision(baseline: 37, rpms: [2200])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    await waitUntil { model.state.decision != nil }
    instant += .seconds(6)
    await model.readSample { thermalSample(95) }
    #expect(!model.state.enabled)
    #expect(model.error != nil)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    for _ in 0..<4 { await model.readSample { thermalSample(60) } }
    #expect(!model.state.enabled)
}

@Test @MainActor func menuFreshConnectionAndOwnershipAfterHandoff() async {
    let first = FakeLink()
    let next = FakeLink()
    let model = Monitor(demo: true, demoLink: { next })
    let initial = model.preflightToken
    model.connect(first)
    #expect(model.preflightToken == nil)
    await model.readSample { thermalSample(94) }
    #expect(model.preflightToken == nil)
    model.stop()
    first.stopped?(nil)
    await waitUntil { first.invalidated }
    #expect(model.preflightToken != nil && model.preflightToken != initial)
    for _ in 0..<3 { await model.readSample { thermalSample(63) } }
    #expect(!model.state.enabled)
    model.start()
    #expect(model.preflightToken != nil)
    #expect(next.updates == 0)
    await model.readSample { thermalSample(63) }
    #expect(model.preflightToken == nil)
    #expect(next.updates == 1)
    #expect(first.updates == 1)
    model.stop()
    next.stopped?(nil)
    await waitUntil { next.invalidated }
}

@Test(arguments: [Session.revokedMessage, Session.pressureMessage])
@MainActor func menuRevokedSessionDisarmsAfterConfirmedHandoff(_ reason: String) async {
    let link = FakeLink()
    let model = Monitor(demo: true)
    model.connect(link)
    await model.readSample { thermalSample(92) }
    model.stop()
    link.stopped?(reason)
    await waitUntil { link.invalidated }
    #expect(!model.state.enabled)
    #expect(!model.uncertain)
    #expect(model.error == reason)
    #expect(model.preflightToken != nil)
    for _ in 0..<4 { await model.readSample { thermalSample(63) } }
    #expect(!model.state.enabled)
    await model.readSample { thermalSample(92) }
    model.start()
    #expect(model.state.enabled)
    var warned = false
    let quit = await model.shouldQuit {
        warned = true
        return false
    }
    #expect(quit)
    #expect(!warned)
}

@Test(arguments: ["Invalid cooling settings.", "Incompatible cooling request. Update Fanato before trying again."])
@MainActor func menuVersionedRequestCannotActivateOlderHelper(_ message: String) async throws {
    let model = Monitor(demo: true)
    model.settings.setTarget(75)
    model.settings.setFullSpeed(92)
    let link = FakeLink()
    model.connect(link)
    model.update()
    let request = try #require(link.request)
    let payload = try JSONDecoder().decode(CoolingRequest.self, from: request)
    #expect(payload.version == CoolingRequest.currentVersion)
    #expect(payload.settings == model.settings)
    #expect(payload.settings.fullSpeed == 92)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Settings.self, from: request) }
    let rejected = ControlReply(decision: nil, error: message)
    link.reply?(try JSONEncoder().encode(rejected))
    await waitUntil { model.stopping }
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    #expect(model.error == "Restart your Mac to load the updated cooling helper. Monitoring only.")
    #expect(!model.state.enabled)
    #expect(link.updates == 1)
}

@Test @MainActor func menuSlowUpdateSkipsPollThenAcceptsReply() async throws {
    let model = Monitor(demo: true)
    let link = FakeLink()
    model.connect(link)
    await model.readSample { thermalSample(60) }
    await model.readSample { thermalSample(62) }
    #expect(link.updates == 1)
    #expect(!model.stopping)
    let decision = Decision(baseline: 35, rpms: [2300])
    link.reply?(try JSONEncoder().encode(ControlReply(decision: decision, error: nil)))
    await waitUntil { model.state.decision != nil }
    await model.readSample { thermalSample(63) }
    #expect(link.updates == 2)
    model.stop()
    link.stopped?(nil)
    await waitUntil { link.invalidated }
}

@Test @MainActor func menuUnsafePollDuringUpdateDisarms() async throws {
    for reading in [Snapshot(temperatures: [.cpu: 90], fans: thermalSample(60).fans), nil] {
        let model = Monitor(demo: true)
        let link = FakeLink()
        model.connect(link)
        model.update()
        await model.readSample { reading }
        #expect(model.stopping)
        #expect(!model.state.enabled)
        #expect(link.updates == 1)
        let late = ControlReply(decision: nil, error: "Late reply")
        link.reply?(try JSONEncoder().encode(late))
        link.stopped?(nil)
        await waitUntil { link.invalidated }
        for _ in 0..<4 { await model.readSample { thermalSample(60) } }
        #expect(!model.state.enabled)
        #expect(model.error?.contains("unavailable") == true)
    }
}

@Test @MainActor func menuReadFailureIsRetainedUntilFreshStart() async {
    struct ReadError: LocalizedError {
        var errorDescription: String? { "Invalid sensor Tp0g." }
    }
    #expect(Monitor.sensorLogReason(ReadError()) == "Sensor read failed.")
    let link = FakeLink()
    let model = Monitor(demo: true)
    model.connect(link)
    await model.readSample { throw ReadError() }
    #expect(model.error == "Invalid sensor Tp0g.")
    #expect(model.notice == nil)
    #expect(model.stopping)
    link.stopped?(nil)
    await waitUntil { link.invalidated }
    await model.readSample { thermalSample(65) }
    #expect(!model.state.enabled)
    #expect(model.error == "Invalid sensor Tp0g.")
    await model.readSample { thermalSample(96) }
    #expect(model.notice == nil)
    model.start()
    #expect(model.error == nil)
    #expect(model.state.enabled)
}

@Test @MainActor func menuGroupSummariesUseEligibleReadingsOnly() {
    let data = Diagnostics(temperatures: [
        TemperatureReading(key: "Tp01", group: .cpu, celsius: 55),
        TemperatureReading(key: "Tp05", group: .cpu, celsius: 95),
        TemperatureReading(key: "Te04", group: .cpu, celsius: 40),
        TemperatureReading(key: "Tp0a", group: .cpu, celsius: nil),
        TemperatureReading(key: "Tg05", group: .gpu, celsius: 0),
        TemperatureReading(key: "Tg09", group: .gpu, celsius: 110, type: "sp78"),
        TemperatureReading(key: "TB0T", group: nil, celsius: 99)
    ], fans: [])
    #expect(data.average(.cpu) == 75)
    #expect(data.peak(.cpu)?.key == "Tp05")
    #expect(data.groupReport(.cpu) == "CPU average 75.0 °C · Peak Tp05 95.0 °C")
    #expect(data.average(.gpu) == nil)
    #expect(data.peak(.gpu) == nil)
    #expect(data.groupReport(.gpu) == "GPU average Unavailable")
}

@Test func menuDiagnosticsClassifiesSearchesAndCopiesBothRoles() throws {
    let data = Diagnostics.demo
    #expect(data.average(.cpu) == 62)
    #expect(data.average(.gpu) == 49)
    #expect(data.sections(matching: "").map(\.id) == [
        "CPU performance", "CPU efficiency", "GPU", "Battery", "Other"
    ])
    func keys(_ query: String) -> [String] {
        data.sections(matching: query).flatMap(\.rows).map(\.key)
    }
    #expect(keys(" cpu Performance ") == ["Tp01", "Tp00", "Tp1B"])
    #expect(keys("bank 2") == ["Tp1B"])
    #expect(keys("Peak only") == ["Tp00"])
    #expect(keys("sp78") == ["TB0T"])
    #expect(keys("unknown").isEmpty)
    let primary = try #require(data.sections(matching: "Tp01").first?.rows.first)
    #expect(primary.report.contains("Average"))
    #expect(!primary.highPeak)
    let secondary = try #require(data.sections(matching: "Tp00").first?.rows.first)
    let report = secondary.report
    for field in ["CPU performance", "Bank 1", "Tp00", "63.2 °C", "Peak only"] {
        #expect(report.contains(field))
    }
    #expect(!report.contains("Full speed"))
    #expect(!report.contains("Threshold reached"))
    let peak = TemperatureReading(key: "Tp00", group: .cpu, celsius: 100)
    #expect(peak.report.contains("Threshold reached"))
    #expect(!TemperatureReading(key: "Tp01", group: .cpu, celsius: 99.9).highPeak)
    #expect(!TemperatureReading(key: "TB0T", group: nil, celsius: 102).highPeak)
}

@Test func menuDetectsInactiveBankOnlyOnCompleteScan() {
    let rows = [
        TemperatureReading(key: "Tp01", group: .cpu, celsius: 0),
        TemperatureReading(key: "Tp05", group: .cpu, celsius: 4.6),
        TemperatureReading(key: "Tp0G", group: .cpu, celsius: 5.3),
        TemperatureReading(key: "Tp10", group: .cpu, celsius: 60),
        TemperatureReading(key: "Tp1E", group: .cpu, celsius: 62),
        TemperatureReading(key: "Tp1F", group: .cpu, celsius: 64)
    ]
    let data = Diagnostics(temperatures: rows, fans: [])
    #expect(data.temperatures.prefix(3).allSatisfy { $0.status == "Inactive bank" && !$0.included })
    #expect(data.average(.cpu) == 62)
    let partial = Diagnostics(temperatures: rows, fans: [], partialScan: true)
    #expect(!partial.temperatures.contains { $0.status == "Inactive bank" })
}
