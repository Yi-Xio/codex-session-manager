import Darwin
import Foundation
import Network
import SessionCore

actor AppServerConnection {
    private struct PendingResponse {
        let continuation: CheckedContinuation<Data, any Error>
        let timeout: Task<Void, Never>
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostics = Pipe()
    private let requestTimeout: Duration
    private var terminalError: (any Error)?
    private var outputTask: Task<Void, Never>?
    private var nextID = 0
    private var pending: [Int: PendingResponse] = [:]
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var framer = JSONLineFramer()
    private var socket: NWConnection?
    private var activityObserver: AsyncThrowingStream<SessionActivityUpdate, any Error>.Continuation?

    init(requestTimeout: Duration = .seconds(20)) {
        self.requestTimeout = requestTimeout
    }

    func open(executable: URL, arguments: [String], directory: URL, environment: [String: String]) throws {
        let (chunks, writer) = AsyncThrowingStream.makeStream(
            of: Data.self,
            bufferingPolicy: .bufferingOldest(128)
        )
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                writer.finish()
            } else if case .dropped = writer.yield(bytes) {
                writer.finish(throwing: AppServerError.invalidResponse)
            }
        }
        diagnostics.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        process.terminationHandler = { [weak self] _ in
            Task { await self?.resumeExitWaiters() }
        }

        // A server can close stdin immediately before a write. Report EPIPE to the caller.
        let inputDescriptor = input.fileHandleForWriting.fileDescriptor
        guard fcntl(inputDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            close(because: AppServerError.launchFailed)
            throw AppServerError.launchFailed
        }
        do {
            try process.run()
        } catch {
            close(because: AppServerError.launchFailed)
            throw AppServerError.launchFailed
        }

        outputTask = Task { [weak self] in
            do {
                for try await bytes in chunks {
                    guard let self else { return }
                    try await self.receive(bytes)
                }
                await self?.close()
            } catch {
                await self?.close(because: error)
            }
        }
    }

    func open(socketPath: String) {
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = 8 * 1_024 * 1_024
        webSocket.skipHandshake = true
        let upgrade = NWProtocolFramer.Options(definition: UnixWebSocketUpgrade.definition)
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.defaultProtocolStack.applicationProtocols = [webSocket, upgrade]
        let connection = NWConnection(to: .unix(path: socketPath), using: parameters)
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(let error), .failed(let error):
                Task { await self?.close(because: AppServerError.socketFailure(String(describing: error))) }
            case .cancelled:
                Task { await self?.close() }
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "local.CodexSessionManager.app-server"))
        outputTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let line = try await Self.receiveWebSocketMessage(connection)
                    guard let self else { return }
                    if let line { try await self.receiveLine(line) }
                }
            } catch {
                await self?.close(because: error)
            }
        }
    }

    func observeActivity() -> AsyncThrowingStream<SessionActivityUpdate, any Error> {
        let (updates, observer) = AsyncThrowingStream.makeStream(
            of: SessionActivityUpdate.self,
            bufferingPolicy: .bufferingOldest(1_024)
        )
        activityObserver = observer
        return updates
    }

    private static func receiveWebSocketMessage(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receiveMessage { data, context, _, error in
                if let error {
                    continuation.resume(throwing: AppServerError.socketFailure(String(describing: error)))
                    return
                }
                let message = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                guard let message, message.opcode != .close else {
                    continuation.resume(throwing: AppServerError.disconnected)
                    return
                }
                if message.opcode == .ping || message.opcode == .pong {
                    continuation.resume(returning: nil)
                    return
                }
                guard message.opcode == .text, let data else {
                    continuation.resume(throwing: AppServerError.invalidResponse)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    func request<Parameters: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, parameters: Parameters
    ) async throws -> Result {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        nextID += 1
        let id = nextID
        let message = try JSONEncoder().encode(AppServerMessage(id: id, method: method, params: parameters))
        let bytes = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task {
                    do {
                        try await Task.sleep(for: requestTimeout)
                        close(because: AppServerError.timedOut)
                    } catch {
                        return
                    }
                }
                pending[id] = PendingResponse(continuation: continuation, timeout: timeout)
                write(message)
            }
        } onCancel: {
            Task { await self.close(because: CancellationError()) }
        }
        return try JSONDecoder().decode(AppServerReply<Result>.self, from: bytes).result
    }

    func notifyInitialized() throws {
        if let terminalError { throw terminalError }
        let message = try JSONEncoder().encode(AppServerMessage<String>(method: "initialized", params: nil))
        write(message)
        if let terminalError { throw terminalError }
    }

    func close(because error: any Error = AppServerError.disconnected) {
        guard terminalError == nil else { return }
        terminalError = error
        socket?.stateUpdateHandler = nil
        socket?.cancel()
        socket = nil
        activityObserver?.finish(throwing: error)
        activityObserver = nil
        output.fileHandleForReading.readabilityHandler = nil
        diagnostics.fileHandleForReading.readabilityHandler = nil
        outputTask?.cancel()
        outputTask = nil
        if process.isRunning { process.terminate() }
        try? input.fileHandleForWriting.close()
        for response in pending.values {
            response.timeout.cancel()
            response.continuation.resume(throwing: error)
        }
        pending.removeAll()
    }

    func closeAndWait() async {
        close()
        guard process.isRunning else { return }
        let forceExit = Task {
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        defer { forceExit.cancel() }
        await withCheckedContinuation { exitWaiters.append($0) }
    }

    private func resumeExitWaiters() {
        for waiter in exitWaiters {
            waiter.resume()
        }
        exitWaiters.removeAll()
    }

    private func write(_ bytes: Data) {
        if let socket {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "json-rpc", metadata: [metadata])
            socket.send(content: bytes, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
                if let error {
                    Task { await self?.close(because: AppServerError.socketFailure(String(describing: error))) }
                }
            })
            return
        }
        var line = bytes
        line.append(0x0A)
        do {
            try input.fileHandleForWriting.write(contentsOf: line)
        } catch {
            close(because: AppServerError.disconnected)
        }
    }

    private func receive(_ bytes: Data) throws {
        for line in try framer.append(bytes) {
            try receiveLine(line)
        }
    }

    private func receiveLine(_ line: Data) throws {
        let decoder = JSONDecoder()
        let header = try decoder.decode(AppServerHeader.self, from: line)
        if header.method != nil {
            if let activityObserver, header.method == "thread/status/changed" {
                let notification = try decoder.decode(ThreadStatusNotification.self, from: line)
                if case .dropped = activityObserver.yield(notification.params.update) {
                    throw AppServerError.invalidResponse
                }
            }
            return
        }
        guard let id = header.id, let response = pending.removeValue(forKey: id) else { return }
        response.timeout.cancel()
        if let error = header.error {
            response.continuation.resume(throwing: AppServerError.rejected(error.code, message: error.message))
        } else {
            response.continuation.resume(returning: line)
        }
    }
}
