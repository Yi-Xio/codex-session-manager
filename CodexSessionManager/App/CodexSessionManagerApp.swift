import SwiftUI

@main
struct CodexSessionManagerApp: App {
    @NSApplicationDelegateAdaptor(SessionApplicationDelegate.self) private var applicationDelegate

    var body: some Scene {
        WindowGroup("CodeX 会话管理") {
            SessionWindow(
                launch: SessionBrowserLaunch(arguments: CommandLine.arguments),
                applicationDelegate: applicationDelegate
            )
                .frame(minWidth: 720, minHeight: 420)
        }
        .defaultSize(width: 960, height: 620)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .appTermination) {
                Button("退出 CodeX 会话管理", action: applicationDelegate.quit)
                    .keyboardShortcut("q")
            }
        }
    }
}

private struct SessionWindow: View {
    @State private var model: SessionBrowserModel
    @State private var isStowed = false
    private let applicationDelegate: SessionApplicationDelegate
    private let sourceLabel: LocalizedStringKey?
    private let workspaceLayoutKey: String

    init(launch: SessionBrowserLaunch, applicationDelegate: SessionApplicationDelegate) {
        _model = State(initialValue: SessionBrowserModel(source: launch.source))
        self.applicationDelegate = applicationDelegate
        sourceLabel = launch.label
        workspaceLayoutKey = launch.workspaceLayoutKey
    }

    var body: some View {
        SessionBrowserView(
            model: model, sourceLabel: sourceLabel, workspaceLayoutKey: workspaceLayoutKey,
            isWindowStowed: $isStowed
        )
        .background {
            SessionWindowRegistration(applicationDelegate: applicationDelegate, model: model, isStowed: $isStowed)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
