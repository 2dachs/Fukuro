import Foundation

struct MonitorAlert: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case lowDiskSpace
        case rapidAIGrowth
    }

    let kind: Kind
    let title: String
    let message: String

    var id: String { kind.rawValue }
}

struct AlertEvaluator: Sendable {
    static let gigabyte: Int64 = 1_000_000_000

    let lowDiskThresholdBytes: Int64
    let dailyGrowthThresholdBytes: Int64

    init(lowDiskThresholdGB: Int, dailyGrowthThresholdGB: Int) {
        self.lowDiskThresholdBytes = Int64(max(1, lowDiskThresholdGB)) * Self.gigabyte
        self.dailyGrowthThresholdBytes = Int64(max(1, dailyGrowthThresholdGB)) * Self.gigabyte
    }

    func evaluate(availableDiskBytes: Int64?, dailyAIGrowthBytes: Int64) -> [MonitorAlert] {
        var alerts: [MonitorAlert] = []

        if let available = availableDiskBytes, available < lowDiskThresholdBytes {
            alerts.append(MonitorAlert(
                kind: .lowDiskSpace,
                title: "ディスク空き容量が少なくなっています",
                message: "空き容量が \(ByteFormat.string(from: available)) です（しきい値 \(ByteFormat.string(from: lowDiskThresholdBytes)) 未満）"
            ))
        }

        if dailyAIGrowthBytes >= dailyGrowthThresholdBytes {
            alerts.append(MonitorAlert(
                kind: .rapidAIGrowth,
                title: "AI キャッシュが急増しています",
                message: "直近で \(ByteFormat.string(from: dailyAIGrowthBytes)) 増えました。不要なキャッシュを整理できます"
            ))
        }

        return alerts
    }
}

final class AlertCooldownTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let cooldownSeconds: TimeInterval
    private var lastNotified: [MonitorAlert.Kind: Date] = [:]

    init(cooldownSeconds: TimeInterval = 24 * 3600) {
        self.cooldownSeconds = cooldownSeconds
    }

    func filterNotifiable(_ alerts: [MonitorAlert], now: Date = Date()) -> [MonitorAlert] {
        lock.withLock {
            var deliverable: [MonitorAlert] = []
            for alert in alerts {
                if let last = lastNotified[alert.kind], now.timeIntervalSince(last) < cooldownSeconds {
                    continue
                }
                lastNotified[alert.kind] = now
                deliverable.append(alert)
            }
            return deliverable
        }
    }
}
