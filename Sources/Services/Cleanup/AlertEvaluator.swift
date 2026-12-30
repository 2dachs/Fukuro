import Foundation

struct MonitorAlert: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Equatable, Sendable {
        case lowDiskSpace
        case rapidAIGrowth
        case safeReclaimable

        /// Only urgent low-disk warnings turn the menu bar owl icon orange.
        /// Rapid growth and safe reclaimable alerts are surfaced inside the popover banner.
        var highlightsStatusBarIcon: Bool {
            self == .lowDiskSpace
        }
    }

    let kind: Kind
    let title: String
    let message: String

    var id: String { kind.rawValue }
    var highlightsStatusBarIcon: Bool { kind.highlightsStatusBarIcon }
}

struct AlertKindState: Codable, Equatable, Sendable {
    var isActive: Bool
    var lastNotifiedAt: Date?
}

struct AlertMonitorState: Codable, Equatable, Sendable {
    var byKind: [String: AlertKindState]

    init(byKind: [String: AlertKindState] = [:]) {
        self.byKind = byKind
    }

    subscript(kind: MonitorAlert.Kind) -> AlertKindState {
        get { byKind[kind.rawValue] ?? AlertKindState(isActive: false, lastNotifiedAt: nil) }
        set { byKind[kind.rawValue] = newValue }
    }
}

struct AlertThresholds: Equatable, Sendable {
    static let gigabyte: Int64 = 1_000_000_000

    static let defaultLowDiskTriggerBytes: Int64 = 20 * gigabyte
    static let defaultLowDiskTriggerRatio: Double = 0.10
    static let defaultLowDiskClearBytes: Int64 = 25 * gigabyte
    static let defaultLowDiskClearRatio: Double = 0.12

    static let defaultGrowthTriggerBytes: Int64 = 5 * gigabyte
    static let defaultGrowthClearBytes: Int64 = 2 * gigabyte

    static let defaultSafeReclaimableTriggerBytes: Int64 = 10 * gigabyte
    static let defaultSafeReclaimableClearBytes: Int64 = 5 * gigabyte

    static let defaultSuppressionInterval: TimeInterval = 7 * 24 * 3600

    let lowDiskTriggerBytes: Int64
    let lowDiskTriggerRatio: Double
    let lowDiskClearBytes: Int64
    let lowDiskClearRatio: Double
    let growthTriggerBytes: Int64
    let growthClearBytes: Int64
    let safeReclaimableTriggerBytes: Int64
    let safeReclaimableClearBytes: Int64
    let suppressionInterval: TimeInterval

    static let `default` = AlertThresholds()

    init(
        lowDiskTriggerBytes: Int64 = defaultLowDiskTriggerBytes,
        lowDiskTriggerRatio: Double = defaultLowDiskTriggerRatio,
        lowDiskClearBytes: Int64 = defaultLowDiskClearBytes,
        lowDiskClearRatio: Double = defaultLowDiskClearRatio,
        growthTriggerBytes: Int64 = defaultGrowthTriggerBytes,
        growthClearBytes: Int64 = defaultGrowthClearBytes,
        safeReclaimableTriggerBytes: Int64 = defaultSafeReclaimableTriggerBytes,
        safeReclaimableClearBytes: Int64 = defaultSafeReclaimableClearBytes,
        suppressionInterval: TimeInterval = defaultSuppressionInterval
    ) {
        self.lowDiskTriggerBytes = lowDiskTriggerBytes
        self.lowDiskTriggerRatio = lowDiskTriggerRatio
        self.lowDiskClearBytes = lowDiskClearBytes
        self.lowDiskClearRatio = lowDiskClearRatio
        self.growthTriggerBytes = growthTriggerBytes
        self.growthClearBytes = growthClearBytes
        self.safeReclaimableTriggerBytes = safeReclaimableTriggerBytes
        self.safeReclaimableClearBytes = safeReclaimableClearBytes
        self.suppressionInterval = suppressionInterval
    }

