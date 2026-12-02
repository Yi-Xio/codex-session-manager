import Darwin
import Foundation

struct CodexScratch: Sendable {
    enum Purpose: String {
        case forkMetadata = "fork-metadata"
        case fixtureCopy = "fixture-copy"
        case migration
    }

    let root: URL
    private let availableCapacity: @Sendable (URL) -> Int64?

    init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        purpose: Purpose = .forkMetadata,
        availableCapacity: @escaping @Sendable (URL) -> Int64? = {
            (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
        }
    ) {
        root = canonicalDirectoryURL(temporaryDirectory)
            .appending(path: "local.CodexSessionManager.\(purpose.rawValue)", directoryHint: .isDirectory)
        self.availableCapacity = availableCapacity
    }

    func contains(_ directory: URL) -> Bool {
        directory.pathComponents.starts(with: root.pathComponents)
    }

    func availableCopyBytes() -> Int64 {
        // The isolated Codex process also needs space for its databases and logs.
        let reservedForCodex: Int64 = 16 * 1_024 * 1_024
        guard let available = availableCapacity(root), available > reservedForCodex else { return 0 }
        return available - reservedForCodex
    }

    func cleanOnLaunch() throws {
        guard let lease = try acquire(create: false) else { return }
        defer { lease.release() }
        try lease.removeAbandonedBatches()
    }

    func acquireForWork() async throws -> Lease {
        while true {
            try Task.checkCancellation()
            if let lease = try acquire() { return lease }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func acquire(create: Bool = true) throws -> Lease? {
        if create, mkdir(root.path, 0o700) != 0, errno != EEXIST {
            throw Self.posixError()
        }
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if !create, errno == ENOENT { return nil }
            throw Self.posixError()
        }
        var directory = stat()
        guard fstat(descriptor, &directory) == 0, directory.st_uid == geteuid(),
              directory.st_mode & 0o077 == 0 else {
            close(descriptor)
            throw CocoaError(.fileReadNoPermission)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = Self.posixError()
            close(descriptor)
            if error.code == .EWOULDBLOCK { return nil }
            throw error
        }
        return Lease(root: root, descriptor: descriptor)
    }

    struct Lease: Sendable {
        fileprivate let root: URL
        fileprivate let descriptor: Int32

        func makeBatch() throws -> URL {
            try validateRootPath()
            let name = "batch-\(UUID().uuidString)"
            guard mkdirat(descriptor, name, 0o700) == 0 else { throw CodexScratch.posixError() }
            do {
                try validateRootPath()
            } catch {
                _ = unlinkat(descriptor, name, AT_REMOVEDIR)
                throw error
            }
            return root.appending(path: name, directoryHint: .isDirectory)
        }

        func removeBatch(named name: String) throws {
            guard name.hasPrefix("batch-"), UUID(uuidString: String(name.dropFirst(6))) != nil else { return }
            try validateRootPath()
            var entry = stat()
            guard fstatat(descriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return }
                throw CodexScratch.posixError()
            }
            guard entry.st_uid == geteuid(), entry.st_mode & S_IFMT == S_IFDIR else { return }
            guard removefileat(descriptor, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 else {
                if errno == ENOENT { return }
                throw CodexScratch.posixError()
            }
        }

        func removeAbandonedBatches() throws {
            try validateRootPath()
            var firstError: (any Error)?
            for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                do {
                    try removeBatch(named: name)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if let firstError { throw firstError }
        }

        private func validateRootPath() throws {
            var locked = stat()
            var named = stat()
            guard fstat(descriptor, &locked) == 0, lstat(root.path, &named) == 0,
                  named.st_mode & S_IFMT == S_IFDIR, named.st_mode & 0o077 == 0,
                  named.st_uid == geteuid(),
                  locked.st_dev == named.st_dev, locked.st_ino == named.st_ino else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }

        func release() {
            // Other child processes may still be between spawning and closing inherited descriptors.
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

func canonicalDirectoryURL(_ directory: URL) -> URL {
    guard let path = canonicalFileSystemPath(directory) else { return directory }
    return URL(fileURLWithPath: path, isDirectory: true)
}

func canonicalFileSystemPath(_ url: URL) -> String? {
    guard let path = realpath(url.path, nil) else { return nil }
    defer { free(path) }
    return String(cString: path)
}
