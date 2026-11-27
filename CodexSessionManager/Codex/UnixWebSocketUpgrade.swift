import CryptoKit
import Foundation
import Network

// Network.framework can frame WebSocket messages on Unix sockets after an explicit HTTP upgrade.
final class UnixWebSocketUpgrade: NWProtocolFramerImplementation {
    static let label = "Codex Unix WebSocket upgrade"
    static let definition = NWProtocolFramer.Definition(implementation: UnixWebSocketUpgrade.self)

    private static let maximumHeaderBytes = 8 * 1_024
    private static let headerTerminator = Data([13, 10, 13, 10])
    private let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        let request = [
            "GET / HTTP/1.1",
            "Host: localhost",
            "Connection: Upgrade",
            "Upgrade: websocket",
            "Sec-WebSocket-Version: 13",
            "Sec-WebSocket-Key: \(key)",
            "",
            ""
        ].joined(separator: "\r\n")
        framer.writeOutput(data: Data(request.utf8))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var requiredBytes = 1
        var accepted = false
        var invalid = false
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: Self.maximumHeaderBytes) {
            buffer, isComplete in
            let bytes = buffer.map { Data($0) } ?? Data()
            guard let end = bytes.range(of: Self.headerTerminator) else {
                invalid = isComplete || bytes.count == Self.maximumHeaderBytes
                requiredBytes = bytes.count + 1
                return 0
            }
            accepted = Self.accepts(String(decoding: bytes[..<end.lowerBound], as: UTF8.self), key: key)
            invalid = !accepted
            return end.upperBound
        }
        if invalid {
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        }
        if accepted {
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
            return 0
        }
        return requiredBytes
    }

    static func accepts(_ header: String, key: String) -> Bool {
        let lines = header.components(separatedBy: "\r\n")
        let status = lines.first?.split(separator: " ").prefix(2).map(String.init)
        guard status == ["HTTP/1.1", "101"] else { return false }

        var fields: [String: [String]] = [:]
        for line in lines.dropFirst() {
            let field = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard field.count == 2 else { return false }
            fields[field[0].lowercased(), default: []].append(field[1].trimmingCharacters(in: .whitespaces))
        }
        let challenge = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
        return fields["sec-websocket-accept"] == [accept]
            && fields["sec-websocket-extensions"] == nil
            && fields["sec-websocket-protocol"] == nil
            && containsToken("websocket", in: fields["upgrade"])
            && containsToken("upgrade", in: fields["connection"])
    }

    private static func containsToken(_ token: String, in fields: [String]?) -> Bool {
        fields?.contains { field in
            field.split(separator: ",").contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == token
            }
        } == true
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool
    ) {
        do {
            try framer.writeOutputNoCopy(length: messageLength)
        } catch {
            framer.markFailed(error: .posix(.EIO))
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
