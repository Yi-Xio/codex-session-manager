#if DEBUG
import Darwin
import Foundation

struct CodexFixtureSnapshot: Equatable {
    private let library: URL
    private let sqliteHome: URL
    private let files: [File]

    init(library: URL, sqliteHome: URL) throws {
        self.library = library
        self.sqliteHome = sqliteHome

        let sessionItems = try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
            .filter { ["sessions", "archived_sessions", "session_index.jsonl"].contains($0.lastPathComponent) }
        let databaseItems = try FileManager.default.contentsOfDirectory(at: sqliteHome, includingPropertiesForKeys: nil)
            .filter { item in
                let name = item.lastPathComponent
                return name.hasPrefix("state_") && (name.hasSuffix(".sqlite") || name.hasSuffix(".sqlite-wal"))
            }
        guard databaseItems.contains(where: { $0.pathExtension == "sqlite" }) else {
            throw CodexFixtureError.noStateDatabase
        }

        var collected: [File] = []
        for item in sessionItems {
            let isDirectory = item.lastPathComponent != "session_index.jsonl"
            try Self.collect(item, path: item.lastPathComponent, directory: isDirectory, into: &collected)
        }
        for item in databaseItems {
            try Self.collect(item, path: item.lastPathComponent, directory: false, into: &collected)
        }
        files = collected.sorted { $0.path < $1.path }
    }

    func copy(to destination: URL) throws {
        let manager = FileManager.default
        for file in files {
            try Task.checkCancellation()
            let target = destination.appending(path: file.path, directoryHint: file.isDirectory ? .isDirectory : .notDirectory)
            guard try Stamp(file.url) == file.stamp else {
                throw CodexFixtureError.sourceChanged
            }
            if file.isDirectory {
                try manager.createDirectory(at: target, withIntermediateDirectories: false)
            } else {
                do {
                    try manager.copyItem(at: file.url, to: target)
                } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
                    throw CodexFixtureError.sourceChanged
                }
            }
        }
        try validateSource()
    }

    func validateSource() throws {
        try Task.checkCancellation()
        guard try CodexFixtureSnapshot(library: library, sqliteHome: sqliteHome) == self else {
            throw CodexFixtureError.sourceChanged
        }
    }

    private static func collect(
        _ url: URL, path: String, directory: Bool? = nil, into files: inout [File]
    ) throws {
        try Task.checkCancellation()
        let stamp = try Stamp(url)
        let kind = stamp.mode & S_IFMT
        let isDirectory = kind == S_IFDIR
        guard isDirectory || kind == S_IFREG, directory == nil || directory == isDirectory else {
            throw CodexFixtureError.unsupportedItem
        }
        files.append(File(url: url, path: path, isDirectory: isDirectory, stamp: stamp))
        if isDirectory {
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for child in children {
                try collect(child, path: path + "/" + child.lastPathComponent, into: &files)
            }
        }
    }

    private struct File: Equatable {
        let url: URL
        let path: String
        let isDirectory: Bool
        let stamp: Stamp
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ url: URL) throws {
            var info = stat()
            try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw CodexFixtureError.unsupportedItem }
                guard lstat(path, &info) == 0 else {
                    let code = errno
                    if code == ENOENT || code == ENOTDIR {
                        throw CodexFixtureError.sourceChanged
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            }
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }
}
#endif
