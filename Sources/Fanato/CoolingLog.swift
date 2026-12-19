import Darwin
import FanatoCore
import Foundation
import Observation

/// Separate the menu's sample at request time from the helper's measurements
/// in decision.trace. Never retain arbitrary errors, XPC payloads or app names.
struct CoolingLogEntry: Encodable, Sendable {
    enum Event: String, Encodable, Sendable {
        case monitor, waiting, start, decision, stop, handoff, failure, enabled, disabled
    }

    enum Reason: String, Encodable, Sendable {
        case user, sleep, quit, relaunch, reconnect, lost, timeout, invalidReply, helperUnavailable, helperRejected
        case sensor, conflict, handoffUnconfirmed, revoked, readTimeout, helperTimeout, stale, handoffTimeout
        case clientStop, disconnect, suspended, watchdog, thermalPressure, closed, busy, recovery, incompatible
        case invalidTarget, hardware, manualMode, fanVerification, invalidInput, staleSample, stalled
    }

    struct Sample: Encodable, Sendable {
        struct Group: Encodable, Sendable {
            let mean: Double?
            let peak: Double?
            let key: String?

            init(_ sensor: Sensor, _ snapshot: Snapshot) {
                mean = snapshot.temperatures[sensor]
                peak = snapshot.peaks[sensor]
                key = snapshot.hottestKeys[sensor]
            }
        }

        let cpu: Group
        let gpu: Group
        let fans: [Fan]

        init(_ snapshot: Snapshot) {
            cpu = Group(.cpu, snapshot)
            gpu = Group(.gpu, snapshot)
            fans = snapshot.fans
        }
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    let schema = 1
    let build = version
    let timestamp: Date
    let uptime: TimeInterval
    let event: Event
    let session: UUID?
    let settings: Settings
    let sample: Sample?
    let thermal: String
    let decision: Decision?
    let traceAvailable: Bool?
    let latencyMS: Double?
    let reason: Reason?

    init(_ event: Event, session: UUID? = nil, settings: Settings, sample: Snapshot? = nil,
         decision: Decision? = nil, thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
         latencyMS: Double? = nil, reason: Reason? = nil, timestamp: Date = Date(),
         uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.event = event
        self.session = session
        self.settings = settings
        self.sample = sample.map(Sample.init)
        self.decision = decision
        self.traceAvailable = event == .decision ? decision?.trace != nil : nil
        self.thermal = switch thermal {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        self.latencyMS = latencyMS
        self.reason = reason
        self.timestamp = timestamp
        self.uptime = uptime
    }
}

/// Best effort only. A stalled disk must not delay sampling or the handoff.
@MainActor @Observable final class CoolingLog {
    let directory: URL
    private(set) var error: String?
    private let queue = DispatchQueue(label: "software.ato.Fanato.cooling-log", qos: .utility)
    private let byteLimit: Int
    @ObservationIgnored private var pending = 0
    var hasPendingWrites: Bool { pending > 0 }

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Fanato"),
         byteLimit: Int = 16 * 1024 * 1024) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    func record(_ entry: CoolingLogEntry) {
        guard pending < 32 else {
            error = "Cooling log is busy. Some samples were skipped."
            return
        }
        pending += 1
        queue.async { [directory, byteLimit] in
            let failed = (try? CoolingLogFile.append(entry, in: directory, byteLimit: byteLimit)) == nil
            DispatchQueue.main.async {
                self.pending -= 1
                self.error = failed ? "Couldn’t save the cooling log. Check disk space and folder permissions." : nil
            }
        }
    }

    /// A stalled disk must never hold up termination. Both completion and
    /// timeout can safely finish the same stream without resuming twice.
    func flush(timeout: Duration? = nil) async {
        let (stream, signal) = AsyncStream<Void>.makeStream()
        queue.async {
            DispatchQueue.main.async { signal.finish() }
        }
        let timer = timeout.map { delay in
            Task {
                try? await Task.sleep(for: delay)
                signal.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        timer?.cancel()
    }
}

private enum CoolingLogFile {
    static let current = "cooling.jsonl"
    static let previous = "cooling.1.jsonl"
    static let oldest = "cooling.2.jsonl"

    static func append(_ entry: CoolingLogEntry, in directory: URL, byteLimit: Int) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.ISO8601Format(.init(includingFractionalSeconds: true, timeZone: .gmt)))
        }
        var data = try encoder.encode(entry)
        data.append(0x0A)
        guard data.count <= byteLimit else { throw CocoaError(.fileWriteOutOfSpace) }

        // Pin the directory across validation, rotation and append. Refuse
        // symlinks, shared files, special files and logs readable by others.
        let parent = open(directory.deletingLastPathComponent().path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(parent) }
        let name = directory.lastPathComponent
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteNoPermission) }
        let folder = openat(parent, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700,
              flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteNoPermission) }

        if let size = try fileSize(current, in: folder), size > byteLimit - data.count {
            _ = try fileSize(oldest, in: folder)
            if try fileSize(previous, in: folder) != nil {
                guard renameat(folder, previous, folder, oldest) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            guard renameat(folder, current, folder, previous) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        let fd = openat(folder, current, O_APPEND | O_WRONLY | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, isPrivateFile(info) else { throw CocoaError(.fileWriteNoPermission) }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count else {
            if count > 0 { ftruncate(fd, info.st_size) }
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func isPrivateFile(_ info: stat) -> Bool {
        info.st_uid == geteuid() && info.st_mode == S_IFREG | 0o600 && info.st_nlink == 1
    }

    private static func fileSize(_ name: String, in folder: Int32) throws -> off_t? {
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        guard isPrivateFile(info) else { throw CocoaError(.fileWriteNoPermission) }
        return info.st_size
    }
}
