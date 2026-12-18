import FanatoCore
import Foundation
import Testing
@testable import Fanato

@MainActor
struct CoolingLogTests {
    private let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appendingPathComponent(UUID().uuidString)
    private var file: URL { directory.appendingPathComponent("cooling.jsonl") }
    private let settings = Settings(sensor: .cpu, target: 68, fullSpeed: 90)

    private func rows(_ url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        #expect(data.last == 0x0A)
        return try data.split(separator: 0x0A).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        }
    }

    @Test func decisionKeepsMenuReadingSeparateFromHelperAndPreservesOrder() async throws {
        let log = CoolingLog(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = UUID()
        let fans = [Fan(id: 0, rpm: 1900, minimum: 1350, maximum: 5349)]
        let menu = Snapshot(temperatures: [.cpu: 70, .gpu: 55], fans: fans,
                            hottestKeys: [.cpu: "Tp0A"], peaks: [.cpu: 86, .gpu: 63])
        let sample = Snapshot(temperatures: [.cpu: 71, .gpu: 86], fans: fans,
                              hottestKeys: [.cpu: "Tp1K"], peaks: [.cpu: 91, .gpu: 86])
        var controller = Controller()
        _ = try controller.step(snapshot: sample, settings: settings, now: 10)
        let result = try controller.step(snapshot: sample, settings: settings, now: 12)
        log.record(.init(.start, session: session, settings: settings))
        log.record(.init(.decision, session: session, settings: settings, sample: menu,
                         decision: result, thermal: .fair, latencyMS: 35.5,
                         timestamp: Date(timeIntervalSince1970: 123.125), uptime: 12.5))
        log.record(.init(.decision, session: session, settings: settings,
                         decision: Decision(baseline: 40, rpms: [1450])))
        log.record(.init(.stop, session: session, settings: settings, reason: .sleep))
        await log.flush(timeout: .seconds(5))
        try #require(log.error == nil)
        let records = try rows(file)
        #expect(records.compactMap { $0["event"] as? String } == ["start", "decision", "decision", "stop"])
        let row = records[1]
        #expect(row["schema"] as? Int == 1)
        #expect(row["timestamp"] as? String == "1970-01-01T00:02:03.125Z")
        #expect(row["uptime"] as? Double == 12.5)
        #expect(row["session"] as? String == session.uuidString)
        #expect(row["thermal"] as? String == "fair")
        #expect(row["latencyMS"] as? Double == 35.5)
        #expect(row["traceAvailable"] as? Bool == true)
        #expect(records[2]["traceAvailable"] as? Bool == false)
        #expect(records[3]["traceAvailable"] == nil)
        #expect(records[3]["reason"] as? String == "sleep")
        let observed = try #require(row["sample"] as? [String: Any])
        let cpu = try #require(observed["cpu"] as? [String: Any])
        #expect(cpu["mean"] as? Double == 70)
        #expect(cpu["peak"] as? Double == 86)
        #expect(cpu["key"] as? String == "Tp0A")
        let decision = try #require(row["decision"] as? [String: Any])
        let trace = try #require(decision["trace"] as? [String: Any])
        #expect(trace["cpuPeak"] as? Double == 91)
        #expect(trace["gpuMean"] as? Double == 86)
        #expect(trace["averageFloor"] as? Double == 0.5)
        let fan = try #require((trace["fans"] as? [[String: Any]])?.first)
        #expect(fan["reasons"] as? [String] == ["averageRamp"])
        #expect(decision["rpms"] as? [Double] == [3349.5])
        for (url, mode) in [(directory, 0o700), (file, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.posixPermissions] as? Int == mode)
        }
    }

    @Test func rotationKeepsTheLastThreeFilesAcrossRestarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = CoolingLog(directory: directory)
        func entry(_ n: Int) -> CoolingLogEntry {
            CoolingLogEntry(.monitor, settings: settings, thermal: .nominal, uptime: Double(n))
        }
        log.record(entry(1))
        await log.flush()
        let limit = try Data(contentsOf: file).count
        let reopened = CoolingLog(directory: directory, byteLimit: limit)
        for index in 2...5 { reopened.record(entry(index)) }
        await reopened.flush()
        try #require(reopened.error == nil)
        for (age, name) in ["cooling.jsonl", "cooling.1.jsonl", "cooling.2.jsonl"].enumerated() {
            let records = try rows(directory.appendingPathComponent(name))
            #expect(records.count == 1)
            #expect(records.first?["uptime"] as? Int == 5 - age)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
    }

    @Test func unsafeDirectoryAndFileAreRejectedAndNextWriteCanRecover() async throws {
        let manager = FileManager.default
        let log = CoolingLog(directory: directory)
        let entry = CoolingLogEntry(.monitor, settings: settings)
        try manager.createSymbolicLink(at: directory, withDestinationURL: directory.deletingLastPathComponent())
        defer { try? manager.removeItem(at: directory) }
        log.record(entry)
        await log.flush()
        #expect(log.error != nil)
        try manager.removeItem(at: directory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent("unrelated")
        try Data("preserve".utf8).write(to: target)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        log.record(entry)
        await log.flush()
        #expect(log.error != nil)
        try manager.removeItem(at: file)
        try manager.linkItem(at: target, to: file)
        log.record(entry)
        await log.flush()
        #expect(log.error != nil)
        #expect(try String(contentsOf: target, encoding: .utf8) == "preserve")
        try manager.removeItem(at: file)
        log.record(entry)
        await log.flush()
        #expect(log.error == nil)
        #expect(try rows(file).count == 1)
    }

    @Test func boundedBacklogAndBadSamplesDoNotDisableFutureLogging() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = CoolingLog(directory: directory)
        let entry = CoolingLogEntry(.monitor, settings: settings)
        #expect(!log.hasPendingWrites)
        for _ in 0..<50 { log.record(entry) }
        #expect(log.hasPendingWrites)
        #expect(log.error != nil)
        await log.flush()
        #expect(!log.hasPendingWrites)
        #expect(try rows(file).count == 32)
        log.record(.init(.monitor, settings: settings, uptime: .nan))
        await log.flush()
        #expect(!log.hasPendingWrites)
        #expect(log.error != nil)
        log.record(entry)
        await log.flush()
        #expect(log.error == nil)
        #expect(try rows(file).count == 33)
    }
}