    /// Loads constants with optional `defaults write` overrides for acceptance testing.
    static func fromDefaults(_ defaults: UserDefaults = .standard) -> AlertThresholds {
        func bytesOverride(forKey key: String, fallback: Int64) -> Int64 {
            guard defaults.object(forKey: key) != nil else { return fallback }
            let gb = defaults.double(forKey: key)
            guard gb > 0 else { return fallback }
            return Int64(gb * Double(gigabyte))
        }

        let lowTrigger = bytesOverride(forKey: "debugLowDiskTriggerGB", fallback: defaultLowDiskTriggerBytes)
        let lowClear = max(lowTrigger, bytesOverride(forKey: "debugLowDiskClearGB", fallback: defaultLowDiskClearBytes))
        let growthTrigger = bytesOverride(forKey: "debugGrowthTriggerGB", fallback: defaultGrowthTriggerBytes)
        let growthClear = min(growthTrigger, bytesOverride(forKey: "debugGrowthClearGB", fallback: defaultGrowthClearBytes))
        let safeTrigger = bytesOverride(forKey: "debugSafeReclaimableTriggerGB", fallback: defaultSafeReclaimableTriggerBytes)
        let safeClear = min(safeTrigger, bytesOverride(forKey: "debugSafeReclaimableClearGB", fallback: defaultSafeReclaimableClearBytes))

        let suppression: TimeInterval
        if defaults.object(forKey: "debugSuppressionSeconds") != nil {
            suppression = max(0, defaults.double(forKey: "debugSuppressionSeconds"))
        } else {
            suppression = defaultSuppressionInterval
        }

        return AlertThresholds(
            lowDiskTriggerBytes: lowTrigger,
            lowDiskTriggerRatio: defaultLowDiskTriggerRatio,
            lowDiskClearBytes: lowClear,
            lowDiskClearRatio: defaultLowDiskClearRatio,
            growthTriggerBytes: growthTrigger,
            growthClearBytes: growthClear,
            safeReclaimableTriggerBytes: safeTrigger,
            safeReclaimableClearBytes: safeClear,
            suppressionInterval: suppression
        )
    }
}

struct AlertEvaluationInput: Equatable, Sendable {
    let availableDiskBytes: Int64?
    let totalDiskBytes: Int64?
    let growthDeltaBytes: Int64?
    /// What can be cleaned right now, i.e. without running tools.
    let safeReclaimableBytes: Int64
    /// Safe bytes held back only because their tool is running.
    var runningSafeBytes: Int64 = 0
}

struct AlertEvaluationOutput: Equatable, Sendable {
    let activeAlerts: [MonitorAlert]
    let alertsToNotify: [MonitorAlert]
    let nextState: AlertMonitorState
}

/// Pure alert evaluator with hysteresis and 7-day persistent suppression per alert kind.
struct AlertEvaluator: Sendable {
    let thresholds: AlertThresholds

    init(thresholds: AlertThresholds = .default) {
        self.thresholds = thresholds
    }

