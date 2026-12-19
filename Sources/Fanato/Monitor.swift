import AtoUpdates
import Darwin
import FanatoCore
import OSLog
import ServiceManagement
import Security
import SwiftUI

private actor Reader {
    private var hardware: SMCHardware?

    private func source() throws -> SMCHardware {
        let source = try hardware ?? SMCHardware()
        hardware = source
        return source
    }

    func sample() throws -> Snapshot {
        do {
            return try source().snapshot()
        } catch {
            // Keep learned probes through an idle GPU poll. Rediscovery
            // could otherwise drop a previously measured sensor.
            if !SMCHardware.canWaitForGPU(error) { hardware = nil }
            throw error
        }
    }

    // A fan mode conflict must not reset learned temperature sensor history.
    func waitingForFanWake() throws -> Bool { try source().waitingForFanWake() }
}

@MainActor protocol HelperLink {
    var proxy: FanatoXPC? { get }
    func activate(onLoss: @escaping @Sendable () -> Void)
    func invalidate()
}

extension NSXPCConnection: HelperLink {
    var proxy: FanatoXPC? { remoteObjectProxy as? FanatoXPC }

    func activate(onLoss: @escaping @Sendable () -> Void) {
        interruptionHandler = onLoss
        invalidationHandler = onLoss
        resume()
    }
}

private extension Decision {
    var maximumCoolingReason: String? {
        guard let trace, !trace.fans.isEmpty, rpms == trace.fans.map(\.maximumRPM) else { return nil }
        // Older helpers used fullPeak for lower, configurable thresholds.
        // Confirm both the rule and its readings before attributing a command.
        if trace.fans.allSatisfy({ $0.reasons.contains(.fullPeak) }) {
            let peak = max(trace.cpuPeak, trace.gpuPeak)
            guard peak >= Controller.peakOverride else { return nil }
            let cpu = trace.cpuPeak >= trace.gpuPeak
            let key = (cpu ? trace.cpuHottestKey : trace.gpuHottestKey).map { " (\($0))" } ?? ""
            return "\(cpu ? "CPU" : "GPU") peak\(key) at \(String(format: "%.1f", peak)) °C. Maximum cooling."
        }
        let mean = max(trace.cpuMean, trace.gpuMean)
        guard trace.fans.allSatisfy({ $0.reasons.contains(.fullAverage) }),
              mean >= trace.settings.fullSpeed else { return nil }
        let group = trace.cpuMean >= trace.gpuMean ? "CPU" : "GPU"
        return "\(group) average at \(String(format: "%.1f", mean)) °C. Maximum cooling."
    }
}

enum AppLocation: String {
    case applications = "Applications"
    case readOnly = "Read-only volume (possible disk image)"
    case unknownVolume = "Mounted volume (access unknown)"
    case translocated = "Translocated"
    case other = "Other"

    var needsInstallation: Bool { self == .readOnly || self == .translocated || self == .unknownVolume }

    static func current() -> Self {
        let bundle = Bundle.main.bundleURL
        let values = try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return Self(bundle: bundle, readOnly: values?.volumeIsReadOnly)
    }

    private static func volumeReadOnly(_ bundle: URL) -> Bool? {
        var info = statfs()
        guard statfs(bundle.path, &info) == 0 else { return nil }
        return info.f_flags & UInt32(MNT_RDONLY) != 0
    }

    // Keep only the category. A writable external drive can also be under /Volumes.
    init(bundle: URL, readOnly: Bool?, fallback: (URL) -> Bool? = AppLocation.volumeReadOnly) {
        let path = bundle.pathComponents
        if let index = path.lastIndex(of: "AppTranslocation"),
           path.count > index + 3, UUID(uuidString: path[index + 1]) != nil, path[index + 2] == "d" {
            self = .translocated
            return
        }
        let volumeReadOnly = readOnly ?? fallback(bundle)
        if volumeReadOnly == true { self = .readOnly }
        else if volumeReadOnly == nil && path.starts(with: ["/", "Volumes"]) { self = .unknownVolume }
        else { self = path.starts(with: ["/", "Applications"]) ? .applications : .other }
    }
}

enum SignatureCheck: Equatable {
    enum Stage: String {
        case copySelf = "SecCodeCopySelf"
        case createRequirement = "SecRequirementCreateWithString"
        case checkValidity = "SecCodeCheckValidity"
    }

    case demo, verified
    case failed(Stage, OSStatus)

