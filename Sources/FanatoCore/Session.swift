import Foundation

public protocol SessionHardware: AnyObject {
    func snapshot() throws -> Snapshot
    func apply(_ rpms: [Double]) throws
    func apply(_ rpms: [Double], whileSafe: () -> Bool) throws
    func restore() throws
}

public extension SessionHardware {
    func apply(_ rpms: [Double], whileSafe: () -> Bool) throws {
        try apply(rpms)
    }
}

extension SMCHardware: SessionHardware {}

/// Serialize all access, including disconnects and power notifications.
public final class Session {
    // Log only bounded lifecycle events and numeric telemetry from the helper.
    // No client payloads, sensor descriptions or localized errors enter this stream.
    public enum StopReason: String, Sendable {
        case clientStop, disconnect, suspended, watchdog, thermalPressure
        case closed, busy, recovery, incompatible, invalidTarget, hardware, manualMode, fanVerification
        case invalidInput, staleSample, stalled
    }

    public enum Event: Equatable, Sendable {
        case started(cpuMean: Double, cpuPeak: Double, gpuMean: Double, gpuPeak: Double)
        case stopped(StopReason)
    }

    public final class Client {
        fileprivate let epoch: UUID
        fileprivate var deadline: TimeInterval
        fileprivate var closed = false
        fileprivate var revocation: StopReason?

        fileprivate init(epoch: UUID, deadline: TimeInterval) {
            self.epoch = epoch
            self.deadline = deadline
        }
    }

    private let open: () throws -> SessionHardware
    private let now: () -> TimeInterval
    private let safe: () -> Bool
    private var hardware: SessionHardware?
    private var recovering = false
    private let fault: (Error) -> Void
    private let event: (Event) -> Void
    private var owner: Client?
    // Remember the last successful command through a watchdog release. The
    // timer can close the client before its delayed update and stop arrive.
    private weak var established: Client?
    private var controller = Controller()
    private var epoch = UUID()
    private var sleeping = false
    private let timeout: TimeInterval = 6
    private let recoveryError = "Cannot confirm automatic fan control. Retrying recovery."

    public init(open: @escaping () throws -> SessionHardware,
                now: @escaping () -> TimeInterval, safe: @escaping () -> Bool,
                fault: @escaping (Error) -> Void = { _ in },
                event: @escaping (Event) -> Void = { _ in }) {
        self.event = event
        self.fault = fault
        self.open = open
        self.now = now
        self.safe = safe
        recover()
    }

    public func connect() -> Client {
        Client(epoch: epoch, deadline: now() + timeout)
    }

    // Preserve in-memory records of fans already released when journal cleanup
    // fails. Reprobe sensors on the next session after a successful handoff.
    private func recover() {
        owner?.closed = true
        owner = nil
        controller = Controller()
        do {
            if hardware == nil { hardware = try open() }
            try hardware?.restore()
            hardware = nil
            recovering = false
        } catch {
            established = nil
            if !recovering { fault(error) }
            recovering = true
        }
    }

    // Only an explicit stop may confirm an isolated watchdog expiry.
    public static let watchdogMessage = "Cooling updates timed out. Automatic fan control was restored."
    public static let revokedMessage = "Cooling session expired or was interrupted. Turn adaptive cooling on again to restart."
    public static let pressureMessage = "macOS reported high thermal pressure. Let your Mac cool down before restarting adaptive cooling."

    // Latch a watchdog failure even if pressure clears before stop arrives.
    private func valid(_ client: Client, at time: TimeInterval) -> Bool {
        if client.revocation != nil { return false }
        if sleeping || client.epoch != epoch { client.revocation = .suspended }
        else if !safe() { client.revocation = .thermalPressure }
        else if time >= client.deadline { client.revocation = .watchdog }
        return client.revocation == nil
    }

    public func tick() {
        if recovering { recover() }
        if let owner, !valid(owner, at: now()) {
            recover()
            event(.stopped(owner.revocation ?? .watchdog))
        }
        if owner == nil, established != nil, !safe() { established = nil }
    }

