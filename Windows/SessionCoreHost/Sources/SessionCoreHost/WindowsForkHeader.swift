import Foundation
import SessionCore
import WinSDK

enum WindowsForkHeader {
    static func read(home: URL, path: String?, id: Session.ID, archived: Bool) -> ForkOrigin? {
        guard let path else { return nil }
        let directory = home.appendingPathComponent(archived ? "archived_sessions" : "sessions", isDirectory: true)
        let prefix = WindowsPath.string(directory).trimmingCharacters(in: CharacterSet(charactersIn: "\\")) + "\\"
        let original = WindowsPath.normalize(path)
        guard original.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let parts = original.dropFirst(prefix.count).split(separator: "\\", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") && !$0.contains("\0") }) else {
            return nil
        }
        let candidate = original.hasSuffix(".jsonl.zst") ? String(original.dropLast(4)) : original
        guard candidate.lowercased().hasSuffix(".jsonl") else { return nil }
        let terminated = Array(candidate.utf16) + [0]
        let handle = terminated.withUnsafeBufferPointer {
            CreateFileW(
                $0.baseAddress, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil,
                DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN), nil
            )
        }
        guard let handle, Int(bitPattern: handle) != -1 else { return nil }
        defer { CloseHandle(handle) }
        var metadata = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &metadata),
              metadata.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == 0 else { return nil }
        var location = [WCHAR](repeating: 0, count: 32_768)
        let limit = DWORD(location.count)
        let count = location.withUnsafeMutableBufferPointer {
            GetFinalPathNameByHandleW(handle, $0.baseAddress, limit, 0)
        }
        guard count > 0, count < limit else { return nil }
        let resolved = WindowsPath.normalize(String(decoding: location.prefix(Int(count)), as: UTF16.self))
        guard resolved.caseInsensitiveCompare(candidate) == .orderedSame else { return nil }
        var header = Data()
        var block = [UInt8](repeating: 0, count: 4_096)
        while header.count < 256 * 1_024 {
            var read: DWORD = 0
            let succeeded = block.withUnsafeMutableBytes { ReadFile(handle, $0.baseAddress, DWORD($0.count), &read, nil) }
            guard succeeded, read > 0 else { return nil }
            let bytes = block.prefix(Int(read))
            if let end = bytes.firstIndex(of: 0x0A) {
                header.append(contentsOf: bytes[..<end])
                return CodexRolloutHeader.forkOrigin(from: header, id: id)
            }
            header.append(contentsOf: bytes)
        }
        return nil
    }
}
