import Darwin
import Foundation
import SessionCore

struct CodexSharedSessionSource: LiveSessionSource, SessionMigrationSource, SessionDeletionSource, WorkspaceCleanupSource {
    enum Location: Sendable {
        case local(homePath: String)
        #if DEBUG
        case fixture(path: String?)
        #endif
    }

    let location: Location
    private let searchPath: String
    let catalogScope: SessionCatalogScope = .indexed
    private let forkMetadata: CodexForkMetadataLoader
    private let forkScratch: CodexScratch
    private let migrationScratch: CodexScratch

    init(
        location: Location,
        searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
        scratch: CodexScratch = CodexScratch(),
        migrationScratch: CodexScratch = CodexScratch(purpose: .migration)
    ) {
        self.location = location
        self.searchPath = searchPath
        forkScratch = scratch
        forkMetadata = CodexForkMetadataLoader(scratch: scratch)
        self.migrationScratch = migrationScratch
    }

    @concurrent
    func loadCatalog() async throws -> SessionCatalog {
        try await withConnection { connection, reader, _, _ in
            try await reader.read(connection)
        }
    }

    var supportsMigration: Bool { true }

    @concurrent
    func migrate(_ session: Session, to directory: URL) async throws -> String {
        guard !session.isArchived else { throw CodexSessionMigration.Failure.unavailable }
        return try await withConnection { connection, reader, home, version in
            guard let current = try await reader.indexedEntry(session, archived: false, on: connection),
                  current.session.directory == session.directory else { throw CodexSessionMigration.Failure.changed }
            guard current.session.activity == .notLoaded else { throw CodexSessionMigration.Failure.busy }
            guard let runningIndex = await reader.runningIndex(on: connection) else {
                throw CodexSessionMigration.Failure.storageUnconfirmed
            }
            let migration = CodexSessionMigration(
                index: runningIndex, home: home, version: version,
                searchPath: searchPath, scratch: migrationScratch
            )
            return try await migration.move(current, to: directory, reader: reader, observer: connection)
        }
    }

    func prioritizeForks(in workspaces: [String]) async {
        await forkMetadata.prioritize(in: workspaces)
    }

    @concurrent
    func delete(_ session: Session) async throws {
        try await withConnection { connection, reader, home, version in
            guard let index = await reader.runningIndex(on: connection) else {
                throw CodexSessionDeletion.Failure.storageUnconfirmed
            }
            let deletion = CodexSessionDeletion(
                process: RestrictedCodexSessionProcess(index: index, home: home, searchPath: searchPath),
                version: version, scratch: migrationScratch, forkMetadata: CodexForkMetadataLoader(scratch: forkScratch)
            )
            try await deletion.remove(session, reader: reader, observer: connection)
        }
    }

    @concurrent
    func previewWorkspaceCleanup(at path: String) async throws -> WorkspaceCleanupPreview {
        try await withConnection { connection, reader, home, _ in
            try await CodexWorkspaceCleanupReader(
                catalogReader: reader, connection: connection, forkMetadata: forkMetadata, scratch: forkScratch,
                home: home, searchPath: searchPath
            ).preview(at: path)
        }
    }

