import Foundation

public struct DemoSessionSource: SessionSource {
    public let catalogScope: SessionCatalogScope = .demo

    public init() {}

    public func loadCatalog() async throws -> SessionCatalog {
        let primaryDirectory = "/演示/个人项目/SwiftUI"
        let secondDirectory = "/演示/团队项目/SwiftUI"
        let missingDirectory = "/演示/旧项目/原型"
        let time = Date.now
        let sessions = [
            Session(
                id: "demo-main",
                directory: primaryDirectory,
                title: "设计会话浏览界面",
                preview: "为会话管理窗口整理目录与列表布局。",
                updatedAt: time,
                isArchived: false,
                forkedFromID: nil,
                parentID: nil,
                attachedToID: nil,
                activity: .running
            ),
            Session(
                id: "demo-child",
                directory: primaryDirectory,
                title: "核对窗口键盘操作",
                preview: "检查分栏之间的焦点和键盘导航。",
                updatedAt: time.addingTimeInterval(-300),
                isArchived: false,
                forkedFromID: "demo-main",
                parentID: nil,
                attachedToID: nil,
                activity: .occupied
            ),
            Session(
                id: "demo-grandchild",
                directory: primaryDirectory,
                title: "检查深色模式和选中态",
                preview: "",
                updatedAt: time.addingTimeInterval(-450),
                isArchived: false,
                forkedFromID: "demo-child",
                parentID: nil,
                attachedToID: nil,
                activity: .unknown
            ),
            Session(
                id: "demo-sibling",
                directory: primaryDirectory,
                title: "调整侧栏间距",
                preview: "",
                updatedAt: time.addingTimeInterval(-600),
                isArchived: false,
                forkedFromID: "demo-main",
                parentID: nil,
                attachedToID: nil,
                activity: .unknown
            ),
            Session(
                id: "demo-archived",
                directory: secondDirectory,
                title: "整理归档会话",
                preview: "核对归档后在列表中显示的元数据。",
                updatedAt: time.addingTimeInterval(-900),
                isArchived: true,
                forkedFromID: "demo-main",
                parentID: nil,
                attachedToID: nil,
                activity: .unknown
            ),
            Session(
                id: "demo-missing",
                directory: missingDirectory,
                title: "旧工作区中的会话",
                preview: "原工作区路径不可用，会话仍可浏览。",
                updatedAt: time.addingTimeInterval(-1_800),
                isArchived: false,
                forkedFromID: "4a816ee6-926c-4aa2-b992-d680a2e031bc",
                parentID: nil,
                attachedToID: nil,
                activity: .unknown
            )
        ]
        return SessionCatalog(sessions: sessions) { $0 == missingDirectory ? .missing : .present }
    }
}
