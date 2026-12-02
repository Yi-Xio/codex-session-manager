import Foundation
import SessionCore

struct CodexSessionMigration: Sendable {
    let index: CodexRunningIndex
    let home: URL
    let version: String
    let searchPath: String
    let scratch: CodexScratch

    func move(
        _ entry: CodexCatalogReader.IndexedEntry, to destination: URL,
        reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws -> String {
        let session = entry.session
        let target = try destinationPath(destination, source: session.directory)
        guard let lease = try scratch.acquire() else { throw Failure.busy }
        defer { lease.release() }
        try lease.removeAbandonedBatches()
        let temporaryDirectory = try lease.makeBatch()
        defer { try? lease.removeBatch(named: temporaryDirectory.lastPathComponent) }

        let connection = AppServerConnection()
        let storage = CodexDeletionStorage(home: home, sqlite: index.directory)
        do {
            guard await reader.runningIndex(on: observer) == index, index.database.stillAtPath() else {
                throw Failure.storageUnconfirmed
            }
            // Starting a Codex worker can already write to the opened storage.
            let originalRollout = try validateFiles(in: storage, rollout: entry.rollout)
            try await open(connection, in: temporaryDirectory)
            guard try await reader.initialize(connection, expectedHome: home) == version else {
                throw Failure.versionMismatch
            }
            guard await reader.runningIndex(on: connection)?.database == index.database else {
                throw Failure.storageUnconfirmed
            }
            guard let current = try await reader.indexedEntry(session, archived: false, on: connection),
                  let shared = try await reader.indexedEntry(session, archived: false, on: observer),
                  current.session.directory == session.directory, shared.session.directory == session.directory,
                  current.path == entry.path, shared.path == entry.path else {
                throw Failure.changed
            }
            guard current.session.activity == .notLoaded, shared.session.activity == .notLoaded else { throw Failure.busy }
            guard await reader.runningIndex(on: observer) == index,
                  await reader.runningIndex(on: connection)?.database == index.database,
                  index.database.stillAtPath() else {
                throw Failure.storageUnconfirmed
            }
            guard try validateFiles(in: storage, rollout: entry.rollout) == originalRollout else {
                throw Failure.changed
            }
            try await Self.resumeAndVerify(session, at: target, on: connection, reader: reader, observer: observer)
            await connection.closeAndWait()
        } catch {
            await connection.closeAndWait()
            throw error
        }
        guard await reader.runningIndex(on: observer) == index,
              let confirmed = try? await reader.indexedSession(session, on: observer),
              confirmed.directory == target else { throw SessionMigrationError.resultUnconfirmed }
        return confirmed.directory
    }

    private func validateFiles(
        in storage: CodexDeletionStorage, rollout: IndexedForkRollout
    ) throws -> IndexedForkRollout.Snapshot {
        do {
            try storage.validateWritableFiles()
            return try rollout.snapshot(in: home)
        } catch {
            throw Failure.storageFilesUnconfirmed
        }
    }

    private func destinationPath(_ destination: URL, source: String) throws -> String {
        guard destination.isFileURL, let path = canonicalFileSystemPath(destination),
              (try? destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw Failure.invalidDirectory
        }
        let original = canonicalDirectoryURL(URL(fileURLWithPath: source, isDirectory: true))
        guard path != original.path else { throw Failure.sameDirectory }
        let target = URL(fileURLWithPath: path, isDirectory: true)
        for storage in [home, index.directory] where [original, target].contains(where: { workspace in
            workspace.pathComponents.starts(with: storage.pathComponents)
        }) {
            throw Failure.storageOverlap
        }
        return path
    }

    private func open(_ connection: AppServerConnection, in temporaryDirectory: URL) async throws {
        let rules = """
        (allow file-write* (subpath (param "STORE")) (subpath (param "SQLITE")))
        (deny file-write-create file-write-unlink (literal (param "INDEX")))
        """
        try await RestrictedCodexSessionProcess(index: index, home: home, searchPath: searchPath).open(
            connection, in: temporaryDirectory, fileRules: rules,
            fileParameters: ["STORE": home.path, "SQLITE": index.directory.path, "INDEX": index.database.url.path]
        )
    }

    static func resumeAndVerify(
        _ session: Session, at target: String, on connection: AppServerConnection,
        reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws {
        let rejected: Bool
        do {
            let _: ResumeResponse = try await connection.request(
                "thread/resume", parameters: ResumeParameters(threadId: session.id, cwd: target)
            )
            rejected = false
        } catch AppServerError.rejected {
            rejected = true
        } catch {
            // A disconnect can occur after Codex has applied the request.
            rejected = false
        }

        do {
            for attempt in 0..<12 {
                let indexed = try await reader.indexedSession(session, on: observer)
                if indexed?.directory == target { return }
                if rejected, indexed?.directory == session.directory { throw Failure.rejected }
                if attempt < 11 { try await Task.sleep(for: .milliseconds(200)) }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw SessionMigrationError.resultUnconfirmed
        }
        throw SessionMigrationError.resultUnconfirmed
    }

    enum Failure: LocalizedError {
        case invalidDirectory, sameDirectory, storageOverlap, busy, changed, unavailable, versionMismatch
        case rejected, storageUnconfirmed, storageFilesUnconfirmed

        var errorDescription: String? {
            switch self {
            case .invalidDirectory: String(localized: "所选目录不可用，请重新选择")
            case .sameDirectory: String(localized: "所选目录就是当前工作区")
            case .storageOverlap: String(localized: "无法将 Codex 存储目录内的路径用作迁移工作区")
            case .busy: String(localized: "会话或迁移服务忙，请稍后重试")
            case .changed: String(localized: "会话已变化，请刷新后重试")
            case .unavailable: String(localized: "无法确认可用于迁移的本机 Codex 或存储目录")
            case .versionMismatch: String(localized: "用于迁移的 Codex 与当前服务版本不同")
            case .storageUnconfirmed: String(localized: "无法确认正在运行的 Codex 与迁移进程使用同一个索引，无法提交迁移")
            case .storageFilesUnconfirmed: String(localized: "无法核对 Codex 存储文件的身份与链接，迁移未执行")
            case .rejected: String(localized: "Codex 拒绝迁移。请在 Codex 中检查会话占用和项目配置")
            }
        }
    }

    private struct ResumeParameters: Encodable, Sendable {
        let threadId: Session.ID
        let cwd: String
        let excludeTurns = true
        let sandbox = "read-only"
        let approvalPolicy = "never"
    }

    private struct ResumeResponse: Decodable, Sendable {}
}
