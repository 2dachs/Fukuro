import Foundation

struct CommandOutcome: Sendable, Equatable {
    let exitCode: Int32
    let output: String
    let timedOut: Bool

    var succeeded: Bool { exitCode == 0 && !timedOut }

    var shortMessage: String {
        if timedOut { return "タイムアウトしました" }
        let line = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return line.map { String($0.prefix(120)) } ?? "終了コード \(exitCode)"
    }
}

protocol ToolCommandRunning: Sendable {
    func resolveBinary(for spec: CommandSpec) -> URL?
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome
}

struct ToolCommandRunner: ToolCommandRunning {
    let home: URL
    let timeout: TimeInterval
    let extraSearchDirectories: [String]

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: TimeInterval = 120,
        extraSearchDirectories: [String] = []
    ) {
        self.home = home
        self.timeout = timeout
        self.extraSearchDirectories = extraSearchDirectories
    }

    /// GUI apps don't inherit the shell PATH, so look in well-known places by absolute path.
    func resolveBinary(for spec: CommandSpec) -> URL? {
        guard let name = spec.command.first else { return nil }
        let fileManager = FileManager.default
        var candidates: [String] = spec.binaryCandidates.map { expand($0) }

        if name.contains("/") {
            candidates.append(expand(name))
        } else {
            let directories = extraSearchDirectories + [
                "/opt/homebrew/bin", "/usr/local/bin",
                home.appendingPathComponent(".local/bin").path,
                home.appendingPathComponent(".bun/bin").path,
                "/usr/bin",
            ]
            candidates += directories.map { $0 + "/" + name }
        }

        return candidates.first { fileManager.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        let timeout = self.timeout
        let path = (["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            + [home.appendingPathComponent(".local/bin").path, home.appendingPathComponent(".bun/bin").path])
            .joined(separator: ":")

        return await withCheckedContinuation { continuation in
            let state = RunState()
            let process = Process()
            process.executableURL = binary
            process.arguments = Array(spec.command.dropFirst())
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { state.append(data) }
            }

            process.terminationHandler = { finished in
                pipe.fileHandleForReading.readabilityHandler = nil
                state.append(pipe.fileHandleForReading.availableData)
                let outcome = CommandOutcome(
                    exitCode: finished.terminationStatus,
                    output: state.text,
                    timedOut: state.timedOut
                )
                if state.finish() { continuation.resume(returning: outcome) }
            }

            do {
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                if state.finish() {
                    continuation.resume(returning: CommandOutcome(
                        exitCode: -1,
                        output: error.localizedDescription,
                        timedOut: false
                    ))
                }
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    state.markTimedOut()
                    process.terminate()
                }
            }
        }
    }

    private func expand(_ path: String) -> String {
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))).path }
        return path
    }
}

private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var didTimeOut = false
    private var didFinish = false

    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if buffer.count < 64 * 1024 { buffer.append(data) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: buffer, as: UTF8.self)
    }

    var timedOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return didTimeOut
    }

    func markTimedOut() {
        lock.lock(); defer { lock.unlock() }
        didTimeOut = true
    }

    /// Returns true exactly once.
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if didFinish { return false }
        didFinish = true
        return true
    }
}
