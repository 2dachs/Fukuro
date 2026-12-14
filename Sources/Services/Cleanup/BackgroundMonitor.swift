import Foundation

/// Runs a lightweight AI cache check every few hours without touching TCC-protected project folders.
@MainActor
final class BackgroundMonitor {
    private let intervalSeconds: UInt64
    private var loopTask: Task<Void, Never>?

    init(intervalHours: Int = 6) {
        self.intervalSeconds = UInt64(max(1, intervalHours)) * 3600
    }

    func start(action: @escaping @MainActor () async -> Void) {
        guard loopTask == nil else { return }
        let interval = intervalSeconds
        loopTask = Task {
            // Delay the first background pass slightly so initial launch stays snappy.
            try? await Task.sleep(for: .seconds(15))
            while !Task.isCancelled {
                await action()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }
}