    @concurrent
    func cleanupWorkspace(_ request: WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult {
        try await withConnection { connection, reader, home, version in
            guard let index = await reader.runningIndex(on: connection) else {
                throw CodexSessionDeletion.Failure.storageUnconfirmed
            }
            let deletion = CodexSessionDeletion(
                process: RestrictedCodexSessionProcess(index: index, home: home, searchPath: searchPath),
                version: version, scratch: migrationScratch, forkMetadata: CodexForkMetadataLoader(scratch: forkScratch)
            )
            return try await CodexWorkspaceCleanup(
                deletion: deletion,
                previewReader: CodexWorkspaceCleanupReader(
                    catalogReader: reader, connection: connection, forkMetadata: forkMetadata, scratch: forkScratch,
                    home: home, searchPath: searchPath
                ),
                reconnect: { scopes, storage in
                    try await withConnection { observer, reader, currentHome, currentVersion in
                        guard currentHome == home, currentVersion == version else {
                            throw CodexSessionDeletion.Failure.storageUnconfirmed
                        }
                        return try await CodexWorkspaceCleanup.readBack(
                            scopes, deletion: deletion, storage: storage, reader: reader, observer: observer
                        )
                    }
                }
            ).remove(request)
        }
    }

    @concurrent
    func observeCatalog(
        refreshes: AsyncStream<Int>, receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async throws {
        if case .local = location {
            await forkMetadata.cleanAbandonedCopies()
            try? migrationScratch.cleanOnLaunch()
        }
        try await withConnection { connection, reader, home, _ in
            let updates = await connection.observeActivity()
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await update in updates {
                        try Task.checkCancellation()
                        await receive(.activity(update))
                    }
                }
                group.addTask {
                    try await readCatalogs(refreshes, connection: connection, reader: reader, home: home, receive: receive)
                }
                _ = try await group.next()
                group.cancelAll()
            }
        }
    }

