import Foundation
import SessionCore
import WinSDK

final class CodexProxySocket: WindowsCodexTransport, @unchecked Sendable {
    private let process: Process
    private let writer: FileHandle
    private let reader: FileHandle
    private let writeLock = NSLock()
    private let trafficLock = NSLock()
    private var frameCount: UInt64 = 0
    private let maximumMessageBytes = 8 * 1_024 * 1_024

    init(executable: URL, socket: URL, scratch: URL) throws {
        let proxyHome = scratch.appendingPathComponent("codex", isDirectory: true)
        let temporary = proxyHome.appendingPathComponent("temp", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let input = Pipe()
        let output = Pipe()
        let proxy = Process()
        proxy.executableURL = executable
        proxy.currentDirectoryURL = scratch
        proxy.arguments = ["app-server", "proxy", "--sock", WindowsPath.string(socket)]
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("OPENAI_") && !$0.key.hasPrefix("CODEX_")
        }
        environment["CODEX_HOME"] = WindowsPath.string(proxyHome)
        environment["TEMP"] = WindowsPath.string(temporary)
        environment["TMP"] = environment["TEMP"]
        proxy.environment = environment
        proxy.standardInput = input
        proxy.standardOutput = output
        proxy.standardError = FileHandle.nullDevice
        try proxy.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        process = proxy
        writer = input.fileHandleForWriting
        reader = output.fileHandleForReading
    }

    func upgrade() throws {
        let value = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let request = [
            "GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
            "Sec-WebSocket-Key: \(value)", "Sec-WebSocket-Version: 13", "", ""
        ].joined(separator: "\r\n")
        try writer.write(contentsOf: Data(request.utf8))
        let ending = Data([13, 10, 13, 10])
        var response = Data()
        while !response.suffix(4).elementsEqual(ending) {
            guard response.count < 16_384 else { throw AppServerError.invalidResponse }
            response.append(try readExactly(1))
        }
        let lines = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true else {
            throw AppServerError.socketFailure("Codex 未接受连接升级")
        }
        let expected = try Self.webSocketAccept(for: value)
        guard lines.dropFirst().contains(where: { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "sec-websocket-accept"
                && parts[1].trimmingCharacters(in: .whitespaces) == expected
        }) else { throw AppServerError.invalidResponse }
    }

    func send(_ message: Data) throws {
        try writeFrame(message, opcode: 1)
    }

    func ping() throws {
        try writeFrame(Data(), opcode: 9)
    }

    var inboundFrameCount: UInt64 {
        trafficLock.withLock { frameCount }
    }

    func receive() throws -> Data {
        var message = Data()
        var hasStart = false
        while true {
            let frame = try readExactly(2)
            let final = frame[0] & 0x80 != 0
            let opcode = frame[0] & 0x0F
            guard frame[0] & 0x70 == 0, frame[1] & 0x80 == 0 else { throw AppServerError.invalidResponse }
            var size = UInt64(frame[1] & 0x7F)
            if size == 126 || size == 127 {
                let count = size == 126 ? 2 : 8
                size = try readExactly(count).reduce(0) { $0 << 8 | UInt64($1) }
            }
            guard size <= UInt64(maximumMessageBytes - message.count) else { throw AppServerError.invalidResponse }
            let payload = try readExactly(Int(size))
            trafficLock.withLock { frameCount &+= 1 }
            if opcode == 8 { throw AppServerError.disconnected }
            if opcode == 9 || opcode == 10 {
                guard final, size <= 125 else { throw AppServerError.invalidResponse }
                if opcode == 9 { try writeFrame(payload, opcode: 10) }
                continue
            }
            guard hasStart ? opcode == 0 : opcode == 1 else { throw AppServerError.invalidResponse }
            hasStart = true
            message.append(payload)
            if final { return message }
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            guard let bytes = try reader.read(upToCount: count - buffer.count), !bytes.isEmpty else {
                throw AppServerError.disconnected
            }
            buffer.append(bytes)
        }
        return buffer
    }

    private func writeFrame(_ message: Data, opcode: UInt8) throws {
        guard message.count <= maximumMessageBytes else { throw AppServerError.invalidResponse }
        var frame = Data([0x80 | opcode])
        switch message.count {
        case 0..<126:
            frame.append(0x80 | UInt8(message.count))
        case 126...65_535:
            frame.append(0xFE)
            frame.append(UInt8(message.count >> 8))
            frame.append(UInt8(truncatingIfNeeded: message.count))
        default:
            frame.append(0xFF)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8(truncatingIfNeeded: UInt64(message.count) >> shift))
            }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        frame.append(contentsOf: mask)
        frame.append(contentsOf: message.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        try writeLock.withLock { try writer.write(contentsOf: frame) }
    }

    private static func webSocketAccept(for key: String) throws -> String {
        let algorithm = Array("SHA1".utf16) + [0]
        var provider: BCRYPT_ALG_HANDLE?
        let status = algorithm.withUnsafeBufferPointer {
            BCryptOpenAlgorithmProvider(&provider, $0.baseAddress, nil, 0)
        }
        guard status == 0, let provider else { throw AppServerError.invalidResponse }
        defer { BCryptCloseAlgorithmProvider(provider, 0) }
        var input = Array((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        var digest = [UInt8](repeating: 0, count: 20)
        let inputCount = ULONG(input.count)
        let digestCount = ULONG(digest.count)
        let hashed = input.withUnsafeMutableBufferPointer { bytes in
            digest.withUnsafeMutableBufferPointer {
                BCryptHash(provider, nil, 0, bytes.baseAddress, inputCount, $0.baseAddress, digestCount)
            }
        }
        guard hashed == 0 else { throw AppServerError.invalidResponse }
        return Data(digest).base64EncodedString()
    }
}