    public func suspend(retryFor seconds: TimeInterval = 0,
                        wait: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> Bool {
        sleeping = true
        established = nil
        epoch = UUID()
        let deadline = now() + seconds
        let hadOwner = owner != nil
        recover()
        if hadOwner { event(.stopped(.suspended)) }
        while recovering && now() < deadline {
            wait(min(0.1, max(0, deadline - now())))
            if now() >= deadline { break }
            recover()
        }
        return !recovering
    }

    public func wake() {
        if sleeping {
            epoch = UUID()
            sleeping = false
        }
        tick()
    }

    public func stop(_ client: Client) -> String? {
        stop(client, reason: .clientStop)
    }

    public func disconnect(_ client: Client) {
        _ = stop(client, reason: .disconnect)
    }

    private func stop(_ client: Client, reason: StopReason) -> String? {
        let firstStop = !client.closed
        defer {
            if firstStop { event(.stopped(client.revocation ?? reason)) }
        }
        _ = valid(client, at: now())
        client.closed = true
        if owner === client || recovering { recover() }
        if recovering {
            client.revocation = .recovery
            return recoveryError
        }
        let revoked = !valid(client, at: now())
        if established === client {
            // A deadline can also pass while restoring after a sensor or
            // write error. Only a deadline check (.closed) can carry this
            // confirmation forward to the client's explicit stop.
            let watchdog = client.revocation == .watchdog && client.epoch == epoch && !sleeping && safe()
            if !watchdog || reason != .closed { established = nil }
            if watchdog && reason == .clientStop { return Self.watchdogMessage }
        }
        guard revoked else { return nil }
        return client.revocation == .thermalPressure ? Self.pressureMessage : Self.revokedMessage
    }

    public func update(_ client: Client, _ request: Data) -> ControlReply {
        func reject(_ message: String, _ reason: StopReason) -> ControlReply {
            let error = stop(client, reason: reason) ?? message
            return ControlReply(decision: nil, error: error, stopReason: client.revocation ?? reason)
        }
        guard !sleeping, client.epoch == epoch, !client.closed || established === client else {
            return reject("Cooling session ended.", .closed)
        }
        guard owner == nil || owner === client else {
            return reject("Another app session controls cooling.", .busy)
        }
        guard !recovering else { return reject(recoveryError, .recovery) }
        guard request.count <= 1024,
              let payload = try? JSONDecoder().decode(CoolingRequest.self, from: request),
              payload.version == CoolingRequest.currentVersion else {
            return reject("Incompatible cooling request. Update Fanato before trying again.", .incompatible)
        }
        let settings = payload.settings
        guard settings.isValid else { return reject("Invalid cooling temperatures.", .invalidTarget) }
        let start = now()
        guard !client.closed, valid(client, at: start) else { return reject(Self.revokedMessage, .closed) }
        let starting = owner == nil
        if starting { established = nil }
        owner = client
        do {
            if hardware == nil { hardware = try open() }
            guard let hardware else { return reject(recoveryError, .recovery) }
            let snapshot = try hardware.snapshot()
            // Validate the reading before attributing a slow poll to time
            // alone. The deadline is still enforced before any fan writes.
            let decision = try controller.step(snapshot: snapshot, settings: settings, now: start)
            guard valid(client, at: now()) else { return reject(Self.revokedMessage, .closed) }
            try hardware.apply(decision.rpms, whileSafe: { valid(client, at: now()) })
            guard valid(client, at: now()) else { return reject(Self.revokedMessage, .closed) }
            client.deadline = start + timeout
            established = client
            if starting, let cpu = snapshot.temperatures[.cpu], let cpuPeak = snapshot.peaks[.cpu],
               let gpu = snapshot.temperatures[.gpu], let gpuPeak = snapshot.peaks[.gpu] {
                event(.started(cpuMean: cpu, cpuPeak: cpuPeak, gpuMean: gpu, gpuPeak: gpuPeak))
            }
            return ControlReply(decision: decision, error: nil)
        } catch SMCError.readOnly where client.revocation == .watchdog {
            // SMCHardware aborts a write with readOnly when whileSafe
            // rejects it. Require expiry latched inside that callback, not
            // just a deadline that passed while restoring after an error.
            return reject(Self.revokedMessage, .closed)
        } catch {
            let reason: StopReason = switch error {
            case ControlError.invalidInput: .invalidInput
            case ControlError.staleSample: .staleSample
            case ControlError.stalled: .stalled
            case let fan as FanControlError: fan.conflictingFan == nil ? .fanVerification : .manualMode
            default: .hardware
            }
            if let failure = stop(client, reason: reason) {
                return ControlReply(decision: nil, error: failure, stopReason: client.revocation ?? reason)
            }
            return ControlReply(decision: nil, error: error.localizedDescription,
                                conflictingFan: (error as? FanControlError)?.conflictingFan, stopReason: reason)
        }
    }
}
