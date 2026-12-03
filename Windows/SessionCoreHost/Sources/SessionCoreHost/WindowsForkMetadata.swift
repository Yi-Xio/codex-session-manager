import Foundation
import SessionCore
import WinSDK

struct WindowsForkMetadata {
    let home: String
    let scratch: URL
    let executable: String
    let version: String

    func resolve(_ entries: [WindowsCodexClient.IndexEntry]) async throws -> [Session.ID: ForkOrigin] {
        var origins: [Session.ID: ForkOrigin] = [:]
        var pending: [(relative: String, file: WindowsStorageFile, id: Session.ID)] = []
        for (entry, archived) in entries where entry.forkedFromId == nil && entry.source?.isGuardianReview != true {
            try Task.checkCancellation()
            if let origin = WindowsForkHeader.read(
                home: URL(fileURLWithPath: home, isDirectory: true), path: entry.path, id: entry.id, archived: archived
            ) {
                origins[entry.id] = origin
            } else if let path = entry.path, let item = try? candidate(path, archived: archived) {
                pending.append((item.relative, item.file, entry.id))
            }
        }
        if pending.isEmpty { return origins }
        guard let scratchRoot = try? WindowsStorageFile.at(WindowsPath.string(scratch)), scratchRoot.isDirectory else {
            return origins
        }

        let temporary = try WindowsScratch(in: scratch, prefix: "fork")
        defer { withExtendedLifetime(temporary) {} }
        let batch = temporary.directory
        let sqlite = batch.appendingPathComponent("index", isDirectory: true)
        try FileManager.default.createDirectory(at: sqlite, withIntermediateDirectories: false)
        let batchPath = WindowsPath.string(batch)
        let capacity = freeSpace(at: batchPath)
        let reserve: UInt64 = 16 * 1_024 * 1_024
        guard capacity > reserve else { return origins }
        var budget = min(64 * 1_024 * 1_024, capacity - reserve)
        var copied: [(path: String, source: WindowsStorageFile, id: Session.ID)] = []
        for item in pending.sorted(by: { $0.file.size < $1.file.size }) {
            try Task.checkCancellation()
            guard item.file.size <= budget else { break }
            let destination = batchPath + "\\" + item.relative
            if (try? copy(item.file, to: destination)) == true {
                copied.append((destination, item.file, item.id))
                budget -= item.file.size
            }
        }
        guard !copied.isEmpty else { return origins }
        do {
            let worker = try WindowsCodexWorker(
                executable: executable, home: batchPath, sqlite: WindowsPath.string(sqlite), temporary: batchPath
            )
            let (client, _) = try await WindowsCodexClient.connect(worker, home: batch)
            if await client.version == version {
                for item in copied {
                    if Task.isCancelled { break }
                    if let reply: ReadReply = try? await client.request("thread/read", params: ReadRequest(threadId: item.id)),
                       reply.thread.id == item.id, reply.thread.forkedFromId != item.id,
                       let actual = reply.thread.path, sameCopy(actual, item.path),
                       (try? WindowsStorageFile.at(item.source.path)) == item.source {
                        origins[item.id] = ForkOrigin(
                            id: reply.thread.forkedFromId, isSubAgent: reply.thread.source?.isSubAgent == true,
                            parentID: reply.thread.parentThreadId
                        )
                    }
                }
            }
            await client.close()
        } catch {
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        return origins
    }

    private func candidate(_ path: String, archived: Bool) throws -> (relative: String, file: WindowsStorageFile)? {
        let directory = archived ? "archived_sessions" : "sessions"
        let expected = home + "\\" + directory + "\\"
        let path = WindowsPath.normalize(path)
        guard path.lowercased().hasPrefix(expected.lowercased()) else { return nil }
        let plain = path.lowercased().hasSuffix(".jsonl.zst") ? String(path.dropLast(4)) : path
        guard plain.lowercased().hasSuffix(".jsonl") else { return nil }
        for name in [plain, plain + ".zst"] {
            if let file = try WindowsStorageFile.at(name), !file.isDirectory, file.linkCount == 1, file.size > 0 {
                return (String(name.dropFirst(home.count + 1)), file)
            }
        }
        return nil
    }

    private func copy(_ source: WindowsStorageFile, to destination: String) throws -> Bool {
        let url = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: destination, contents: nil) else { return false }
        var retained = false
        defer { if !retained { try? FileManager.default.removeItem(at: url) } }
        retained = try WindowsStorageFile.withHandle(at: source.path, access: DWORD(GENERIC_READ)) { input, original in
            guard original == source else { return false }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            var remaining = source.size
            var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
            while remaining > 0 {
                try Task.checkCancellation()
                var count: DWORD = 0
                let length = DWORD(min(remaining, UInt64(buffer.count)))
                guard buffer.withUnsafeMutableBytes({ ReadFile(input, $0.baseAddress, length, &count, nil) }),
                      count > 0 else { return false }
                try output.write(contentsOf: Data(buffer.prefix(Int(count))))
                remaining -= UInt64(count)
            }
            return WindowsStorageFile(input) == source && (try? WindowsStorageFile.at(source.path)) == source
        } ?? false
        return retained
    }

    private func sameCopy(_ returned: String, _ expected: String) -> Bool {
        let name = expected.lowercased().hasSuffix(".zst") ? String(expected.dropLast(4)) : expected
        return WindowsSessionOperations.samePath(returned, name) || WindowsSessionOperations.samePath(returned, expected)
    }

    private func freeSpace(at path: String) -> UInt64 {
        let name = Array(path.utf16) + [0]
        var available = ULARGE_INTEGER()
        guard name.withUnsafeBufferPointer({ GetDiskFreeSpaceExW($0.baseAddress, &available, nil, nil) }) else { return 0 }
        return available.QuadPart
    }

    private struct ReadRequest: Encodable, Sendable {
        let threadId: Session.ID
        let includeTurns = false
    }

    private struct ReadReply: Decodable, Sendable {
        let thread: ThreadSummary
    }
}
