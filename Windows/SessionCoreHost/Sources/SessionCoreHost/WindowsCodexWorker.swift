import Foundation
import SessionCore
import WindowsProcessSupport

protocol WindowsCodexTransport: AnyObject, Sendable {
    func send(_ message: Data) throws
    func receive() throws -> Data
    func stop()
}

final class WindowsCodexWorker: WindowsCodexTransport, @unchecked Sendable {
    private let process: HANDLE
    private let job: HANDLE
    private let output: HANDLE
    private let writeLock = NSLock()
    private var input: HANDLE?
    private var framer = JSONLineFramer()
    private var lines: [Data] = []

    var processID: DWORD { GetProcessId(process) }

    init(executable: String, home: String, sqlite: String, temporary: String) throws {
        var attributes = SECURITY_ATTRIBUTES()
        attributes.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
        attributes.bInheritHandle = true
        var childInput: HANDLE?
        var childOutput: HANDLE?
        var parentInput: HANDLE?
        var parentOutput: HANDLE?
        var started = false
        defer {
            if let childInput { CloseHandle(childInput) }
            if let childOutput { CloseHandle(childOutput) }
            if !started {
                if let parentInput { CloseHandle(parentInput) }
                if let parentOutput { CloseHandle(parentOutput) }
            }
        }
        guard CreatePipe(&childInput, &parentInput, &attributes, 0),
              CreatePipe(&parentOutput, &childOutput, &attributes, 0),
              let parentInput, let parentOutput,
              SetHandleInformation(parentInput, DWORD(HANDLE_FLAG_INHERIT), 0),
              SetHandleInformation(parentOutput, DWORD(HANDLE_FLAG_INHERIT), 0) else {
            throw AppServerError.launchFailed
        }
        let sinkName = Array("NUL".utf16) + [0]
        let diagnostics = sinkName.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_WRITE), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                        &attributes, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let diagnostics, Int(bitPattern: diagnostics) != -1 else { throw AppServerError.launchFailed }
        defer { CloseHandle(diagnostics) }

        let arguments = [
            executable, "-c", "sqlite_home=\(try Self.tomlString(sqlite))",
            "-c", "check_for_update_on_startup=false", "-c", "analytics.enabled=false",
            "--disable", "daemon_auto_start", "--disable", "hooks", "--disable", "shell_snapshot",
            "--disable", "apps", "--disable", "plugins", "app-server", "--stdio"
        ]
        let executableName = Array(executable.utf16) + [0]
        let directory = Array(temporary.utf16) + [0]
        var command = Array(arguments.map(Self.quotedArgument).joined(separator: " ").utf16) + [0]
        var environment = Self.environment(home: home, sqlite: sqlite, temporary: temporary)
        var worker = CSMWorkerProcess()
        guard CSMStartWorker(executableName, &command, &environment, directory,
                             childInput, childOutput, diagnostics, &worker),
              let process = worker.process, let job = worker.job else { throw AppServerError.launchFailed }
        self.process = process
        self.job = job
        self.input = parentInput
        output = parentOutput
        started = true
    }

    deinit {
        stop()
        CloseHandle(output)
        CloseHandle(process)
        CloseHandle(job)
    }

    func send(_ message: Data) throws {
        try writeLock.withLock {
            guard let input else { throw AppServerError.disconnected }
            var line = message
            line.append(0x0A)
            var written: DWORD = 0
            let accepted = line.withUnsafeBytes {
                WriteFile(input, $0.baseAddress, DWORD($0.count), &written, nil)
            }
            guard accepted, Int(written) == line.count else { throw AppServerError.disconnected }
        }
    }

    func receive() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16 * 1_024)
        while lines.isEmpty {
            var length: DWORD = 0
            let read = bytes.withUnsafeMutableBytes { ReadFile(output, $0.baseAddress, DWORD($0.count), &length, nil) }
            guard read, length > 0 else { throw AppServerError.disconnected }
            lines = try framer.append(Data(bytes.prefix(Int(length))))
        }
        return lines.removeFirst()
    }

    func stop() {
        let stopped = writeLock.withLock {
            guard let input else { return false }
            CloseHandle(input)
            self.input = nil
            return true
        }
        guard stopped else { return }
        if WaitForSingleObject(process, 2_000) == DWORD(WAIT_TIMEOUT) {
            _ = TerminateJobObject(job, DWORD(ERROR_CANCELLED))
            _ = WaitForSingleObject(process, 2_000)
        }
    }

    private static func environment(home: String, sqlite: String, temporary: String) -> [WCHAR] {
        let system = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let proxy = "http://127.0.0.1:1"
        let values = [
            "SystemRoot": system, "windir": system, "PATH": system + "\\System32",
            "TEMP": temporary, "TMP": temporary, "USERPROFILE": temporary,
            "APPDATA": temporary, "LOCALAPPDATA": temporary,
            "CODEX_HOME": home, "CODEX_SQLITE_HOME": sqlite,
            "HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "ALL_PROXY": proxy,
            "GIT_CONFIG_NOSYSTEM": "1"
        ]
        let entries = values.sorted { $0.key.caseInsensitiveCompare($1.key) == .orderedAscending }
        return entries.flatMap { Array("\($0.key)=\($0.value)".utf16) + [0] } + [0]
    }

    private static func quotedArgument(_ value: String) -> String {
        var result = "\""
        var slashes = 0
        for character in value {
            if character == "\\" {
                slashes += 1
                continue
            }
            result += String(repeating: "\\", count: slashes * (character == "\"" ? 2 : 1))
            if character == "\"" { result += "\\" }
            result.append(character)
            slashes = 0
        }
        return result + String(repeating: "\\", count: slashes * 2) + "\""
    }

    private static func tomlString(_ path: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(path), as: UTF8.self)
    }
}
