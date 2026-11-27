import SwiftUI

@main
struct CodexSessionManagerApp: App {
    var body: some Scene {
        WindowGroup("CodeX 会话管理") {
            SessionWindow(launch: SessionBrowserLaunch(arguments: CommandLine.arguments))
                .frame(minWidth: 720, minHeight: 420)
        }
        .defaultSize(width: 960, height: 620)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands { SidebarCommands() }
    }
}

private struct SessionWindow: View {
    @State private var model: SessionBrowserModel
    private let sourceLabel: LocalizedStringKey?
    private let workspaceLayoutKey: String

    init(launch: SessionBrowserLaunch) {
        _model = State(initialValue: SessionBrowserModel(source: launch.source))
        sourceLabel = launch.label
        workspaceLayoutKey = launch.workspaceLayoutKey
    }

    var body: some View {
        SessionBrowserView(model: model, sourceLabel: sourceLabel, workspaceLayoutKey: workspaceLayoutKey)
    }
}
