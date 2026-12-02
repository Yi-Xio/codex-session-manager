import Foundation

public enum AppServerError: LocalizedError {
    case launchFailed
    case disconnected
    case timedOut
    case invalidResponse
    case rejected(Int, message: String? = nil)
    case repeatedCursor
    case inconsistentCatalog
    case unexpectedHome
    case unsupportedVersion(reported: String, minimum: String)
    case socketFailure(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed:
            String(localized: "无法启动 Codex CLI")
        case .disconnected:
            String(localized: "Codex 读取连接已关闭")
        case .timedOut:
            String(localized: "Codex 读取请求超时")
        case .invalidResponse:
            String(localized: "Codex 返回的数据格式无法读取")
        case .rejected(let code, _):
            String(localized: "Codex 拒绝读取请求（错误 \(code)）")
        case .repeatedCursor:
            String(localized: "Codex 返回了重复的分页游标")
        case .inconsistentCatalog:
            String(localized: "Codex 返回了重复会话或不一致的附属关系。请刷新重试")
        case .unexpectedHome:
            String(localized: "Codex 服务连接的会话库与请求的路径不同")
        case .unsupportedVersion(let reported, let minimum):
            String(localized: "Codex 服务版本为 \(reported)。读取现有索引需要 \(minimum) 或更新版本")
        case .socketFailure(let reason):
            String(localized: "共享 Codex 连接失败（\(reason)）")
        }
    }
}

public struct AppServerMessage<Parameters: Encodable>: Encodable {
    var id: Int?
    let method: String
    let params: Parameters?

    public init(id: Int? = nil, method: String, params: Parameters?) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct AppServerHeader: Decodable {
    public let id: Int?
    public let method: String?
    public let error: RPCError?

    public struct RPCError: Decodable {
        public let code: Int
        public let message: String?
    }

    enum CodingKeys: String, CodingKey {
        case id, method, error
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        method = try values.decodeIfPresent(String.self, forKey: .method)
        id = method == nil ? try values.decode(Int.self, forKey: .id) : nil
        error = try values.decodeIfPresent(RPCError.self, forKey: .error)
    }
}

public struct AppServerReply<Result: Decodable>: Decodable {
    public let result: Result
}

public struct JSONLineFramer {
    private var buffer = Data()
    private let maximumLineBytes = 8 * 1_024 * 1_024

    public init() {}

    public mutating func append(_ bytes: Data) throws -> [Data] {
        buffer.append(bytes)
        var lines: [Data] = []
        var start = buffer.startIndex
        while let end = buffer[start...].firstIndex(of: 0x0A) {
            guard end - start <= maximumLineBytes else { throw AppServerError.invalidResponse }
            if end != start {
                lines.append(Data(buffer[start..<end]))
            }
            start = buffer.index(after: end)
        }
        if start != buffer.startIndex {
            buffer.removeSubrange(..<start)
        }
        guard buffer.count <= maximumLineBytes else { throw AppServerError.invalidResponse }
        return lines
    }
}