    func evaluate(
        input: AlertEvaluationInput,
        previousState: AlertMonitorState,
        recordNotifications: Bool = true,
        now: Date = Date()
    ) -> AlertEvaluationOutput {
        var activeAlerts: [MonitorAlert] = []
        var alertsToNotify: [MonitorAlert] = []
        var nextState = previousState

        // 1. Low disk space
        evaluateKind(
            .lowDiskSpace,
            previous: previousState[.lowDiskSpace],
            shouldTrigger: isLowDiskTriggered(available: input.availableDiskBytes, total: input.totalDiskBytes),
            shouldClear: isLowDiskCleared(available: input.availableDiskBytes, total: input.totalDiskBytes),
            makeAlert: {
                let available = input.availableDiskBytes ?? 0
                let ratioText: String
                if let total = input.totalDiskBytes, total > 0 {
                    let pct = Int((Double(available) / Double(total) * 100.0).rounded())
                    ratioText = "（残り \(pct)%）"
                } else {
                    ratioText = ""
                }
                return MonitorAlert(
                    kind: .lowDiskSpace,
                    title: "ディスク空き容量が少なくなっています",
                    message: "空き容量が \(ByteFormat.string(from: available))\(ratioText) です。AI キャッシュを整理できます"
                )
            },
            recordNotifications: recordNotifications,
            now: now,
            activeAlerts: &activeAlerts,
            alertsToNotify: &alertsToNotify,
            nextState: &nextState
        )

        // 2. Rapid AI cache growth (compared to 7 days ago)
        evaluateKind(
            .rapidAIGrowth,
            previous: previousState[.rapidAIGrowth],
            shouldTrigger: input.growthDeltaBytes.map { $0 >= thresholds.growthTriggerBytes } ?? false,
            shouldClear: input.growthDeltaBytes.map { $0 < thresholds.growthClearBytes } ?? true,
            makeAlert: {
                let delta = input.growthDeltaBytes ?? 0
                return MonitorAlert(
                    kind: .rapidAIGrowth,
                    title: "AI キャッシュが急増しています",
                    message: "7日前から +\(ByteFormat.string(from: delta)) 増えました。不要なキャッシュを整理できます"
                )
            },
            recordNotifications: recordNotifications,
            now: now,
            activeAlerts: &activeAlerts,
            alertsToNotify: &alertsToNotify,
            nextState: &nextState
        )

        // 3. Safe reclaimable cache size
        let isOnlyHiddenByRunningTools = previousState[.safeReclaimable].isActive
            && input.safeReclaimableBytes < thresholds.safeReclaimableClearBytes
            && input.safeReclaimableBytes + input.runningSafeBytes >= thresholds.safeReclaimableClearBytes
        // Starting a tool must not count as cleaning up, or quitting it would notify all over again.
        if !isOnlyHiddenByRunningTools {
            evaluateKind(
                .safeReclaimable,
                previous: previousState[.safeReclaimable],
                shouldTrigger: input.safeReclaimableBytes >= thresholds.safeReclaimableTriggerBytes,
                shouldClear: input.safeReclaimableBytes < thresholds.safeReclaimableClearBytes,
                makeAlert: {
                    MonitorAlert(
                        kind: .safeReclaimable,
                        title: "安全に整理できるキャッシュが溜まっています",
                        message: "安全に整理できるキャッシュが \(ByteFormat.string(from: input.safeReclaimableBytes)) あります"
                    )
                },
                recordNotifications: recordNotifications,
                now: now,
                activeAlerts: &activeAlerts,
                alertsToNotify: &alertsToNotify,
                nextState: &nextState
            )
        }

        return AlertEvaluationOutput(
            activeAlerts: activeAlerts,
            alertsToNotify: alertsToNotify,
            nextState: nextState
        )
    }

    private func isLowDiskTriggered(available: Int64?, total: Int64?) -> Bool {
        guard let available else { return false }
        if available < thresholds.lowDiskTriggerBytes { return true }
        if let total, total > 0 {
            let ratio = Double(available) / Double(total)
            if ratio < thresholds.lowDiskTriggerRatio { return true }
        }
        return false
    }

    private func isLowDiskCleared(available: Int64?, total: Int64?) -> Bool {
        guard let available else { return true }
        guard available > thresholds.lowDiskClearBytes else { return false }
        if let total, total > 0 {
            let ratio = Double(available) / Double(total)
            return ratio > thresholds.lowDiskClearRatio
        }
        return true
    }

    private func evaluateKind(
        _ kind: MonitorAlert.Kind,
        previous: AlertKindState,
        shouldTrigger: Bool,
        shouldClear: Bool,
        makeAlert: () -> MonitorAlert,
        recordNotifications: Bool,
        now: Date,
        activeAlerts: inout [MonitorAlert],
        alertsToNotify: inout [MonitorAlert],
        nextState: inout AlertMonitorState
    ) {
        let isNowActive = previous.isActive ? !shouldClear : shouldTrigger

        guard isNowActive else {
            // Once cleared, reset suppression so a subsequent re-entry notifies immediately.
            nextState[kind] = AlertKindState(isActive: false, lastNotifiedAt: nil)
            return
        }

        let alert = makeAlert()
        activeAlerts.append(alert)

        let canNotify: Bool
        if !previous.isActive {
            canNotify = true
        } else if let last = previous.lastNotifiedAt {
            canNotify = now.timeIntervalSince(last) >= thresholds.suppressionInterval
        } else {
            canNotify = true
        }

        if recordNotifications && canNotify {
            alertsToNotify.append(alert)
            nextState[kind] = AlertKindState(isActive: true, lastNotifiedAt: now)
        } else {
            nextState[kind] = AlertKindState(isActive: true, lastNotifiedAt: previous.lastNotifiedAt)
        }
    }
}
