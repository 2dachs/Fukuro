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
        var names = Set<String>()
        var nameBuffer = [CChar](repeating: 0, count: 256)
        var pathBuffer = [CChar](repeating: 0, count: 4096)

        for pid in allPIDs() where pid > 0 {
            if proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 {
                names.insert(String(cString: nameBuffer))
            }
            if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 {
                names.insert(URL(fileURLWithPath: String(cString: pathBuffer)).lastPathComponent)
            }
            names.formUnion(launchNames(arguments: arguments(of: pid)))
        }
        return names
    }

    /// `proc_listallpids` returns the number of PIDs written (not a byte count).
    static func allPIDs() -> [pid_t] {
        var capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }

        while true {
            capacity += 64
            var pids = [pid_t](repeating: 0, count: capacity)
            let written = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
            guard written > 0 else { return [] }
            // A full buffer may have been truncated; retry with more room.
            if written < capacity { return Array(pids.prefix(written)) }
            capacity *= 2
        }
    }

    /// Names a tool was launched as. CLI tools are often a differently named binary behind a
    /// symlink (`claude` -> `claude.exe`) or a script run by `node` (`gemini`).
    static func launchNames(arguments: [String]) -> Set<String> {
        guard let first = arguments.first else { return [] }
        let command = (first as NSString).lastPathComponent
        var names: Set<String> = command.isEmpty ? [] : [command]

        if command == "node" || command == "bun",
           let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            let name = ((script as NSString).lastPathComponent as NSString).deletingPathExtension
            if !name.isEmpty { names.insert(name) }
        }
        return names
    }

    /// `argv` of a process owned by this user (empty when the kernel refuses).
    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }

        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // Layout: argc, executable path, NUL padding, argv[0], argv[1], …
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        var result: [String] = []
        while index < size, result.count < min(argc, 4) {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            result.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return result
    }
}