    private func readCatalogs(
        _ refreshes: AsyncStream<Int>, connection: AppServerConnection, reader: CodexCatalogReader, home: URL,
        receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async throws {
        var forkTask: Task<Void, Never>?
        do {
            for await request in refreshes {
                try Task.checkCancellation()
                forkTask?.cancel()
                await receive(.readingCatalog(request))
                let (catalog, pendingForks) = try await reader.readIndex(connection)
                let shouldResolveForks = !reader.readForkDetailsInIsolatedStore && !pendingForks.isEmpty
                let initialCatalog: SessionCatalog
                if shouldResolveForks {
                    let cached = try await forkMetadata.cachedOrigins(for: pendingForks, in: home)
                    initialCatalog = catalog.applyingForkOrigins(cached, isIncomplete: cached.count != pendingForks.count)
                } else {
                    initialCatalog = catalog
                }
                await receive(.catalog(initialCatalog, request: request, resolvingForks: shouldResolveForks))

                // Let the previous fork read release its temporary copies before replacing it.
                await forkTask?.value
                try Task.checkCancellation()
                forkTask = shouldResolveForks ? Task(priority: .utility) {
                    await resolveForks(pendingForks, catalog: catalog, initialCatalog: initialCatalog,
                                       home: home, request: request, receive: receive)
                } : nil
            }
        } catch {
            forkTask?.cancel()
            await forkTask?.value
            throw error
        }
        forkTask?.cancel()
        await forkTask?.value
    }

    private func resolveForks(
        _ pendingForks: [IndexedForkRollout], catalog: SessionCatalog, initialCatalog: SessionCatalog, home: URL,
        request: Int, receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async {
        do {
            let result = try await forkMetadata.resolve(
                pendingForks, in: home, searchPath: searchPath, initialWorkspaces: catalog.directories.prefix(2).map(\.id)
            ) { partial in
                await receive(.forkMetadata(catalog.applyingForkOrigins(partial, isIncomplete: true),
                                            request: request, resolvingForks: true))
            }
            try Task.checkCancellation()
            await receive(.forkMetadata(catalog.applyingForkOrigins(
                result.origins, isIncomplete: result.origins.count != pendingForks.count,
                limitedByResources: result.limitedByResources
            ), request: request))
        } catch {
            if !Task.isCancelled { await receive(.forkMetadata(initialCatalog, request: request)) }
        }
    }

    private func withConnection<Result: Sendable>(
        _ read: (AppServerConnection, CodexCatalogReader, URL, String) async throws -> Result
    ) async throws -> Result {
        let endpoint = try resolveEndpoint()

        let connection = AppServerConnection()
        let readForkDetailsInIsolatedStore = switch location {
        case .local: false
        #if DEBUG
        case .fixture: true
        #endif
        }
        let reader = CodexCatalogReader(readForkDetailsInIsolatedStore: readForkDetailsInIsolatedStore)
        do {
            await connection.open(socketPath: endpoint.socket.path)
            let version = try await reader.initialize(connection, expectedHome: endpoint.home)
            #if DEBUG
            if let expectedSQLite = endpoint.expectedSQLite {
                guard try await reader.configuredSQLiteDirectory(on: connection)?.path == expectedSQLite.path else {
                    throw ConnectionError.unexpectedSQLiteHome
                }
            }
            #endif
            let result = try await read(connection, reader, endpoint.home, version)
            await connection.close()
            try Task.checkCancellation()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    private struct Endpoint {
        let home: URL
        let socket: URL
        #if DEBUG
        var expectedSQLite: URL?
        #endif
    }

    private func resolveEndpoint() throws -> Endpoint {
        switch location {
        case .local(let path):
            guard path.hasPrefix("/") else { throw ConnectionError.invalidHome }
            let home = canonicalDirectoryURL(URL(fileURLWithPath: path, isDirectory: true))
            let alias = home.appending(path: "app-server-control", directoryHint: .isDirectory)
                .appending(path: "app-server-control.sock", directoryHint: .notDirectory)
            return Endpoint(home: home, socket: try privateSocket(at: alias))
        #if DEBUG
        case .fixture(let path):
            guard let path, path.hasPrefix("/") else { throw ConnectionError.invalidFixture }
            let fixture = canonicalDirectoryURL(URL(fileURLWithPath: path, isDirectory: true))
            let home = fixture.appending(path: "store", directoryHint: .isDirectory)
            let sqliteHome = fixture.appending(path: "store-sqlite", directoryHint: .isDirectory)
            guard isInTemporaryDirectory(fixture),
                  [home, sqliteHome].allSatisfy({ canonicalFileSystemPath($0) == $0.path }) else {
                throw ConnectionError.invalidFixture
            }
            let alias = fixture.appending(path: "app.sock", directoryHint: .notDirectory)
            let socket = try privateSocket(at: alias)
            guard isInTemporaryDirectory(socket) else { throw ConnectionError.invalidSocket }
            return Endpoint(home: home, socket: socket, expectedSQLite: sqliteHome)
        #endif
        }
    }

    private func privateSocket(at alias: URL) throws -> URL {
        // Codex can publish an alias for a socket in its private temporary directory.
        let socket = alias.resolvingSymlinksInPath()
        var endpoint = stat()
        guard Darwin.lstat(socket.path, &endpoint) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { throw ConnectionError.socketUnavailable }
            throw ConnectionError.invalidSocket
        }
        var directory = stat()
        guard endpoint.st_mode & S_IFMT == S_IFSOCK, endpoint.st_uid == geteuid(),
              endpoint.st_mode & 0o077 == 0,
              Darwin.lstat(socket.deletingLastPathComponent().path, &directory) == 0,
              directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else {
            throw ConnectionError.invalidSocket
        }
        return socket
    }

    enum ConnectionError: LocalizedError, Equatable {
        case invalidHome, socketUnavailable, invalidSocket
        #if DEBUG
        case invalidFixture, unexpectedSQLiteHome
        #endif

        var errorDescription: String? {
            switch self {
            case .invalidHome:
                String(localized: "CODEX_HOME 必须是本机 Codex 会话库的绝对路径")
            case .socketUnavailable:
                String(localized: "找不到此会话库的 Codex 服务。请先打开使用该会话库的 Codex CLI，再重试")
            case .invalidSocket:
                String(localized: "无法验证此会话库的 Codex 连接权限")
            #if DEBUG
            case .invalidFixture:
                String(localized: "请指定系统临时目录中的共享隔离会话库")
            case .unexpectedSQLiteHome:
                String(localized: "Codex 连接的 SQLite 目录与共享隔离库配置不一致")
            #endif
            }
        }
    }
}
