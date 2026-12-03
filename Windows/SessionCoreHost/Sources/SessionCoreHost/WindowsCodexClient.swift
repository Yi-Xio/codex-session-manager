import Foundation
import SessionCore

enum WindowsPath {
    static func string(_ url: URL) -> String {
        normalize(url.path(percentEncoded: false))
    }

    static func normalize(_ input: String) -> String {
        var path = input.replacingOccurrences(of: "/", with: "\\")
        if path.hasPrefix("\\\\?\\UNC\\") { path = "\\\\" + path.dropFirst(8) }
        else if path.hasPrefix("\\\\?\\") { path = String(path.dropFirst(4)) }
        else if path.first == "\\", path.dropFirst(2).first == ":" { path.removeFirst() }
        while path.count > 3 && path.last == "\\" { path.removeLast() }
        return path
    }

    static func directoryKey(_ url: URL) -> String {
        string(url.resolvingSymlinksInPath())
    }
}

struct WindowsCodexConfiguration: Sendable {
    let home: URL
    let executable: URL
    let scratch: URL

    static func discover(scratch: URL) throws -> Self {
        let env = ProcessInfo.processInfo.environment
        let user = FileManager.default.homeDirectoryForCurrentUser
        let home = env["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? user.appendingPathComponent(".codex", isDirectory: true)
        let packages = home.appendingPathComponent("packages/app-server-daemon", isDirectory: true)
        var candidates = [packages.appendingPathComponent("current/bin/codex.exe")]
        if let local = env["LOCALAPPDATA"] {
            candidates.append(URL(fileURLWithPath: local).appendingPathComponent("Programs/OpenAI/Codex/bin/codex.exe"))
        }
        candidates += (env["PATH"] ?? "").split(separator: ";").compactMap { directory in
            let path = directory.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let normalized = WindowsPath.normalize(path)
            guard normalized.first == "\\" || normalized.dropFirst().first == ":" else { return nil }
            return URL(fileURLWithPath: path).appendingPathComponent("codex.exe")
        }
        let releases = packages.appendingPathComponent("releases", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: WindowsPath.string(releases)) {
            candidates += names.filter { $0.hasSuffix("-x86_64-pc-windows-msvc") }
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { releases.appendingPathComponent($0).appendingPathComponent("bin/codex.exe") }
        }
        if let path = env["CSM_CODEX_EXECUTABLE"] { candidates.insert(URL(fileURLWithPath: path), at: 0) }
        guard let executable = candidates.first(where: { FileManager.default.fileExists(atPath: WindowsPath.string($0)) }) else {
            throw AppServerError.launchFailed
        }
        return Self(home: home, executable: executable, scratch: scratch)
    }
}

actor WindowsCodexClient {
    typealias IndexEntry = (summary: ThreadSummary, archived: Bool)

    private struct Pending {
        let response: CheckedContinuation<Data, any Error>
        let timeout: Task<Void, Never>
    }

    private let transport: any WindowsCodexTransport
    private let home: URL
    private(set) var version = ""
    var isConnected: Bool { terminal == nil }
    private var nextID = 0
    private var pending: [Int: Pending] = [:]
    private var terminal: (any Error)?
    private var heartbeat: Task<Void, Never>?
    private let activity: AsyncThrowingStream<SessionActivityUpdate, any Error>.Continuation

    private init(
        transport: any WindowsCodexTransport, home: URL,
        activity: AsyncThrowingStream<SessionActivityUpdate, any Error>.Continuation
    ) {
        self.transport = transport
        self.home = home
        self.activity = activity
    }

    static func open(_ configuration: WindowsCodexConfiguration) async throws
        -> (WindowsCodexClient, AsyncThrowingStream<SessionActivityUpdate, any Error>) {
        let socket = configuration.home.appendingPathComponent("app-server-control/app-server-control.sock")
        let transport = try CodexProxySocket(executable: configuration.executable, socket: socket, scratch: configuration.scratch)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try transport.upgrade() }
                group.addTask {
                    try await Task.sleep(for: .seconds(8))
                    transport.stop()
                    throw AppServerError.timedOut
                }
                defer { group.cancelAll() }
                try await group.next()
            }
            let (client, stream) = try await connect(transport, home: configuration.home)
            await client.monitorProxy(transport)
            return (client, stream)
        } catch AppServerError.disconnected {
            transport.stop()
            throw AppServerError.socketFailure("请先打开使用此会话库的 Codex，再重试")
        } catch {
            transport.stop()
            throw error
        }
    }

    static func connect(_ transport: any WindowsCodexTransport, home: URL) async throws
        -> (WindowsCodexClient, AsyncThrowingStream<SessionActivityUpdate, any Error>) {
        let (stream, activity) = AsyncThrowingStream.makeStream(of: SessionActivityUpdate.self)
        let client = WindowsCodexClient(transport: transport, home: home, activity: activity)
        Task.detached { [weak client] in
            do {
                while let client {
                    let message = try transport.receive()
                    try await client.accept(message)
                }
            } catch {
                await client?.close(because: error)
            }
        }
        do {
            try await client.initialize()
            return (client, stream)
        } catch {
            await client.close(because: error)
            throw error
        }
    }

    private func initialize() async throws {
        let handshake: InitializeResponse = try await request("initialize", params: InitializeParameters())
        let actualHome = URL(fileURLWithPath: WindowsPath.normalize(handshake.codexHome), isDirectory: true)
        guard WindowsPath.directoryKey(actualHome).caseInsensitiveCompare(WindowsPath.directoryKey(home)) == .orderedSame else {
            throw AppServerError.unexpectedHome
        }
        version = try handshake.indexedListVersion()
        try transport.send(JSONEncoder().encode(AppServerMessage<String>(method: "initialized", params: nil)))
    }

    func runningIndex() async throws -> WindowsRunningIndex? {
        let response: Diagnostics = try await request("server/diagnostics", params: Empty())
        return await Task.detached { WindowsRunningIndex.inspect(response.process.id) }.value
    }

    func indexedThreads() async throws -> [IndexEntry] {
        try await CodexThreadIndex.indexedThreads { archived, attached in
            try await self.list(archived: archived, attached: attached)
        }
    }

    func list(
        archived: Bool, attached: Session.ID? = nil, ids: [Session.ID]? = nil,
        ancestor: Session.ID? = nil, project: String? = nil
    ) async throws -> [ThreadSummary] {
        try await CodexThreadIndex.list(
            archived: archived, attachedTo: attached, includedIDs: ids, ancestor: ancestor, project: project
        ) { parameters in
            try await self.request("thread/list", params: parameters)
        }
    }

    func indexedThread(_ session: Session, archived: Bool) async throws -> ThreadSummary? {
        let matches = try await list(archived: archived, attached: session.attachedToID, ids: [session.id])
        guard matches.count <= 1, matches.allSatisfy({ $0.id == session.id }) else {
            throw AppServerError.inconsistentCatalog
        }
        guard let thread = matches.first, thread.source?.isGuardianReview != true else { return nil }
        return thread
    }

    private struct Empty: Encodable, Sendable {}

    private struct Diagnostics: Decodable, Sendable {
        let process: Process

        struct Process: Decodable, Sendable {
            let id: UInt32
        }
    }

    func request<Parameters: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Parameters
    ) async throws -> Result {
        try Task.checkCancellation()
        if let terminal { throw terminal }
        nextID += 1
        let id = nextID
        let wire = try JSONEncoder().encode(AppServerMessage(id: id, method: method, params: params))
        let response: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task {
                    do {
                        try await Task.sleep(for: .seconds(20))
                        close(because: AppServerError.timedOut)
                    } catch { }
                }
                pending[id] = Pending(response: continuation, timeout: timeout)
                do { try transport.send(wire) }
                catch { close(because: error) }
            }
        } onCancel: {
            Task { await self.close(because: CancellationError()) }
        }
        return try JSONDecoder().decode(AppServerReply<Result>.self, from: response).result
    }

    func readIndex() async throws -> SessionCatalog {
        try await Self.catalog(indexedThreads(), home: home)
    }

    static func catalog(_ indexed: [IndexEntry], home: URL, origins: [Session.ID: ForkOrigin] = [:]) throws -> SessionCatalog {
        var result: [Session] = []
        var hidden: Set<Session.ID> = []
        var protected: Set<Session.ID> = []
        var incomplete = false
        for row in indexed {
            try Task.checkCancellation()
            var session = row.summary.session(archived: row.archived)
            if row.summary.source?.isGuardianReview == true {
                hidden.insert(session.id)
                protected.formUnion([session.parentID, session.attachedToID].compactMap { $0 })
                continue
            }
            if session.forkedFromID == nil {
                if let origin = origins[session.id]
                    ?? WindowsForkHeader.read(home: home, path: row.summary.path, id: session.id, archived: row.archived) {
                    session = session.resolvingFork(with: origin)
                } else {
                    incomplete = true
                }
            }
            result.append(session)
        }
        return SessionCatalog(
            sessions: result, hiddenSessionIDs: hidden, protectedReviewOwnerIDs: protected,
            hasIncompleteForkMetadata: incomplete, availability: Self.availability
        )
    }

    func close(because error: any Error = AppServerError.disconnected) {
        guard terminal == nil else { return }
        terminal = error
        heartbeat?.cancel()
        heartbeat = nil
        for request in pending.values {
            request.timeout.cancel()
            request.response.resume(throwing: error)
        }
        pending.removeAll()
        transport.stop()
        activity.finish(throwing: error)
    }

    private func monitorProxy(_ proxy: CodexProxySocket) {
        // On Windows the proxy can leave the input pipe open after the server socket goes away.
        heartbeat = Task.detached { [weak self, proxy] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(4))
                    let before = proxy.inboundFrameCount
                    try proxy.ping()
                    try await Task.sleep(for: .seconds(4))
                    if before == proxy.inboundFrameCount {
                        await self?.close()
                        return
                    }
                }
            } catch is CancellationError { }
            catch { await self?.close(because: error) }
        }
    }

    private func accept(_ message: Data) throws {
        let header = try JSONDecoder().decode(AppServerHeader.self, from: message)
        if header.method == "thread/status/changed" {
            let notice = try JSONDecoder().decode(ThreadStatusNotification.self, from: message)
            activity.yield(notice.params.update)
        } else if let id = header.id, let request = pending.removeValue(forKey: id) {
            request.timeout.cancel()
            if let error = header.error {
                request.response.resume(throwing: AppServerError.rejected(error.code, message: error.message))
            } else {
                request.response.resume(returning: message)
            }
        }
    }

    private static func availability(_ directory: String) -> SessionCatalog.Directory.Availability {
        do {
            let path = WindowsPath.normalize(directory)
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return attributes[.type] as? FileAttributeType == .typeDirectory ? .present : .missing
        } catch let failure as CocoaError where failure.code == .fileReadNoSuchFile || failure.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .unknown
        }
    }
}
