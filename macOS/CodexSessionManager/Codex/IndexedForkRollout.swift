import Darwin
import Foundation
import SessionCore

struct IndexedForkRollout: Equatable, Sendable {
    let id: Session.ID
    let path: String?
    let isArchived: Bool
    let updatedAt: Int64
    var workspace: String? = nil

    func snapshot(in library: URL) throws -> Snapshot {
        guard let path, path.hasPrefix("/") else {
            throw CocoaError(.fileReadNoPermission)
        }
        let expectedDirectory = isArchived ? "archived_sessions" : "sessions"
        let components: [String]
        if path.hasPrefix(library.path + "/") {
            components = path.dropFirst(library.path.count + 1).components(separatedBy: "/")
        } else {
            let parts = path.dropFirst().components(separatedBy: "/")
            guard parts.allSatisfy(Self.isPathComponent),
                  let first = parts.indices.first(where: { index in
                      guard parts[index] == expectedDirectory else { return false }
                      let parent = URL(fileURLWithPath: "/" + parts.prefix(index).joined(separator: "/"), isDirectory: true)
                      return canonicalDirectoryURL(parent).path == library.path
                  }) else {
                throw CocoaError(.fileReadNoPermission)
            }
            // An index can retain the path through an alias of CODEX_HOME. Only the home alias is resolved.
            components = Array(parts[first...])
        }
        guard components.count > 1, components.first == expectedDirectory,
              components.allSatisfy(Self.isPathComponent),
              let name = components.last, name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") else {
            throw CocoaError(.fileReadNoPermission)
        }
        var actual = components
        let plain = name.hasSuffix(".zst") ? name.dropLast(4).description : name
        actual[actual.count - 1] = plain
        let source: FileHandle
        do {
            source = try Self.openFile(actual, in: library)
        } catch let error as POSIXError where error.code == .ENOENT {
            actual[actual.count - 1] = plain + ".zst"
            source = try Self.openFile(actual, in: library)
        }
        defer { try? source.close() }
        return Snapshot(rollout: self, components: actual, stamp: try FileStamp(source))
    }

    struct Snapshot: Equatable, Sendable {
        let rollout: IndexedForkRollout
        let components: [String]
        fileprivate let stamp: FileStamp

        var size: Int64 { stamp.size }

        func readForkHeader(in library: URL) throws -> ForkOrigin? {
            guard components.last?.hasSuffix(".jsonl") == true else { return nil }
            let source = try IndexedForkRollout.openFile(components, in: library)
            defer { try? source.close() }
            guard try FileStamp(source) == stamp else { return nil }

            var header = Data()
            let limit = 256 * 1_024
            while header.count < limit {
                try Task.checkCancellation()
                guard let bytes = try source.read(upToCount: min(4_096, limit - header.count)),
                      !bytes.isEmpty else { return nil }
                if let end = bytes.firstIndex(of: 0x0A) {
                    header.append(bytes[..<end])
                    guard let record = try? JSONDecoder().decode(RolloutForkHeader.self, from: header),
                          record.type == "session_meta", record.payload.id == rollout.id,
                          let origin = record.payload.forkOrigin,
                          try FileStamp(source) == stamp else { return nil }
                    return origin
                }
                header.append(bytes)
            }
            return nil
        }

        func copy(from library: URL, to batch: URL) throws -> String {
            let source = try IndexedForkRollout.openFile(components, in: library)
            defer { try? source.close() }
            guard try FileStamp(source) == stamp else { throw CocoaError(.fileReadUnknown) }
            let relative = components.joined(separator: "/")
            let destination = batch.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw IndexedForkRollout.posixError() }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var completed = false
            defer {
                try? output.close()
                if !completed { try? FileManager.default.removeItem(at: destination) }
            }
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let bytes = try source.read(upToCount: Int(min(remaining, 256 * 1_024))),
                      !bytes.isEmpty else { throw CocoaError(.fileReadUnknown) }
                try output.write(contentsOf: bytes)
                remaining -= Int64(bytes.count)
            }
            guard try FileStamp(source) == stamp, try rollout.snapshot(in: library) == self else {
                throw CocoaError(.fileReadUnknown)
            }
            completed = true
            return destination.path.hasSuffix(".zst") ? String(destination.path.dropLast(4)) : destination.path
        }
    }

    fileprivate struct FileStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ handle: FileHandle) throws {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { throw IndexedForkRollout.posixError() }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_size > 0 else { throw CocoaError(.fileReadNoPermission) }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private static func openFile(_ components: [String], in library: URL) throws -> FileHandle {
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var directory = open(library.path, directoryFlags)
        guard directory >= 0 else { throw posixError() }
        defer { close(directory) }
        for component in components.dropLast() {
            let child = openat(directory, component, directoryFlags)
            guard child >= 0 else { throw posixError() }
            close(directory)
            directory = child
        }
        let file = openat(directory, components[components.count - 1], O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }

    private static func isPathComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("\0")
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private struct RolloutForkHeader: Decodable {
    let type: String
    let payload: Metadata

    struct Metadata: Decodable {
        let id: String
        let forkedFromID: String?
        let parentThreadID: String?
        let historyMode: String?
        let source: Source?

        enum CodingKeys: String, CodingKey {
            case id, source
            case forkedFromID = "forked_from_id"
            case parentThreadID = "parent_thread_id"
            case historyMode = "history_mode"
        }

        var forkOrigin: ForkOrigin? {
            guard historyMode == "legacy" || historyMode == "paginated" else { return nil }
            for related in [forkedFromID, parentThreadID].compactMap({ $0 }) {
                guard related != id, UUID(uuidString: related) != nil else { return nil }
            }
            return ForkOrigin(id: forkedFromID, isSubAgent: source?.isSubAgent == true, parentID: parentThreadID)
        }
    }

    struct Source: Decodable {
        let isSubAgent: Bool

        private enum CodingKeys: String, CodingKey { case subagent }

        init(from decoder: any Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                isSubAgent = name == "subagent"
            } else {
                isSubAgent = try decoder.container(keyedBy: CodingKeys.self).contains(.subagent)
            }
        }
    }
}
