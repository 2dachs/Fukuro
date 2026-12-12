import AppKit
import Darwin
import Foundation

struct RunningToolDetector: Sendable {
    /// Bundle IDs of GUI apps plus names of every visible process (CLI tools included).
    @MainActor
    static func snapshot() -> RunningSnapshot {
        let bundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return RunningSnapshot(bundleIDs: bundleIDs, processNames: processNames())
    }

    static func processNames() -> Set<String> {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }

        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let actual = Int(bytes) / MemoryLayout<pid_t>.size

        var names = Set<String>()
        var nameBuffer = [CChar](repeating: 0, count: 256)
        var pathBuffer = [CChar](repeating: 0, count: 4096)

        for pid in pids.prefix(actual) where pid > 0 {
            if proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 {
                names.insert(String(cString: nameBuffer))
            }
            if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 {
                names.insert(URL(fileURLWithPath: String(cString: pathBuffer)).lastPathComponent)
            }
        }
        return names
    }
}