    var warning: String? {
        guard case .failed(_, let status) = self else { return nil }
        return status == errSecCSUnsigned ? "This copy of Fanato is unsigned."
            : "Fanato couldn’t verify its Ato signature."
    }

    var report: String {
        switch self {
        case .demo: "Signature check skipped in demo mode"
        case .verified: "Ato signature verified"
        case .failed(let stage, let status):
            "\(warning ?? "")\n\(stage.rawValue) · OSStatus \(status)"
        }
    }
}

@MainActor @Observable final class Monitor {
    private static let log = Logger(subsystem: FanatoID.app, category: "cooling")
    let demo: Bool
    let location: AppLocation
    private let checkSignature: @MainActor () -> SignatureCheck
    private(set) var signature: SignatureCheck
    var signed: Bool { signature == .verified }
    var canUseHelper: Bool { signed && !location.needsInstallation }
    var installationAdvice: String? {
        guard location.needsInstallation else { return nil }
        if let warning = signature.warning {
            return warning + " Don’t install this copy. Download a fresh release from the official link in Diagnostics."
        }
        return "Quit Fanato, drag it to the Applications folder in Finder, eject the disk image if mounted, then open Fanato from Applications."
    }
    @ObservationIgnored private(set) lazy var updates: UpdateModel = {
        let owner = "ato-sw", repository = "fanato"
        let installer = SparkleInstaller(
            owner: owner, repository: repository, archiveName: { "Fanato-\($0).dmg" },
            prepareForRelaunch: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.prepareForUpdate()
            },
            relaunchCancelled: { [weak self] in self?.cancelUpdateRestart() }
        )
        return UpdateModel(owner: owner, repository: repository, installer: installer,
                           isDemo: demo || location.needsInstallation)
    }()
    private let preferences: UserDefaults?
    let coolingLog: CoolingLog?
    @ObservationIgnored private var logEpoch = UUID()
    @ObservationIgnored private var lastMonitorLog: (time: ContinuousClock.Instant, reason: CoolingLogEntry.Reason?)?
    var logCoolingData: Bool {
        didSet {
            guard oldValue != logCoolingData else { return }
            preferences?.set(logCoolingData, forKey: "logCoolingData")
            logEpoch = UUID()
            lastMonitorLog = nil
            coolingLog?.record(.init(logCoolingData ? .enabled : .disabled, session: session, settings: settings))
        }
    }
    var helperDetailUnavailable: Bool {
        state.decision.map { $0.trace == nil } ?? false
    }
    var showTemperature: Bool {
        didSet { preferences?.set(showTemperature, forKey: "showTemperature") }
    }
    var statusTemperature: StatusTemperature? {
        guard showTemperature else { return nil }
        let sensor = settings.sensor
        return StatusTemperature(sensor: sensor, average: sample?.temperatures[sensor])
    }
    var settings: FanatoCore.Settings {
        didSet {
            if demo && connection == nil && state.enabled { update() }
            preferences?.set(try? JSONEncoder().encode(settings), forKey: "settings")
        }
    }
    var baseline: Double? {
        state.baseline(for: settings.sensor)
    }

    private(set) var sample: Snapshot?
    private(set) var state = MenuState()
    private(set) var blocker: String?
    private var idleWithInactiveGPU = false
    var canRequestCooling: Bool {
        !location.needsInstallation && ((sample != nil && blocker == nil) || idleWithInactiveGPU)
    }
    var notice: String? {
        if waitingForGPU {
            return "All fans report Auto. macOS controls cooling until GPU readings return and Fanato confirms Auto again."
        }
        if waitingForFans && idleWithInactiveGPU {
            return "GPU temperature unavailable. macOS controls cooling until the GPU reports a valid temperature and all fans report Auto."
        }
        if let blocker { return error?.contains(blocker) == true ? nil : blocker }
        if waitingForFans {
            return "macOS controls cooling until all fans report Auto. They may stay idle even above your target."
        }
        // The app's readings and settings can both change during a helper call.
        return state.decision?.maximumCoolingReason
    }
    let diagnosticsReader = DiagnosticsReader()
    // Only offer manual-mode advice for scans wholly outside a Fanato session.
    private(set) var preflightToken: UUID? = UUID()
    var showingDiagnostics = false
    static let manualAdvice = "Check fan modes in Diagnostics. Return any manual fans to Auto and quit other fan utilities before retrying."
    private(set) var status: SMAppService.Status = .notRegistered
    private(set) var error: String?
    private(set) var stopping = false
    // In-memory only, from the interruption through the first new decision.
    private(set) var reconnecting = false
    var coolingRequested: Bool { state.enabled || resumePending || reconnecting }
    @ObservationIgnored private var activity: NSObjectProtocol?
    private(set) var uncertain = false
    private var service: SMAppService { .daemon(plistName: FanatoID.helper + ".plist") }
    private let read: @MainActor () async throws -> Snapshot?
    private let waitingForFanWake: @MainActor () async throws -> Bool
    // A switch-off and restart can occur within one read, before a session exists.
    private var startRequest: UUID?
    private enum PreflightWait { case fans, gpu }
    private var preflightWait: PreflightWait?
    var waitingForFans: Bool { preflightWait == .fans }
    var waitingForGPU: Bool { preflightWait == .gpu }
    private let demoLink: (@MainActor () -> HelperLink)?
    private let helperTimeout: Duration
    private let readTimeout: Duration
    private let now: @MainActor () -> ContinuousClock.Instant
    private var heartbeat: ContinuousClock.Instant?
    private var freshness: Task<Void, Never>?
    private var replyTimeout: Task<Void, Never>?
    private var generation: UUID?
    private var quitting = false
    private var restartingForUpdate = false
    private static let resumeKey = "resumeAdaptiveCooling"
    private static let resumeOwnerKey = "resumeAdaptiveCoolingOwner"
    private var resumeOwner: String?
    private enum Relaunch: Equatable {
        case none
        case pending                    // Consumed a prior clean exit, waiting for preflight.
        case restoring                  // Waiting for the fans or the first decision.
        case handingOff(MenuState.Request?) // A queued update must also succeed.
        case cleanExit                  // Only applicationWillTerminate can persist this.
    }
    private var relaunch = Relaunch.none
    var resumePending: Bool { relaunch == .pending }
    private var poll: Task<Void, Never>?
    private var connection: HelperLink?
    private var session: UUID?

    init(demo: Bool, helperTimeout: Duration = .seconds(5), readTimeout: Duration = .seconds(2),
         preferences: UserDefaults? = nil, coolingLog: CoolingLog? = nil,
         demoLink: (@MainActor () -> HelperLink)? = nil,
         location: AppLocation? = nil,
         checkSignature: @escaping @MainActor () -> SignatureCheck = Monitor.verifySignature,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         waitingForFanWake: (@MainActor () async throws -> Bool)? = nil,
         read: (@MainActor () async throws -> Snapshot?)? = nil) {
        let reader = Reader()
        self.read = read ?? { try await reader.sample() }
        self.waitingForFanWake = waitingForFanWake ?? {
            if demo { return false }
            return try await reader.waitingForFanWake()
        }
        self.demoLink = demoLink
        self.helperTimeout = helperTimeout
        self.readTimeout = readTimeout
        self.now = now
        self.demo = demo
        let launchLocation: AppLocation = demo ? .other : (location ?? .current())
        self.location = launchLocation
        self.checkSignature = checkSignature
        signature = demo ? .demo : checkSignature()
        // A temporary copy must not consume the installed app's saved cooling session.
        let store = launchLocation.needsInstallation ? nil : (preferences ?? (demo ? nil : UserDefaults.standard))
        self.preferences = store
        let writer = launchLocation.needsInstallation ? nil : (coolingLog ?? (demo ? nil : CoolingLog()))
        self.coolingLog = writer
        logCoolingData = writer != nil && store?.bool(forKey: "logCoolingData") == true
        let saved = store?.data(forKey: "settings")
        settings = MenuState.preferences(saved)
        showTemperature = store?.bool(forKey: "showTemperature") ?? false
        if demo {
            sample = Snapshot(temperatures: [.cpu: 62, .gpu: 49], fans: [
                Fan(id: 0, rpm: 2410, minimum: 1200, maximum: 5800),
                Fan(id: 1, rpm: 2280, minimum: 1200, maximum: 5800)
            ], hottestKeys: [.cpu: "Tp01", .gpu: "Tg0X"], peaks: [.cpu: 65.3, .gpu: 53.5])
        }
        // Demo and audit copies never consume a real launch preference.
        // Tests can exercise the lifecycle with an isolated store and fake link.
        if let store, !demo || demoLink != nil, let marker = store.object(forKey: Self.resumeKey) {
            store.removeObject(forKey: Self.resumeKey)
            // An automatic start must use the exact saved settings. The
            // normal preferences loader can otherwise fall back to defaults.
            if let flag = marker as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue,
               !store.bool(forKey: Self.resumeKey), let saved,
               let known = try? JSONDecoder().decode(FanatoCore.Settings.self, from: saved),
               known.isValid, known == settings, canRelaunch {
                claimRelaunch()
                relaunch = .pending
                startRequest = UUID()
            }
        }
    }

    private var canRelaunch: Bool {
        demo ? (demoLink != nil && preferences != nil) : (canUseHelper && service.status == .enabled)
    }

    // A second copy may take over while this one drains logs after handoff.
    // Only the most recent session can save settings and arm the next launch.
    private var ownsRelaunch: Bool {
        guard let resumeOwner else { return false }
        return preferences?.string(forKey: Self.resumeOwnerKey) == resumeOwner
    }

    private func claimRelaunch() {
        guard !demo || demoLink != nil, let preferences else { return }
        let owner = UUID().uuidString
        resumeOwner = owner
        preferences.set(owner, forKey: Self.resumeOwnerKey)
        preferences.removeObject(forKey: Self.resumeKey)
    }

    private func clearSavedRelaunch() {
        guard !demo || demoLink != nil, resumeOwner == nil || ownsRelaunch else { return }
        preferences?.removeObject(forKey: Self.resumeKey)
        preferences?.removeObject(forKey: Self.resumeOwnerKey)
        resumeOwner = nil
    }

    private func record(_ event: CoolingLogEntry.Event, reason: CoolingLogEntry.Reason? = nil,
                        latencyMS: Double? = nil) {
        guard logCoolingData else { return }
        coolingLog?.record(.init(event, session: session, settings: settings, sample: sample,
                                 latencyMS: latencyMS, reason: reason))
    }

    // Keep context before and after control. Capture faults and recoveries
    // immediately, without duplicating repeated readings or decision records.
    private func recordMonitoring(reason: CoolingLogEntry.Reason?) {
        guard logCoolingData, session == nil, !state.enabled || preflightWait != nil else { return }
        let time = now()
        if let lastMonitorLog, lastMonitorLog.reason == reason,
           time - lastMonitorLog.time < .seconds(10) { return }
        lastMonitorLog = (time, reason)
        let waiting = preflightWait != nil && (reason == nil || reason == .sensor)
        let event: CoolingLogEntry.Event = waiting ? .waiting : (reason == nil ? .monitor : .failure)
        record(event, reason: reason)
    }

    private static func requirement(_ id: String) -> String {
        "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(FanatoID.team)\""
    }

    private static func verifySignature() -> SignatureCheck {
        var code: SecCode?
        var requirement: SecRequirement?
        let rule = Self.requirement(FanatoID.app) as CFString
        let copy = SecCodeCopySelf([], &code)
        guard copy == errSecSuccess, let code else { return .failed(.copySelf, copy) }
        let create = SecRequirementCreateWithString(rule, [], &requirement)
        guard create == errSecSuccess, let requirement else { return .failed(.createRequirement, create) }
        let validity = SecCodeCheckValidity(code, [], requirement)
        return validity == errSecSuccess ? .verified : .failed(.checkValidity, validity)
    }

    func retryVerification() {
        guard !demo, !quitting, case .failed = signature else { return }
        signature = checkSignature()
        if canUseHelper { status = service.status }
    }

    func resume() {
        guard !demo, !quitting, poll == nil else { return }
        poll = Task {
            while !Task.isCancelled {
                let started = ContinuousClock.now
                let pending = state.pending
                await readSample(read)
                // If an acknowledgement outlasts a poll, leave room for the
                // next hardware transaction before the six-second watchdog.
                let skipped = pending != nil && state.pending == pending
                // Count the read against the active poll interval. Keep a
                // minimum pause even after a slow read, never catch up in bursts.
                let earliest = ContinuousClock.now + .milliseconds(500)
                let next = session == nil ? ContinuousClock.now + .seconds(2) : started + .seconds(2)
                try? await Task.sleep(until: skipped ? earliest : max(earliest, next), clock: .continuous)
            }
        }
    }

    // The SMC call can block even if its task is cancelled. Never race another
    // read against it. Expire the display and session independently instead.
    func readSample(_ load: @MainActor () async throws -> Snapshot?) async {
        let token = UUID()
        let readingSession = session
        let request = startRequest
        generation = token
        let deadline = ContinuousClock.now + readTimeout
        freshness = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            expire(token)
        }
        let reading: Snapshot?
        var readFailure: (any Error)?
        do {
            reading = try await load()
        } catch {
            reading = nil
            readFailure = error
        }
        guard generation == token else { return }
        // Both reads share a deadline. Also check an inactive GPU while
        // monitoring so the switch can request a fresh preflight at idle.
        let inactiveGPU = readFailure.map(SMCHardware.canWaitForGPU) ?? false
        var wake: Result<Bool, Error>?
        if request == startRequest, session == nil,
           (request != nil && MenuState.blocker(reading, hot: false) == nil) ||
           (inactiveGPU && (!demo || demoLink != nil)) {
            if inactiveGPU {
                // A mode read may stall. Invalidate the display and clean
                // relaunch eligibility as soon as the poll fails.
                sample = nil
                blocker = readFailure?.localizedDescription
                idleWithInactiveGPU = false
            }
            do { wake = .success(try await waitingForFanWake()) }
            catch { wake = .failure(error) }
        }
        guard generation == token else { return }
        freshness?.cancel()
        freshness = nil
        guard ContinuousClock.now < deadline else {
            expire(token)
            return
        }
        generation = nil
        sample = reading
        let thermal = ProcessInfo.processInfo.thermalState
        let hot = !demo && (thermal == .serious || thermal == .critical)
        let pressure = hot && (reading != nil || inactiveGPU)
        blocker = hot && inactiveGPU ? Session.pressureMessage :
            readFailure?.localizedDescription ?? MenuState.blocker(reading, hot: hot)
        idleWithInactiveGPU = inactiveGPU && !hot && !uncertain && (try? wake?.get()) == true
        if canUseHelper { status = service.status }
        if resumePending {
            relaunch = .restoring
            state.start()
        }
        let fault: CoolingLogEntry.Reason? = blocker == nil ? nil : (pressure ? .thermalPressure : .sensor)
        // A bad reading while the previous connection is handing off must
        // cancel a reconnect, even though the session itself is already off.
        guard state.enabled || reconnecting else {
            if inactiveGPU, !hot, case .failure(let error) = wake {
                blocker = error.localizedDescription
                recordMonitoring(reason: SMCHardware.conflictingFan(error) == nil ? .hardware : .manualMode)
                return
            }
            recordMonitoring(reason: fault)
            return
        }
        let checkIdle = inactiveGPU && startRequest != nil && session == nil && !hot && !reconnecting
        guard (blocker == nil && reading != nil) || checkIdle else {
            stop(blocker, reason: fault ?? .sensor, logReason: pressure ? nil : readFailure.map(Self.sensorLogReason))
            return
        }
        guard demo || status == .enabled else {
            stop("The cooling helper is no longer enabled.", reason: .helperUnavailable)
            return
        }
        guard !stopping, session == readingSession else { return }
        if let startRequest {
            guard request == startRequest, let wake else { return }
            finishPreflight(wake)
            return
        }
        // Never send a command on a possibly expired connection. An
        // outstanding update could have failed for a non-timing reason.
        if let heartbeat, now() - heartbeat >= .seconds(6) {
            interrupt("Cooling monitoring timed out. Turn adaptive cooling on again.", reason: .stale)
            return
        }
        update()
    }

    // Only the hardware reader's typed sensor faults are safe for public logs.
    static func sensorLogReason(_ error: any Error) -> String {
        SMCHardware.sensorLogReason(error) ?? "Sensor read failed."
    }

    private func expire(_ token: UUID) {
        guard generation == token else { return }
        generation = nil
        sample = nil
        idleWithInactiveGPU = false
        blocker = "Sensor readings timed out."
        recordMonitoring(reason: .readTimeout)
        stop(blocker, reason: .readTimeout)
    }

    // Called synchronously from the termination delegate so a queued sensor
    // read cannot start cooling while the app is already closing.
    func beginQuit() {
        guard !quitting else { return }
        quitting = true
        if reconnecting {
            relaunch = .none
        } else if blocker == nil && (resumePending || (waitingForFans && !uncertain)) {
            // A pending relaunch or confirmed idle wait has no fans to release.
            relaunch = .cleanExit
        } else if state.enabled, !uncertain, session != nil, let heartbeat, now() - heartbeat < .seconds(6),
                  state.decision != nil || relaunch == .restoring {
            relaunch = .handingOff(state.pending)
        } else {
            relaunch = .none
        }
        cancelPolling()
        stop(reason: .quit)
    }

    func shouldQuit(confirm: () -> Bool) async -> Bool {
        beginQuit()
        while stopping { try? await Task.sleep(for: .milliseconds(25)) }
        if !uncertain || confirm() { return true }
        relaunch = .none
        quitting = false
        resume()
        return false
    }

    // Sparkle calls this after extraction. Keep cooling active throughout the
    // download, then use the same confirmed handoff as a clean user quit.
    func prepareForUpdate() async throws {
        guard !quitting else { throw CancellationError() }
        guard await shouldQuit(confirm: { false }) else { throw UnconfirmedHandoff() }
        restartingForUpdate = true
    }

    var updateBlocker: String? { uncertain ? UnconfirmedHandoff().errorDescription : nil }

    private struct UnconfirmedHandoff: LocalizedError {
        var errorDescription: String? {
            "Update blocked. Wait until all fans show Auto in Diagnostics. Then quit and reopen Fanato to try again."
        }
    }

    func cancelUpdateRestart() {
        guard restartingForUpdate else { return }
        restartingForUpdate = false
        relaunch = .none
        quitting = false
        resume()
    }

    func willTerminate() {
        guard quitting, relaunch == .cleanExit, session == nil, !stopping, !uncertain,
              !state.enabled, settings.isValid, canRelaunch, ownsRelaunch, let preferences,
              let data = try? JSONEncoder().encode(settings) else { return }
        relaunch = .none
        // The initial defaults may never have been edited.
        preferences.set(data, forKey: "settings")
        preferences.set(true, forKey: Self.resumeKey)
    }

    func suspend() {
        cancelPolling()
        stop("Cooling stopped for sleep. Turn adaptive cooling on again to restart.", reason: .sleep)
    }

    private func cancelPolling() {
        generation = nil
        freshness?.cancel()
        freshness = nil
        poll?.cancel()
        poll = nil
        idleWithInactiveGPU = false
        if !demo { sample = nil }
    }

    func register() {
        guard canUseHelper, !demo else { return }
        error = nil
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            do { try service.register() }
            catch { self.error = error.localizedDescription }
        }
        status = service.status
    }

    func start() {
        guard !quitting, !stopping, !state.enabled, !resumePending else { return }
        guard demo || (canUseHelper && service.status == .enabled), canRequestCooling else {
            clearSavedRelaunch()
            return
        }
        error = nil
        state.start()
        if demo && demoLink == nil {
            update()
            return
        }
        claimRelaunch()
        startRequest = UUID()
    }

    private func finishPreflight(_ wake: Result<Bool, Error>) {
        guard preferences == nil || ownsRelaunch else {
            stop("Another copy of Fanato requested cooling.", reason: .busy)
            return
        }
        guard settings.isValid else {
            stop("Invalid cooling settings.", reason: .invalidInput)
            return
        }
        switch wake {
        case .success(false) where blocker == nil && sample != nil:
            if let demoLink {
                connect(demoLink())
            } else {
                let link = NSXPCConnection(machServiceName: FanatoID.helper, options: .privileged)
                link.remoteObjectInterface = NSXPCInterface(with: FanatoXPC.self)
                link.setCodeSigningRequirement(Self.requirement(FanatoID.helper))
                connect(link)
            }
            update()
        case _ where uncertain:
            // A failed handoff may have left our own fans in manual mode.
            // Only a positive Auto check permits a new attempt.
            stop("Fan control is unconfirmed. Check Diagnostics and wait for all fans to show Auto before retrying.",
                 reason: .handoffUnconfirmed)
        case .failure(let error):
            if let fan = SMCHardware.conflictingFan(error) {
                stop("Fan \(fan + 1) was already in manual mode. " + Self.manualAdvice, reason: .manualMode)
            } else {
                stop(error.localizedDescription, reason: .hardware, logReason: "Fan mode check failed.")
            }
        case .success(false) where preflightWait == nil:
            // Only this request's confirmed idle wait may outlast fan wake.
            stop(blocker.map { $0 + " Turn adaptive cooling on again when readings return." }, reason: .sensor)
        case .success(let idle):
            if preflightWait == nil { lastMonitorLog = nil }
            preflightWait = idle ? .fans : .gpu
            recordMonitoring(reason: blocker == nil ? nil : .sensor)
        }
    }

    func connect(_ link: HelperLink) {
        startRequest = nil
        preflightWait = nil
        let id = UUID()
        session = id
        preflightToken = nil
        let lost: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.finish(id, failure: "Lost contact with the helper.", reason: .lost) }
        }
        link.activate(onLoss: lost)
        connection = link
        if !demo {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Monitor adaptive fan control")
        }
        heartbeat = now()
        state.start()
        lastMonitorLog = nil
        record(.start, reason: reconnecting ? .reconnect : (relaunch == .restoring ? .relaunch : nil))
    }

    func update() {
        guard startRequest == nil, let token = state.beginUpdate(for: settings.sensor) else { return }
        if demo && connection == nil {
            state.complete(token, decision: Decision(baseline: settings.sensor == .cpu ? 38 : 34, rpms: [2410, 2280]))
            return
        }
        guard let data = try? JSONEncoder().encode(CoolingRequest(settings: settings)),
              let proxy = connection?.proxy else {
            stop("Cannot reach the helper.", reason: .helperUnavailable)
            return
        }
        let deadline = ContinuousClock.now + helperTimeout
        replyTimeout = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            if state.pending == token { stop("The cooling helper timed out.", reason: .helperTimeout) }
        }
        let sent = now()
        heartbeat = sent
        // The picker, thresholds and app sample can all change during XPC.
        let requestEpoch = logCoolingData ? logEpoch : nil
        let requestSettings = settings
        let requestSample = sample
        let thermal = ProcessInfo.processInfo.thermalState
        proxy.update(data) { @Sendable [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                if self.relaunch == .handingOff(token) {
                    // Stop is queued behind this update. Its reply alone does
                    // not tell us whether the last update was accepted.
                    let reply = try? JSONDecoder().decode(ControlReply.self, from: data)
                    let accepted = ContinuousClock.now < deadline && reply?.decision != nil &&
                        reply?.error == nil && reply?.conflictingFan == nil && reply?.stopReason == nil
                    self.relaunch = accepted ? .handingOff(nil) : .none
                    return
                }
                guard self.state.pending == token else { return }
                self.replyTimeout?.cancel()
                guard ContinuousClock.now < deadline else {
                    self.stop("The cooling helper timed out.", reason: .helperTimeout)
                    return
                }
                let reply = try? JSONDecoder().decode(ControlReply.self, from: data)
                let reason = reply?.stopReason.flatMap(CoolingLogEntry.Reason.init(rawValue:))
                if reply?.error == "Invalid cooling settings." ||
                    reply?.error == "Incompatible cooling request. Update Fanato before trying again." {
                    self.stop("Restart your Mac to load the updated cooling helper. Monitoring only.", reason: reason ?? .incompatible)
                    return
                }
                if let fan = reply?.conflictingFan, (0...1).contains(fan) {
                    self.stop("Fan \(fan + 1) was already in manual mode. " + Self.manualAdvice, reason: reason ?? .conflict)
                    return
                }
                if reply?.error == "Fan mode changed or another utility controls cooling." {
                    self.stop("Fan mode changed. " + Self.manualAdvice, reason: reason ?? .conflict)
                    return
                }
                if reason == .watchdog, reply?.error == Session.revokedMessage,
                   reply?.decision == nil, reply?.conflictingFan == nil {
                    self.interrupt(Session.revokedMessage, reason: .watchdog,
                                   latencyMS: (self.now() - sent) / .milliseconds(1))
                    return
                }
                guard let result = reply?.decision, reply?.error == nil, reply?.conflictingFan == nil,
                      reply?.stopReason == nil else {
                    self.stop(reply?.error ?? "Invalid helper response.",
                              reason: reason ?? (reply?.error == nil ? .invalidReply : .helperRejected),
                              logReason: "Helper rejected the update or returned an invalid response.")
                    return
                }
                if self.reconnecting && !self.canReconnect {
                    self.stop("Fanato no longer has permission to resume cooling.", reason: .helperUnavailable)
                    return
                }
                self.reconnecting = false
                self.uncertain = false
                self.state.complete(token, decision: result)
                if self.relaunch == .restoring { self.relaunch = .none }
                if requestEpoch == self.logEpoch {
                    let latency = (self.now() - sent) / .milliseconds(1)
                    self.coolingLog?.record(.init(.decision, session: self.session, settings: requestSettings,
                                                  sample: requestSample, decision: result, thermal: thermal, latencyMS: latency))
                }
            }
        }
    }

    private var canReconnect: Bool {
        !quitting && !uncertain && (preferences == nil || ownsRelaunch) &&
            (demo ? demoLink != nil : canUseHelper && service.status == .enabled)
    }

    // Only these two timing paths retain intent. Never retry a failed
    // first update or infer a watchdog from a handoff message alone.
    private func interrupt(_ message: String, reason: CoolingLogEntry.Reason, latencyMS: Double? = nil) {
        guard state.decision != nil, canReconnect, reason == .watchdog || state.pending == nil else {
            stop(message, reason: reason)
            return
        }
        reconnecting = true
        endSession(reason: reason, latencyMS: latencyMS)
    }

    // Keep the full error in the panel. Do not publish free-form SMC or
    // helper errors to the system log.
    func stop(_ message: String? = nil, reason: CoolingLogEntry.Reason = .user, logReason: String? = nil) {
        let cancelReconnect = reconnecting
        reconnecting = false
        startRequest = nil
        if preflightWait != nil { lastMonitorLog = nil }
        preflightWait = nil
        if reason != .quit || cancelReconnect {
            if state.enabled || reason == .user || resumePending || cancelReconnect { clearSavedRelaunch() }
            relaunch = .none
        }
        guard state.enabled || cancelReconnect else { return }
        if let message {
            error = message
            if !demo { Self.log.notice("Cooling stopped. \(logReason ?? message, privacy: .public)") }
        }
        if !stopping { endSession(reason: reason) }
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func endSession(reason: CoolingLogEntry.Reason, latencyMS: Double? = nil) {
        state.stop()
        heartbeat = nil
        record(.stop, reason: reason, latencyMS: latencyMS)
        handoff(timingReason: reconnecting ? reason : nil)
    }

    private func handoff(timingReason: CoolingLogEntry.Reason?) {
        replyTimeout?.cancel()
        guard let id = session else { return }
        stopping = true
        // Queue the stop behind any outstanding update. Never reuse this link.
        let deadline = ContinuousClock.now + helperTimeout
        let timeoutMessage = "The helper did not confirm the handoff."
        connection?.proxy?.stop { @Sendable [weak self] failure in
            Task { @MainActor in
                if ContinuousClock.now < deadline {
                    self?.finish(id, failure: failure, timingReason: timingReason)
                } else {
                    self?.finish(id, failure: timeoutMessage, reason: .handoffTimeout)
                }
            }
        }
        Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            finish(id, failure: timeoutMessage, reason: .handoffTimeout)
        }
    }

    private func finish(_ id: UUID, failure: String?, reason: CoolingLogEntry.Reason? = nil,
                        timingReason: CoolingLogEntry.Reason? = nil) {
        guard session == id else { return }
        endActivity()
        relaunch = stopping && relaunch == .handingOff(nil) && failure == nil ? .cleanExit : .none
        let outcome: CoolingLogEntry.Reason? = switch failure {
        case nil: nil
        case Session.watchdogMessage: .watchdog
        case Session.revokedMessage: .revoked
        case Session.pressureMessage: .thermalPressure
        default: reason ?? .handoffUnconfirmed
        }
        record(stopping ? .handoff : .failure, reason: outcome)
        session = nil
        connection?.invalidate()
        connection = nil
        replyTimeout?.cancel()
        state.stop()
        heartbeat = nil
        stopping = false
        uncertain = failure != nil && failure != Session.revokedMessage &&
            failure != Session.watchdogMessage && failure != Session.pressureMessage
        preflightToken = uncertain ? nil : UUID()
        // Older helpers use the same revocation for sleep and expiry. A
        // clean stop suffices only for an app-side delay with no update pending.
        if timingReason != nil && (failure == Session.watchdogMessage || (timingReason == .stale && failure == nil)) {
            // Cancellation during handoff wins. Keep its message, if any.
            guard reconnecting else { return }
            guard canReconnect else {
                stop("Fanato no longer has permission to resume cooling.", reason: .helperUnavailable)
                return
            }
            // A poll already underway captured a different request. Only a
            // later poll may check fan modes and create a fresh connection.
            startRequest = UUID()
            state.start()
            error = nil
            return
        }
        if reconnecting && failure == nil { error = Session.revokedMessage }
        reconnecting = false
        if relaunch == .none && ownsRelaunch { clearSavedRelaunch() }
        if let failure, failure != error {
            error = [failure, error].compactMap { $0 }.joined(separator: " ")
            if !demo { Self.log.notice("Cooling session ended. Handoff uncertain = \(self.uncertain, privacy: .public)") }
        }
    }
}
