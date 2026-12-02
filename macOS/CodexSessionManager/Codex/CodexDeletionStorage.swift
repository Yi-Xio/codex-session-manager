import Darwin
import Foundation
import SessionCore

struct CodexDeletionStorage: Sendable {
    private static let temporaryIndexName = "session-index-" + String(repeating: "[A-Za-z0-9]", count: 6) + "$"

    let home: URL
    let sqlite: URL

    private var writableFiles: [URL] {
        let homeFiles = [".sandbox_migration", "installation_id", "session_index.jsonl", "session_index.jsonl.lock"]
        let databases = ["goals_1", "logs_2", "memories_1", "queue_1", "state_5", "thread_history_1"]
        return homeFiles.map { home.appending(path: $0) } + databases.flatMap { database in
            ["", "-shm", "-wal", "-journal"].map { sqlite.appending(path: "\(database).sqlite\($0)") }
        }
    }

    private var writableDirectories: [URL] {
        ["thread-writer-locks", "tmp/arg0-macos"].map { home.appending(path: $0, directoryHint: .isDirectory) }
    }

    private var homePattern: String {
        "^" + NSRegularExpression.escapedPattern(for: home.path).replacingOccurrences(of: "\\.", with: "[.]")
    }

    private var rolloutDirectoryPattern: String {
        homePattern + #"/(sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}|archived_sessions)\z"#
    }

    var parameters: [String: String] {
        var values = [
            "NAME_INDEX_TEMP": homePattern + "/" + Self.temporaryIndexName,
            "SESSIONS": home.appending(path: "sessions").path,
            "ARCHIVED": home.appending(path: "archived_sessions").path,
            "INDEX": sqlite.appending(path: "state_5.sqlite").path,
        ]
        for (index, file) in writableFiles.enumerated() { values["FILE\(index)"] = file.path }
        for (index, directory) in writableDirectories.enumerated() { values["DIR\(index)"] = directory.path }
        return values
    }

    var rules: String {
        let files = writableFiles.indices.map { "(literal (param \"FILE\($0)\"))" }.joined(separator: " ")
        let directories = writableDirectories.indices.map { "(subpath (param \"DIR\($0)\"))" }.joined(separator: " ")
        return """
        (allow file-write* \(files) \(directories) (regex (param "NAME_INDEX_TEMP")))
        (allow file-write-unlink (subpath (param "SESSIONS")) (subpath (param "ARCHIVED")))
        (deny file-write-create file-write-unlink (literal (param "INDEX")))
        """
    }

    func validateWritableFiles() throws {
        for file in writableFiles { _ = try regularFile(at: file) }
        for name in ["sessions", "archived_sessions"] {
            let directory = home.appending(path: name, directoryHint: .isDirectory)
            if let info = try metadata(at: directory) {
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                      canonicalFileSystemPath(directory) == directory.path else {
                    throw CodexSessionDeletion.Failure.storageUnconfirmed
                }
            }
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: home.path) {
            if name.range(of: "^" + Self.temporaryIndexName, options: .regularExpression) != nil {
                _ = try regularFile(at: home.appending(path: name))
            }
        }
        // Arg0 contains Codex-owned symlinks to the executable. Check writable regular files, including WAL sidecars.
        for directory in writableDirectories {
            guard let info = try metadata(at: directory) else { continue }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  canonicalFileSystemPath(directory) == directory.path else {
                throw CodexSessionDeletion.Failure.storageUnconfirmed
            }
            for relative in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
                let entry = directory.appending(path: relative)
                if let info = try metadata(at: entry), info.st_mode & S_IFMT == S_IFREG {
                    _ = try regularFile(at: entry)
                }
            }
        }
    }

    func rolloutIdentity(_ url: URL, session: Session) throws -> CodexRunningIndex.FileIdentity? {
        let archive = session.isArchived ? "archived_sessions" : "sessions"
        // The indexed session ID precedes the optional rollout UUID.
        let name = url.lastPathComponent.wholeMatch(
            of: /rollout-[0-9T:+-]+-([0-9a-fA-F-]{36})(?:_([0-9a-fA-F-]{36}))?\.jsonl(?:\.zst)?/
        )
        guard url.path.hasPrefix(home.appending(path: archive).path + "/"),
              url.deletingLastPathComponent().path.range(of: rolloutDirectoryPattern, options: .regularExpression) != nil,
              let name, let id = UUID(uuidString: String(name.1)), id == UUID(uuidString: session.id),
              name.2.map({ UUID(uuidString: String($0)) != nil }) ?? true else {
            throw CodexSessionDeletion.Failure.rolloutPathUnsupported
        }
        guard let info = try regularFile(at: url) else { return nil }
        return CodexRunningIndex.FileIdentity(url: url, device: UInt32(bitPattern: info.st_dev), inode: info.st_ino)
    }

    private func regularFile(at url: URL) throws -> stat? {
        guard let info = try metadata(at: url) else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              canonicalFileSystemPath(url) == url.path else { throw CodexSessionDeletion.Failure.storageUnconfirmed }
        return info
    }

    private func metadata(at url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw CodexSessionDeletion.Failure.storageUnconfirmed
    }
}
