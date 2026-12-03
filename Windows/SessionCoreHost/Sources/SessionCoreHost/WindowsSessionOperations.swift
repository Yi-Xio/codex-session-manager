import Foundation
import SessionCore

enum WindowsOperationError: LocalizedError, Equatable {
    case busy, changed, storageUnconfirmed, invalidDestination, sameDestination, storageDestination
    case resultUnconfirmed, rejected, relationshipsUnconfirmed, blocked

    var errorDescription: String? {
        switch self {
        case .busy: "会话尚未释放或已有会话操作正在执行"
        case .changed: "会话记录或位置已变化，请刷新后重新确认"
        case .storageUnconfirmed: "无法核对 Codex 正在使用的索引及文件权限"
        case .invalidDestination: "所选目录不可用，请重新选择"
        case .sameDestination: "所选目录就是当前工作区"
        case .storageDestination: "无法使用 Codex 存储目录作为工作区"
        case .resultUnconfirmed: "暂时无法确认 Codex 操作结果，请刷新后核对"
        case .rejected: "Codex 拒绝执行，请检查会话占用及存储权限"
        case .relationshipsUnconfirmed: "无法确认会话的分叉关系，请刷新后重试"
        case .blocked: "会话有分叉、附属会话或关联审批记录，无法删除"
        }
    }
}

struct WindowsSessionOperations {
    let observer: WindowsCodexClient
    let home: URL
    let data: URL
    let reconnect: @Sendable () async throws -> WindowsCodexClient

    func migrate(_ session: Session, to destination: String) async throws -> String {
        let lease = try operationLease()
        defer { lease.close() }
        guard !session.isArchived, !session.isSubAgentSession,
              let entry = try await observer.indexedThread(session, archived: false),
              entry.cwd == session.directory else { throw WindowsOperationError.changed }
        guard entry.status.activity == .notLoaded else { throw WindowsOperationError.busy }
        let target = try Self.destination(destination, source: session.directory)
        let store = try await storage()
        guard ![session.directory, target.path].contains(where: store.contains) else {
            throw WindowsOperationError.storageDestination
        }
        let original = try store.rolloutFile(entry.path, session: session)

        let rejected = try await withWorker(store) { worker in
            for client in [observer, worker] {
                guard let current = try await client.indexedThread(session, archived: false),
                      current.cwd == session.directory, current.path == entry.path else {
                    throw WindowsOperationError.changed
                }
                guard current.status.activity == .notLoaded else { throw WindowsOperationError.busy }
            }
            try await verify(store, worker: worker)
            guard try store.requireFile(original.path) == original,
                  try WindowsStorageFile.at(target.path)?.identity == target.identity else {
                throw WindowsOperationError.changed
            }
            do {
                let _: Empty = try await worker.request(
                    "thread/resume", params: Resume(threadId: session.id, cwd: target.path)
                )
                return false
            } catch AppServerError.rejected {
                return true
            } catch {
                // A reply can be lost after Codex has already committed the move.
                return false
            }
        }
        do {
            for attempt in 0..<12 {
                guard try await observer.runningIndex() == store.index else { break }
                let current = try await observer.indexedThread(session, archived: false)
                if let cwd = current?.cwd, Self.samePath(cwd, target.path) { return cwd }
                if rejected, current?.cwd == session.directory { throw WindowsOperationError.rejected }
                if attempt < 11 { try await Task.sleep(for: .milliseconds(200)) }
            }
        } catch WindowsOperationError.rejected {
            throw WindowsOperationError.rejected
        } catch {
            throw WindowsOperationError.resultUnconfirmed
        }
        throw WindowsOperationError.resultUnconfirmed
    }

    func storage() async throws -> WindowsCodexStorage {
        guard let index = try await observer.runningIndex() else { throw WindowsOperationError.storageUnconfirmed }
        return try WindowsCodexStorage(
            home: WindowsPath.string(home), index: index, version: await observer.version
        )
    }

    func withWorker<Result>(
        _ store: WindowsCodexStorage, run: (WindowsCodexClient) async throws -> Result
    ) async throws -> Result {
        let batch = try WindowsScratch(in: data, prefix: "operation")
        defer { withExtendedLifetime(batch) {} }
        try await verify(store)
        let transport = try WindowsCodexWorker(
            executable: store.index.executable, home: store.home, sqlite: store.sqlite,
            temporary: WindowsPath.string(batch.directory)
        )
        let (worker, _) = try await WindowsCodexClient.connect(transport, home: home)
        do {
            guard try await worker.runningIndex()?.processID == transport.processID else {
                throw WindowsOperationError.storageUnconfirmed
            }
            try await verify(store, worker: worker)
            let result = try await run(worker)
            await worker.close()
            return result
        } catch {
            await worker.close()
            throw error
        }
    }

    func operationLease() throws -> WindowsFileLease {
        guard let root = try WindowsStorageFile.at(WindowsPath.string(data)), root.isDirectory else {
            throw WindowsOperationError.storageUnconfirmed
        }
        return try WindowsFileLease(at: root.path + "\\session-operation.lock")
    }

