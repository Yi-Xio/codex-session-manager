import Foundation

public enum CodexRolloutHeader {
    public static func forkOrigin(from header: Data, id: Session.ID) -> ForkOrigin? {
        guard let record = try? JSONDecoder().decode(RolloutForkHeader.self, from: header),
              record.type == "session_meta", record.payload.id == id else { return nil }
        return record.payload.forkOrigin
    }
}

private struct RolloutForkHeader: Decodable {
    let type: String
    let payload: Metadata

    struct Metadata: Decodable {
        let id: String
        let forkedFromID: String?
        let parentThreadID: String?
        let historyMode: String?
        let source: Source?

        enum CodingKeys: String, CodingKey {
            case id, source
            case forkedFromID = "forked_from_id"
            case parentThreadID = "parent_thread_id"
            case historyMode = "history_mode"
        }

        var forkOrigin: ForkOrigin? {
            guard historyMode == "legacy" || historyMode == "paginated" else { return nil }
            for related in [forkedFromID, parentThreadID].compactMap({ $0 }) {
                guard related != id, UUID(uuidString: related) != nil else { return nil }
            }
            return ForkOrigin(id: forkedFromID, isSubAgent: source?.isSubAgent == true, parentID: parentThreadID)
        }
    }

    struct Source: Decodable {
        let isSubAgent: Bool

        private enum CodingKeys: String, CodingKey { case subagent }

        init(from decoder: any Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                isSubAgent = name == "subagent"
            } else {
                isSubAgent = try decoder.container(keyedBy: CodingKeys.self).contains(.subagent)
            }
        }
    }
}
