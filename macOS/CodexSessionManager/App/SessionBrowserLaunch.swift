import SwiftUI
import SessionCore

struct SessionBrowserLaunch {
    let source: any SessionSource
    let label: LocalizedStringKey?
    let workspaceLayoutKey: String

    init(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) {
        if arguments.contains("--demo") {
            source = DemoSessionSource()
            label = "演示数据"
            workspaceLayoutKey = "demoWorkspaceSidebarLayout"
            return
        }
        #if DEBUG
        if let index = arguments.firstIndex(of: "--codex-shared-fixture") {
            source = CodexSharedSessionSource(location: .fixture(path: arguments.dropFirst(index + 1).first))
            label = "共享隔离库"
            workspaceLayoutKey = "fixtureWorkspaceSidebarLayout"
            return
        }
        if let index = arguments.firstIndex(of: "--codex-fixture") {
            let paths = arguments.dropFirst(index + 1)
            let sqlitePath = arguments.firstIndex(of: "--fixture-sqlite-home").map {
                arguments.dropFirst($0 + 1).first ?? ""
            }
            source = CodexFixtureSource(
                libraryPath: paths.first,
                executablePath: paths.dropFirst().first,
                sqlitePath: sqlitePath
            )
            label = "隔离会话库"
            workspaceLayoutKey = "fixtureWorkspaceSidebarLayout"
            return
        }
        #endif
        let home = environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".codex", directoryHint: .isDirectory).path
        source = CodexSharedSessionSource(
            location: .local(homePath: home),
            searchPath: environment["PATH"] ?? "/usr/bin:/bin"
        )
        label = nil
        workspaceLayoutKey = "workspaceSidebarLayout"
    }
}
