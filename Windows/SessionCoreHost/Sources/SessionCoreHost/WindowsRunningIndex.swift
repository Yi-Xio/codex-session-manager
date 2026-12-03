import Foundation
import WindowsProcessSupport

struct WindowsRunningIndex: Equatable, Sendable {
    let processID: DWORD
    let creationTime: UInt64
    let executable: String
    let databasePath: String
    let databaseIdentity: WindowsStorageFile.Identity

    func stillAtPath() -> Bool {
        guard let file = try? WindowsStorageFile.at(databasePath) else { return false }
        return file.identity == databaseIdentity && file.linkCount == 1 && !file.isDirectory
    }

    static func inspect(_ processID: DWORD) -> Self? {
        guard processID > 0, let process = OpenProcess(
            DWORD(PROCESS_QUERY_INFORMATION | PROCESS_DUP_HANDLE | SYNCHRONIZE), false, processID
        ), let current = GetCurrentProcess() else { return nil }
        defer { CloseHandle(process) }
        guard let owner = user(of: process), owner == user(of: current),
              let creationTime = creationTime(of: process), let executable = executable(of: process),
              let database = database(in: process, current: current),
              WaitForSingleObject(process, 0) == DWORD(WAIT_TIMEOUT) else { return nil }
        let index = Self(
            processID: processID, creationTime: creationTime, executable: executable,
            databasePath: database.path, databaseIdentity: database.identity
        )
        return index.stillAtPath() ? index : nil
    }

    private static func database(in process: HANDLE, current: HANDLE) -> WindowsStorageFile? {
        let flags = PSS_CAPTURE_FLAGS(rawValue: PSS_CAPTURE_HANDLES.rawValue | PSS_CAPTURE_HANDLE_NAME_INFORMATION.rawValue)
        var captured: HPSS?
        guard PssCaptureSnapshot(process, flags, 0, &captured) == DWORD(ERROR_SUCCESS),
              let captured else { return nil }
        defer { _ = PssFreeSnapshot(current, captured) }
        var marker: HPSSWALK?
        guard PssWalkMarkerCreate(nil, &marker) == DWORD(ERROR_SUCCESS), let marker else { return nil }
        defer { _ = PssWalkMarkerFree(marker) }

        var match: WindowsStorageFile?
        var entry = PSS_HANDLE_ENTRY()
        while true {
            let status = PssWalkSnapshot(captured, PSS_WALK_HANDLES, marker, &entry, DWORD(MemoryLayout<PSS_HANDLE_ENTRY>.size))
            if status == DWORD(ERROR_NO_MORE_ITEMS) { return match }
            guard status == DWORD(ERROR_SUCCESS) else { return nil }
            guard let file = indexFile(entry, in: process, current: current) else { continue }
            if let match, match.path != file.path || match.identity != file.identity { return nil }
            match = file
        }
    }

    private static func indexFile(_ entry: PSS_HANDLE_ENTRY, in process: HANDLE, current: HANDLE) -> WindowsStorageFile? {
        guard let typeName = entry.TypeName else { return nil }
        let units = Int(entry.TypeNameLength) / MemoryLayout<WCHAR>.size
        let type = String(decoding: UnsafeBufferPointer(start: typeName, count: units).prefix(while: { $0 != 0 }), as: UTF16.self)
        guard type == "File" else { return nil }
        // File handles can have no name in the snapshot. Duplicate only with access to metadata.
        var duplicate: HANDLE?
        guard DuplicateHandle(process, entry.Handle, current, &duplicate, DWORD(FILE_READ_ATTRIBUTES), false, 0),
              let duplicate else { return nil }
        defer { CloseHandle(duplicate) }
        guard let file = WindowsStorageFile(duplicate), !file.isDirectory,
              file.path.lowercased().hasSuffix("\\state_5.sqlite") else { return nil }
        return file
    }

    private static func executable(of process: HANDLE) -> String? {
        var buffer = [WCHAR](repeating: 0, count: 32_768)
        var length = DWORD(buffer.count)
        guard buffer.withUnsafeMutableBufferPointer({
            QueryFullProcessImageNameW(process, 0, $0.baseAddress, &length)
        }) else { return nil }
        let path = WindowsPath.normalize(String(decoding: buffer.prefix(Int(length)), as: UTF16.self))
        guard let name = path.split(separator: "\\").last?.lowercased(),
              name == "codex.exe" || name == "codex-x86_64-pc-windows-msvc.exe",
              let file = try? WindowsStorageFile.at(path), !file.isDirectory else { return nil }
        return file.path
    }

    private static func creationTime(of process: HANDLE) -> UInt64? {
        var created = FILETIME()
        var exited = FILETIME()
        var kernel = FILETIME()
        var user = FILETIME()
        guard GetProcessTimes(process, &created, &exited, &kernel, &user) else { return nil }
        return (UInt64(created.dwHighDateTime) << 32) | UInt64(created.dwLowDateTime)
    }

    private static func user(of process: HANDLE) -> Data? {
        var token: HANDLE?
        guard OpenProcessToken(process, DWORD(TOKEN_QUERY), &token), let token else { return nil }
        defer { CloseHandle(token) }
        var length: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &length)
        guard length >= DWORD(MemoryLayout<TOKEN_USER>.size), length <= 16_384 else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(length), alignment: MemoryLayout<TOKEN_USER>.alignment)
        defer { buffer.deallocate() }
        guard GetTokenInformation(token, TokenUser, buffer, length, &length),
              let sid = buffer.load(as: TOKEN_USER.self).User.Sid, IsValidSid(sid) else { return nil }
        return Data(bytes: sid, count: Int(GetLengthSid(sid)))
    }
}