    func verify(_ store: WindowsCodexStorage, worker: WindowsCodexClient? = nil) async throws {
        guard try await observer.runningIndex() == store.index, store.index.stillAtPath() else {
            throw WindowsOperationError.storageUnconfirmed
        }
        if let worker {
            guard await worker.version == store.version,
                  let active = try await worker.runningIndex(),
                  active.databaseIdentity == store.index.databaseIdentity,
                  Self.samePath(active.databasePath, store.index.databasePath),
                  Self.samePath(active.executable, store.index.executable) else {
                throw WindowsOperationError.storageUnconfirmed
            }
        }
        try store.validateWritableFiles()
    }

    func readbackConnection(_ store: WindowsCodexStorage) async throws -> WindowsCodexClient {
        if (try? await observer.runningIndex()) == store.index { return observer }
        let connected = try await reconnect()
        guard await connected.version == store.version, let current = try await connected.runningIndex(),
              current.databaseIdentity == store.index.databaseIdentity,
              Self.samePath(current.databasePath, store.index.databasePath),
              Self.samePath(current.executable, store.index.executable) else {
            throw WindowsOperationError.storageUnconfirmed
        }
        return connected
    }

    private static func destination(_ path: String, source: String) throws -> WindowsStorageFile {
        guard let destination = try? WindowsStorageFile.at(path), destination.isDirectory else {
            throw WindowsOperationError.invalidDestination
        }
        let original = try? WindowsStorageFile.at(source)
        guard original?.identity != destination.identity, !samePath(source, destination.path) else {
            throw WindowsOperationError.sameDestination
        }
        return destination
    }

    static func samePath(_ first: String, _ second: String) -> Bool {
        WindowsPath.normalize(first).caseInsensitiveCompare(WindowsPath.normalize(second)) == .orderedSame
    }

    struct Empty: Codable, Sendable {}

    private struct Resume: Encodable, Sendable {
        let threadId: Session.ID
        let cwd: String
        let excludeTurns = true
        let sandbox = "read-only"
        let approvalPolicy = "never"
    }
}

struct WindowsCodexStorage {
    let home: String
    let sqlite: String
    let index: WindowsRunningIndex
    let version: String

    init(home: String, index: WindowsRunningIndex, version: String) throws {
        guard let directory = try WindowsStorageFile.at(home), directory.isDirectory,
              let separator = index.databasePath.lastIndex(of: "\\"), !version.isEmpty else {
            throw WindowsOperationError.storageUnconfirmed
        }
        self.home = directory.path
        sqlite = String(index.databasePath[..<separator])
        self.index = index
        self.version = version
    }

    func contains(_ path: String) -> Bool {
        let normalized = WindowsPath.normalize(path).lowercased()
        return [home, sqlite].contains { store in
            normalized == store.lowercased() || normalized.hasPrefix(store.lowercased() + "\\")
        }
    }

    func validateWritableFiles() throws {
        let databases = ["state_5", "goals_1", "logs_2", "memories_1", "queue_1", "thread_history_1"]
        for database in databases {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                try validateFile(sqlite + "\\\(database).sqlite\(suffix)")
            }
        }
        for name in ["session_index.jsonl", "session_index.jsonl.lock", "installation_id", ".sandbox_migration"] {
            try validateFile(home + "\\" + name)
        }
        for name in ["sessions", "archived_sessions", "thread-writer-locks"] {
            if let directory = try WindowsStorageFile.at(home + "\\" + name), !directory.isDirectory {
                throw WindowsOperationError.storageUnconfirmed
            }
        }
    }

    func rollout(_ path: String?, session: Session) throws -> String {
        let root = home + (session.isArchived ? "\\archived_sessions\\" : "\\sessions\\")
        guard let path, WindowsPath.normalize(path).lowercased().hasPrefix(root.lowercased()) else {
            throw WindowsOperationError.storageUnconfirmed
        }
        let normalized = WindowsPath.normalize(path)
        let components = normalized.dropFirst(root.count).split(separator: "\\", omittingEmptySubsequences: false)
        let expectedCount = session.isArchived ? 1 : 4
        guard components.count == expectedCount, let filename = components.last,
              components.dropLast().allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let match = filename.wholeMatch(of: /rollout-[0-9T:+-]+-([0-9a-fA-F-]{36})(?:_([0-9a-fA-F-]{36}))?\.jsonl(?:\.zst)?/),
              let thread = UUID(uuidString: session.id), UUID(uuidString: String(match.1)) == thread,
              match.2.map({ UUID(uuidString: String($0)) != nil }) ?? true else {
            throw WindowsOperationError.storageUnconfirmed
        }
        return normalized
    }

    func file(_ path: String) throws -> WindowsStorageFile? {
        guard let file = try WindowsStorageFile.at(path) else { return nil }
        guard !file.isDirectory, file.linkCount == 1 else { throw WindowsOperationError.storageUnconfirmed }
        return file
    }

    func rolloutFile(_ path: String?, session: Session) throws -> WindowsStorageFile {
        let indexed = try rollout(path, session: session)
        if let file = try file(indexed) { return file }
        let alternate = indexed.hasSuffix(".zst") ? String(indexed.dropLast(4)) : indexed + ".zst"
        return try requireFile(alternate)
    }

    func requireFile(_ path: String) throws -> WindowsStorageFile {
        guard let file = try file(path) else { throw WindowsOperationError.storageUnconfirmed }
        return file
    }

    private func validateFile(_ path: String) throws {
        _ = try file(path)
    }
}
