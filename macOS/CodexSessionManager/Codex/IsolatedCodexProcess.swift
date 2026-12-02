import Foundation
import SessionCore

extension AppServerConnection {
    func openIsolatedCodex(
        executable: URL, home: URL, searchPath: String, excludingLibrary: URL? = nil
    ) throws {
        guard let executablePath = canonicalFileSystemPath(executable),
              let homePath = canonicalFileSystemPath(home) else {
            throw AppServerError.launchFailed
        }
        let privateHome = URL(fileURLWithPath: homePath, isDirectory: true)
        var arguments = ["-D", "SCRATCH=\(homePath)"]
        // An exiting child cannot recreate a scratch directory after startup cleanup.
        var profile = """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* (subpath (param "SCRATCH")) (literal "/dev/null"))
        (deny file-write-create (literal (param "SCRATCH")))
        (deny network*)
        (deny mach-lookup)
        """
        if let excludingLibrary {
            arguments += ["-D", "SOURCE=\(excludingLibrary.path)", "-D", "CODEX_EXECUTABLE=\(executablePath)"]
            // A standalone installation can put the CLI executable inside CODEX_HOME.
            profile += """

            (deny file-read* (subpath (param "SOURCE")))
            (allow file-read* (literal (param "CODEX_EXECUTABLE")))
            """
        }
        arguments += ["-p", profile, executablePath, "app-server", "--stdio"]
        try open(
            executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
            arguments: arguments,
            directory: privateHome,
            environment: [
                "HOME": homePath, "CFFIXED_USER_HOME": homePath, "TMPDIR": homePath,
                "CODEX_HOME": homePath, "CODEX_SQLITE_HOME": homePath, "PATH": searchPath
            ]
        )
    }
}
