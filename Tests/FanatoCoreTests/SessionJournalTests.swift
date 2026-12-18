import Foundation
import Testing
@testable import FanatoHelper
@testable import FanatoCore

private final class JournalTransport: SMCTransport {
    var writes = 0
    var mode = SMCValue.byte(0)
    func read(_ key: String) throws -> SMCValue? {
        switch key {
        case "FNum": .byte(1)
        case "F0Md": mode
        case "Tp01", "Tg05": .float(55)
        case "F0Ac", "F0Mn", "F0Tg": .float(1200)
        case "F0Mx": .float(5000)
        default: nil
        }
    }
    func write(_ key: String, _ value: SMCValue) throws {
        writes += 1
        if key == "F0Md" { mode = value }
    }
}

struct SessionJournalTests {
    private func withJournal(_ body: (Journal, String) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.path + "/state"
        try body(Journal(directory: directory, owner: geteuid()), directory)
    }

    @Test func privateJournalRoundTrip() throws {
        try withJournal { journal, directory in
            #expect(try journal.load().isEmpty)
            var info = stat()
            #expect(lstat(directory, &info) == 0)
            #expect(info.st_mode == S_IFDIR | 0o700)
            for ids: Set<Int> in [[0, 1], [1], []] {
                try journal.save(ids)
                #expect(lstat(directory + "/fans.json", &info) == 0)
                #expect(info.st_mode == S_IFREG | 0o600)
                #expect(info.st_uid == geteuid())
                #expect(try journal.load() == ids)
            }
            let other = Journal(directory: directory, owner: geteuid() + 1)
            #expect(throws: (any Error).self) { try other.load() }
            #expect(chmod(directory, 0o755) == 0)
            #expect(throws: (any Error).self) { try journal.load() }
        }
    }

    @Test func retriesParentSyncAfterDirectoryCreation() throws {
        try withJournal { journal, directory in
            var retrying = journal
            let parent = URL(filePath: directory).deletingLastPathComponent().path
            var attempts = 0
            retrying.syncDirectory = { path in
                if path == parent {
                    attempts += 1
                    if attempts <= 2 { throw CocoaError(.fileWriteUnknown) }
                }
                try journal.syncDirectory(path)
            }
            #expect(throws: (any Error).self) { try retrying.load() }
            #expect(FileManager.default.fileExists(atPath: directory))
            #expect(throws: (any Error).self) { try retrying.save([0]) }
            #expect(!FileManager.default.fileExists(atPath: directory + "/fans.json"))
            try retrying.save([0])
            #expect(attempts == 3)
            #expect(try journal.load() == [0])
        }
    }

    @Test func restartReleasesBeforeParentSyncRecovers() throws {
        try withJournal { journal, directory in
            try journal.save([0])
            let transport = JournalTransport()
            transport.mode = .byte(1)
            let parent = URL(filePath: directory).deletingLastPathComponent().path
            var outage = true
            var recovering = journal
            recovering.syncDirectory = { path in
                if outage && path == parent { throw CocoaError(.fileWriteUnknown) }
                try journal.syncDirectory(path)
            }
            let session = Session(open: {
                try SMCHardware(transport: transport, recovering: recovering.load(), persist: recovering.save)
            }, now: { 0 }, safe: { true })
            #expect(transport.mode == .byte(0))
            #expect(transport.writes == 1)
            #expect(try recovering.load() == [0])
            let settings = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 70)))
            #expect(session.update(session.connect(), settings).error != nil)
            #expect(transport.writes == 1)

            // A different utility takes control before the journal is writable.
            transport.mode = .byte(1)
            session.tick()
            #expect(try recovering.load() == [0])
            outage = false
            session.tick()
            #expect(try recovering.load().isEmpty)
            #expect(transport.mode == .byte(1))
            #expect(transport.writes == 1)
        }
    }

    @Test func failedDirectorySyncRepairsOnlyJournal() throws {
        try withJournal { journal, directory in
            let transport = JournalTransport()
            var broken = journal
            broken.syncDirectory = { path in
                if path == directory { throw CocoaError(.fileWriteUnknown) }
                try journal.syncDirectory(path)
            }
            var failing = true
            let hardware = SMCHardware(transport: transport, recovering: []) { ids in
                try (failing ? broken : journal).save(ids)
            }
            #expect(throws: (any Error).self) { try hardware.apply([2000]) }
            #expect(throws: (any Error).self) { try hardware.restore() }
            failing = false
            try hardware.restore()
            #expect(try journal.load().isEmpty)
            #expect(transport.writes == 0)
        }
    }

    @Test func rejectsInvalidFiles() throws {
        try withJournal { journal, directory in
            _ = try journal.load()
            try journal.save([0])
            let file = directory + "/fans.json"
            for content in ["[", "[2]", "[-1]", "[1,1]", String(repeating: " ", count: 65) + "[]"] {
                try Data(content.utf8).write(to: URL(fileURLWithPath: file))
                #expect(throws: (any Error).self) { try journal.load() }
            }
            try journal.save([1])
            #expect(chmod(file, 0o644) == 0)
            #expect(throws: (any Error).self) { try journal.load() }
            #expect(chmod(file, 0o600) == 0)
            #expect(link(file, file + ".link") == 0)
            #expect(throws: (any Error).self) { try journal.load() }
            #expect(unlink(file) == 0)
            #expect(symlink(file + ".link", file) == 0)
            #expect(throws: (any Error).self) { try journal.load() }
            #expect(rename(directory, directory + "-old") == 0)
            #expect(symlink(directory + "-old", directory) == 0)
            #expect(throws: (any Error).self) { try journal.load() }
        }
    }
}
