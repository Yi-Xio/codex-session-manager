#if DEBUG
import Foundation
import OSLog
import SessionCore

struct CodexFixtureSource: SessionSource {
    let libraryPath: String?
    let executablePath: String?
    let sqlitePath: String?
    var scratch = CodexScratch(purpose: .fixtureCopy)
    let catalogScope: SessionCatalogScope = .indexed
    private static let logger = Logger(subsystem: "local.CodexSessionManager", category: "fixture-copy")

    @concurrent
    func loadCatalog() async throws -> SessionCatalog {
        let manager = FileManager.default
        guard let libraryPath, libraryPath.hasPrefix("/"),
              let executablePath, executablePath.hasPrefix("/"),
              manager.isExecutableFile(atPath: executablePath) else {
            throw CodexFixtureError.invalidArguments
        }

        let fixture = canonicalDirectoryURL(URL(fileURLWithPath: libraryPath, isDirectory: true))
        let sqliteHome: URL
        if let sqlitePath {
            guard sqlitePath.hasPrefix("/") else { throw CodexFixtureError.invalidArguments }
            sqliteHome = canonicalDirectoryURL(URL(fileURLWithPath: sqlitePath, isDirectory: true))
        } else {
            sqliteHome = fixture
        }
        guard [fixture, sqliteHome].allSatisfy(isInTemporaryDirectory) else {
            throw CodexFixtureError.invalidLocation
        }
        guard !scratch.contains(fixture), !scratch.contains(sqliteHome) else {
            throw CodexFixtureError.managedCopy
        }

        return try await load(
            executable: URL(fileURLWithPath: executablePath),
            library: fixture,
            sqliteHome: sqliteHome
        )
    }

    private func load(
        executable: URL,
        library: URL,
        sqliteHome: URL
    ) async throws -> SessionCatalog {
        let lease = try await scratch.acquireForWork()
        defer { lease.release() }
        try lease.removeAbandonedBatches()
        for _ in 0..<2 {
            let copy = try lease.makeBatch()
            defer {
                do {
                    try lease.removeBatch(named: copy.lastPathComponent)
                } catch {
                    Self.logger.error("Fixture copy remains eligible for cleanup")
                }
            }
            do {
                let snapshot = try CodexFixtureSnapshot(library: library, sqliteHome: sqliteHome)
                try snapshot.copy(to: copy)
                let source = CodexFixtureCopySource(executable: executable, isolatedHome: copy)
                let catalog = try await source.loadCatalog()
                // Codex may resolve stored rollout paths against the fixture.
                try snapshot.validateSource()
                return catalog
            } catch CodexFixtureError.sourceChanged {
                continue
            }
        }
        throw CodexFixtureError.sourceChanged
    }
}

// Indexed rollout paths may still point to the original temporary fixture.
struct CodexFixtureCopySource: SessionSource {
    let executable: URL
    let isolatedHome: URL
    var pageSize = 100
    let catalogScope: SessionCatalogScope = .indexed

    @concurrent
    func loadCatalog() async throws -> SessionCatalog {
        let connection = AppServerConnection()
        do {
            try await connection.openIsolatedCodex(
                executable: executable, home: isolatedHome,
                searchPath: ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            )
            let reader = CodexCatalogReader(pageSize: pageSize, readForkDetailsInIsolatedStore: true)
            try await reader.initialize(connection, expectedHome: isolatedHome)
            let catalog = try await reader.read(connection)
            await connection.closeAndWait()
            try Task.checkCancellation()
            return catalog
        } catch {
            await connection.closeAndWait()
            throw error
        }
    }
}

func isInTemporaryDirectory(_ directory: URL) -> Bool {
    let temporaryRoots = [
        FileManager.default.temporaryDirectory,
        URL(fileURLWithPath: "/tmp", isDirectory: true)
    ].map { canonicalDirectoryURL($0).pathComponents }
    let components = canonicalDirectoryURL(directory).pathComponents
    return temporaryRoots.contains { root in
        components.count > root.count && components.starts(with: root)
    }
}

enum CodexFixtureError: LocalizedError, Equatable {
    case invalidArguments, invalidLocation, managedCopy, noStateDatabase, unsupportedItem, sourceChanged

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            String(localized: "请指定隔离会话库和可执行的 Codex CLI 的绝对路径")
        case .invalidLocation:
            String(localized: "请使用系统临时目录中的隔离会话库和 SQLite 目录")
        case .managedCopy:
            String(localized: "请在 App 的临时副本目录之外选择隔离会话库和 SQLite 目录")
        case .noStateDatabase:
            String(localized: "隔离会话库缺少 Codex 状态数据库")
        case .unsupportedItem:
            String(localized: "隔离会话库包含链接或其他不支持的文件类型")
        case .sourceChanged:
            String(localized: "会话库在刷新期间发生变化。请稍后刷新")
        }
    }
}
#endif
