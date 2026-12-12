import Foundation

protocol CleanupExecuting: Sendable {
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport
}

struct CleanupExecutor: CleanupExecuting {
    let trash: any TrashRecycling
    let runner: any ToolCommandRunning
    let ledger: TrashLedger
    let guardianProvider: @Sendable () -> AICacheSafetyGuard

    init(
        trash: any TrashRecycling,
        runner: any ToolCommandRunning,
        ledger: TrashLedger,
        guardianProvider: @escaping @Sendable () -> AICacheSafetyGuard
    ) {
        self.trash = trash
        self.runner = runner
        self.ledger = ledger
        self.guardianProvider = guardianProvider
    }

    init(trash: any TrashRecycling, runner: any ToolCommandRunning, ledger: TrashLedger, guardian: AICacheSafetyGuard) {
        self.init(trash: trash, runner: runner, ledger: ledger, guardianProvider: { guardian })
    }

    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        var results: [CleanupItemResult] = []
        // Rebuilt per run so freshly approved project folders are honored.
        let guardian = guardianProvider()

        for item in items {
            let candidate = item.candidate
            let outcome = await run(item, guardian: guardian)
            results.append(CleanupItemResult(
                candidateID: candidate.id,
                title: "\(candidate.toolName) \(candidate.title)",
                urls: candidate.urls,
                outcome: outcome
            ))
        }
        return CleanupReport(results: results)
    }

    private func run(_ item: CleanupPlanItem, guardian: AICacheSafetyGuard) async -> CleanupItemResult.Outcome {
        let candidate = item.candidate

        guard let method = item.method else {
            return .failed(item.unavailableReason ?? "実行できる方法がありません")
        }
        guard candidate.urls.allSatisfy(guardian.canDelete) else {
            return .failed("安全確認により対象外と判定されました")
        }

        switch method {
        case .trash:
            return await moveToTrash(candidate)

        case .command(let spec):
            guard let binary = runner.resolveBinary(for: spec) else {
                return await fallbackOrFail(item, message: "\(spec.command.first ?? "コマンド") が見つかりません")
            }
            let outcome = await runner.run(spec, binary: binary)
            guard outcome.succeeded else {
                return await fallbackOrFail(item, message: outcome.shortMessage)
            }

            let remaining = candidate.urls.reduce(Int64(0)) { $0 + DirectoryMeasurer.measure($1).bytes }
            let freed = max(0, candidate.reclaimableBytes - remaining)
            return freed > 0 ? .freed(freed) : .unchanged
        }
    }

    private func fallbackOrFail(_ item: CleanupPlanItem, message: String) async -> CleanupItemResult.Outcome {
        if item.fallback == .trash {
            return await moveToTrash(item.candidate)
        }
        return .failed(message)
    }

    private func moveToTrash(_ candidate: CleanupCandidate) async -> CleanupItemResult.Outcome {
        do {
            let destinations = try await trash.recycleReturningDestinations(candidate.urls)
            let perURL = candidate.reclaimableBytes / Int64(max(1, candidate.urls.count))
            let now = Date()
            ledger.record(destinations.map {
                TrashLedgerEntry(originalPath: $0.key.path, trashPath: $0.value.path, bytes: perURL, date: now)
            })
            let movedBytes = perURL * Int64(destinations.count)
            return movedBytes > 0 ? .trashed(movedBytes) : .unchanged
        } catch is TrashError {
            return .failed("対象が見つかりませんでした")
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
