import FanatoCore
import Foundation

struct Journal {
    let directory: String
    let owner: uid_t
    var syncDirectory: (String) throws -> Void = Journal.sync

    private static func sync(_ directory: String) throws {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard fsync(fd) == 0 || errno == EINVAL || errno == ENOTSUP else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private var file: String { directory + "/fans.json" }

    // The daemon never accepts a path or user ID from its environment or clients.
    static func openHardware() throws -> SMCHardware {
        guard geteuid() == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let journal = Journal(directory: "/private/var/db/" + FanatoID.helper, owner: 0)
        return try SMCHardware(recovering: journal.load(), persist: journal.save)
    }

    private func checkDirectory(forSave: Bool) throws {
        // /private/var/db is system-owned. Never follow an unexpected link or
        // accept a preexisting directory writable by another user.
        var info = stat()
        let missing = lstat(directory, &info) != 0
        if missing {
            guard errno == ENOENT, mkdir(directory, 0o700) == 0,
                  lstat(directory, &info) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        guard info.st_uid == owner, info.st_mode == S_IFDIR | 0o700 else {
            throw CocoaError(.fileReadNoPermission)
        }
        // Recovery must read existing records even on read-only storage.
        // Every save retries the parent sync in case an earlier mkdir lost it.
        if missing || forSave {
            try syncDirectory(URL(filePath: directory).deletingLastPathComponent().path)
        }
    }

    func load() throws -> Set<Int> {
        try checkDirectory(forSave: false)
        var info = stat()
        guard lstat(file, &info) == 0 else {
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
            return []
        }
        guard info.st_uid == owner, info.st_mode == S_IFREG | 0o600,
              info.st_nlink == 1, info.st_size <= 64 else { throw CocoaError(.fileReadNoPermission) }
        let data = try Data(contentsOf: URL(filePath: file))
        guard let ids = try? JSONDecoder().decode([Int].self, from: data),
              Set(ids).count == ids.count, Set(ids).isSubset(of: [0, 1]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Set(ids)
    }

    func save(_ ids: Set<Int>) throws {
        try checkDirectory(forSave: true)
        let data = try JSONEncoder().encode(ids)
        let temporary = directory + "/." + UUID().uuidString
        let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlink(temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard fcntl(fd, F_FULLFSYNC) == 0 || errno == EINVAL || errno == ENOTSUP else {
            throw CocoaError(.fileWriteUnknown)
        }
        try handle.close()
        guard rename(temporary, file) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try syncDirectory(directory)
    }
}
