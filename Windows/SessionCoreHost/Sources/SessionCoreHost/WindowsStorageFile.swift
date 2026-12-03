import Foundation
import WinSDK

struct WindowsStorageFile: Equatable, Sendable {
    struct Identity: Hashable, Sendable {
        let volume: DWORD
        let number: UInt64
    }

    let path: String
    let identity: Identity
    let isDirectory: Bool
    let linkCount: DWORD
    let size: UInt64
    let modified: UInt64

    init?(_ handle: HANDLE) {
        var metadata = BY_HANDLE_FILE_INFORMATION()
        guard GetFileType(handle) == DWORD(FILE_TYPE_DISK), GetFileInformationByHandle(handle, &metadata),
              metadata.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 else { return nil }
        var buffer = [WCHAR](repeating: 0, count: 32_768)
        let capacity = DWORD(buffer.count)
        let length = buffer.withUnsafeMutableBufferPointer {
            GetFinalPathNameByHandleW(handle, $0.baseAddress, capacity, 0)
        }
        guard length > 0, length < capacity else { return nil }
        path = WindowsPath.normalize(String(decoding: buffer.prefix(Int(length)), as: UTF16.self))
        identity = Identity(
            volume: metadata.dwVolumeSerialNumber,
            number: Self.combine(high: metadata.nFileIndexHigh, low: metadata.nFileIndexLow)
        )
        isDirectory = metadata.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
        linkCount = metadata.nNumberOfLinks
        size = Self.combine(high: metadata.nFileSizeHigh, low: metadata.nFileSizeLow)
        modified = Self.combine(high: metadata.ftLastWriteTime.dwHighDateTime, low: metadata.ftLastWriteTime.dwLowDateTime)
    }

    static func at(_ path: String) throws -> Self? {
        try withHandle(at: path, access: DWORD(FILE_READ_ATTRIBUTES)) { _, file in file }
    }

    static func withHandle<Result>(
        at path: String, access: DWORD, use: (HANDLE, Self) throws -> Result
    ) throws -> Result? {
        let name = WindowsPath.normalize(path)
        let components = name.components(separatedBy: "\\")
        guard components.count >= 2, let drive = components.first,
              drive.utf8.count == 2, drive.hasSuffix(":"),
              name.count == 3 || components.dropFirst().allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") && !$0.contains("\0")
              }) else { throw CocoaError(.fileReadNoPermission) }
        let encoded = Array(("\\\\?\\" + name).utf16) + [0]
        let handle = encoded.withUnsafeBufferPointer {
            CreateFileW(
                $0.baseAddress, access, DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS), nil
            )
        }
        guard let handle, Int(bitPattern: handle) != -1 else {
            let code = GetLastError()
            if code == DWORD(ERROR_FILE_NOT_FOUND) || code == DWORD(ERROR_PATH_NOT_FOUND) { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { CloseHandle(handle) }
        guard let file = Self(handle), file.path.caseInsensitiveCompare(name) == .orderedSame else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try use(handle, file)
    }

    private static func combine(high: DWORD, low: DWORD) -> UInt64 {
        (UInt64(high) << 32) | UInt64(low)
    }
}
