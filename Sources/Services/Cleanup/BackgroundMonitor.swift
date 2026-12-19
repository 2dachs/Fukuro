import Foundation

/// Delegates periodic AI cache checks to `NSBackgroundActivityScheduler` (`.utility` QoS).
/// The scheduler fires roughly every hour and only runs the scan when the persisted
/// last-run timestamp is older than the user's configured schedule (daily / weekly).
@MainActor
final class BackgroundMonitor {
    static let schedulerIdentifier = "io.github.2dachs.fukuro.background-scan"
    static let checkIntervalSeconds: TimeInterval = 3600
    static let toleranceSeconds: TimeInterval = 1800

    private var scheduler: NSBackgroundActivityScheduler?

    /// Pure due-check so schedule logic is deterministic and unit-testable.
    static func isDue(
        lastRun: Date?,
        schedule: BackgroundScanSchedule,
        now: Date = Date()
    ) -> Bool {
        guard let requiredInterval = schedule.intervalSeconds else { return false }
        guard let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= requiredInterval
    }

    func start(
        scheduleProvider: @escaping @MainActor () -> BackgroundScanSchedule,
        lastRunProvider: @escaping @MainActor () -> Date?,
        action: @escaping @MainActor () async -> Void
    ) {
        guard scheduler == nil else { return }

        let activity = NSBackgroundActivityScheduler(identifier: Self.schedulerIdentifier)
        activity.repeats = true
        activity.interval = Self.checkIntervalSeconds
        activity.tolerance = Self.toleranceSeconds
        activity.qualityOfService = .utility

        activity.schedule { [weak activity] completion in
            if activity?.shouldDefer == true {
                completion(.deferred)
                return
            }

            Task { @MainActor in
                let schedule = scheduleProvider()
                let lastRun = lastRunProvider()
                if Self.isDue(lastRun: lastRun, schedule: schedule) {
                    await action()
                }
                completion(.finished)
            }
        }

        scheduler = activity
    }

    func stop() {
        scheduler?.invalidate()
        scheduler = nil
    }
}
