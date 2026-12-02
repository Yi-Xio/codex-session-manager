import Foundation

struct RestrictedCodexSessionProcess: Sendable {
    let index: CodexRunningIndex
    let home: URL
    let searchPath: String

    func open(
        _ connection: AppServerConnection, in directory: URL,
        fileRules: String, fileParameters: [String: String]
    ) async throws {
        let executable = index.executable.path
        let temporaryPath = directory.path
        let sqliteHome = index.directory.path
        var bindings = fileParameters
        bindings["CODEX"] = executable
        bindings["TEMP"] = temporaryPath
        let profile = """
        (version 1)
        (allow default)
        (deny network*)
        (deny mach-lookup)
        (allow mach-lookup (global-name "com.apple.cfprefsd.agent") (global-name "com.apple.cfprefsd.daemon"))
        (deny process-exec)
        (allow process-exec (literal (param "CODEX")))
        (deny file-write*)
        (allow file-write* (subpath (param "TEMP")) (literal "/dev/null"))
        \(fileRules)
        (deny file-write-create (literal (param "TEMP")))
        """
        let parameters = bindings.sorted(by: { $0.key < $1.key }).flatMap { ["-D", "\($0.key)=\($0.value)"] }
        try await connection.open(
            executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
            arguments: parameters + ["-p", profile, executable, "-c", "sqlite_home=\(sqliteHome)", "--disable", "hooks",
                                     "--disable", "shell_snapshot", "app-server", "--stdio"],
            directory: directory,
            environment: [
                "HOME": temporaryPath, "CFFIXED_USER_HOME": temporaryPath, "TMPDIR": temporaryPath,
                "CODEX_HOME": home.path, "CODEX_SQLITE_HOME": sqliteHome, "PATH": searchPath
            ]
        )
    }
}
