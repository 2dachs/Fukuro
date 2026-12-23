import Foundation

protocol CleanupExecuting: Sendable {
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport
}

struct CleanupExecutor: CleanupExecuting {
    let trash: any TrashRecycling
    let runner: any ToolCommandRunning
    let ledger: TrashLedger
    let guardianProvider: @Sendable () -> AICacheSafetyGuard
    let staging: BatchTrashStaging
    /// Re-derives the candidates of a shown candidate's rule right before cleaning.
    var rescan: (@Sendable (CleanupCandidate) async -> [CleanupCandidate])? = nil
    var runningProvider: (@Sendable () async -> RunningSnapshot)? = nil

    init(
        trash: any TrashRecycling,
        runner: any ToolCommandRunning,
        ledger: TrashLedger,
        guardianProvider: @escaping @Sendable () -> AICacheSafetyGuard,
        staging: BatchTrashStaging = BatchTrashStaging()
    ) {
        self.trash = trash
        self.runner = runner
        self.ledger = ledger
        self.guardianProvider = guardianProvider
        self.staging = staging
    }

    init(
        trash: any TrashRecycling,
        runner: any ToolCommandRunning,
        ledger: TrashLedger,
        guardian: AICacheSafetyGuard,
        staging: BatchTrashStaging? = nil
    ) {
        self.init(
            trash: trash,
            runner: runner,
            ledger: ledger,
            guardianProvider: { guardian },
            staging: staging ?? BatchTrashStaging(home: guardian.home)
        )
    }

    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        var results: [CleanupItemResult] = []
        // Rebuilt per run so freshly approved project folders are honored.
        let guardian = guardianProvider()
        let now = Date()

        let running = await runningProvider?() ?? .empty
        // One scan per rule: re-measuring every sibling for every item would be quadratic.
        var scans: [String: [CleanupCandidate]] = [:]

        for item in items {
            if Task.isCancelled { break }
            let candidate = item.candidate
            var result = CleanupItemResult(
                candidateID: candidate.id,
                title: "\(candidate.toolName) \(candidate.title)",
                urls: [],
                outcome: .unchanged
            )

            var current = item
            // Tools the user was warned about may run; ones started since then are skipped.
            if !item.isHostRunning, running.matches(candidate.hostProcess) {
                result.skippedReason = "\(candidate.toolName) が起動したためです。終了してから実行してください"
                results.append(result)
                continue
            }
            if let rescan, item.method != nil {
                let key = CandidateRevalidator.scanKey(for: candidate)
                if scans[key] == nil { scans[key] = await rescan(candidate) }
                let fresh = scans[key]?.first { $0.id == candidate.id }
                switch CandidateRevalidator.verdict(for: item, fresh: fresh) {
                case .proceed(let narrowed):
                    current = narrowed
                case .skip(let reason):
                    result.skippedReason = reason
                    results.append(result)
                    continue
                }
            }

            let done = await run(current, guardian: guardian, now: now)
            result = CleanupItemResult(
                candidateID: candidate.id,
                title: result.title,
                urls: done.urls,
                outcome: done.outcome,
                skippedModifiedCount: done.skippedModified,
                failureNote: done.failureNote
            )
            results.append(result)
        }
        return CleanupReport(results: results)
    }

    private struct Execution {
        let outcome: CleanupItemResult.Outcome
        let urls: [URL]
        var skippedModified = 0
        var failureNote: String? = nil
    }

    private func run(
        _ item: CleanupPlanItem,
        guardian: AICacheSafetyGuard,
        now: Date
    ) async -> Execution {
        let candidate = item.candidate

        guard let method = item.method else {
            return Execution(outcome: .failed(item.unavailableReason ?? "実行できる方法がありません"), urls: candidate.urls)
        }

        switch method {
        case .trash:
            return await moveToTrash(item, guardian: guardian, now: now)

        case .command(let spec):
            guard candidate.urls.allSatisfy(guardian.canDelete) else {
                return Execution(outcome: .failed("安全確認により対象外と判定されました"), urls: candidate.urls)
            }
            guard let binary = runner.resolveBinary(for: spec) else {
                return await fallbackOrFail(item, guardian: guardian, now: now, message: "\(spec.command.first ?? "コマンド") が見つかりません")
            }
            let outcome = await runner.run(spec, binary: binary)
            guard outcome.succeeded else {
                return await fallbackOrFail(item, guardian: guardian, now: now, message: outcome.shortMessage)
            }

            let remaining = candidate.urls.reduce(Int64(0)) { $0 + DirectoryMeasurer.measure($1).bytes }
            let freed = max(0, candidate.reclaimableBytes - remaining)
            return Execution(outcome: freed > 0 ? .freed(freed) : .unchanged, urls: candidate.urls)
        }
    }

    private func fallbackOrFail(
        _ item: CleanupPlanItem,
        guardian: AICacheSafetyGuard,
        now: Date,
        message: String
    ) async -> Execution {
        if item.fallback == .trash {
            return await moveToTrash(item, guardian: guardian, now: now)
        }
        return Execution(outcome: .failed(message), urls: item.candidate.urls)
    }

    private func moveToTrash(
        _ item: CleanupPlanItem,
        guardian: AICacheSafetyGuard,
        now: Date
    ) async -> Execution {
        let candidate = item.candidate
        let cutoff = candidate.supportsAgeFilter ? item.ageFilter.cutoffDate(now: now) : nil
        let fm = FileManager.default

        // 1. Re-verify each unit/URL at execution time (safety guard + existence + mtime against cutoff).
        var verified: [(url: URL, bytes: Int64)] = []
        var skippedModifiedCount = 0
        var guardRejectedCount = 0

        if candidate.supportsAgeFilter, cutoff != nil {
            let selectedUnits = candidate.filteredUnits(for: item.ageFilter, now: now)
            for unit in selectedUnits {
                let allowedURLs = unit.urls.filter { guardian.canDelete($0) }
                guard allowedURLs.count == unit.urls.count else {
                    guardRejectedCount += unit.urls.count - allowedURLs.count
                    continue
                }

                // Re-measure and check live modification date across every URL in the atomic unit.
                var unitMeasurements: [(url: URL, bytes: Int64)] = []
                var latestLiveModified: Date?
                var anyExists = false

                for url in allowedURLs {
                    guard fm.fileExists(atPath: url.path) else { continue }
                    anyExists = true
                    let m = DirectoryMeasurer.measure(url)
                    unitMeasurements.append((url, m.bytes))
                    if let mod = m.lastModified ?? AnalyzerSupport.modificationDate(url),
                       latestLiveModified.map({ mod > $0 }) ?? true {
                        latestLiveModified = mod
                    }
                }
                guard anyExists else { continue }

                if let cutoff, let liveMod = latestLiveModified, liveMod > cutoff {
                    skippedModifiedCount += 1
                    continue
                }

                verified.append(contentsOf: unitMeasurements)
            }
        } else {
            let targetURLs = item.effectiveURLs(now: now)
            for url in targetURLs {
                guard guardian.canDelete(url) else {
                    guardRejectedCount += 1
                    continue
                }
                guard fm.fileExists(atPath: url.path) else { continue }
                let bytes = DirectoryMeasurer.measure(url).bytes
                verified.append((url, bytes))
            }
        }

        if verified.isEmpty {
            if skippedModifiedCount > 0 {
                return Execution(outcome: .unchanged, urls: [], skippedModified: skippedModifiedCount)
            }
            if guardRejectedCount > 0 {
                return Execution(outcome: .failed("安全確認により対象外と判定されました"), urls: candidate.urls)
            }
            return Execution(outcome: .unchanged, urls: [])
        }

        let affectedURLs = verified.map(\.url)
        let parentDirs = Set(affectedURLs.map { $0.deletingLastPathComponent().standardizedFileURL })

        // 2. Move to Trash (batched via staging for multi-file partial rules, direct otherwise).
        do {
            var totalMovedBytes: Int64 = 0
            var failedCount = 0
            let batchTitle = "\(candidate.toolName) \(candidate.title)"

            if candidate.usesBatchTrash, verified.count > 1 {
                let staged = try staging.stage(items: verified, title: batchTitle, now: now)
                if let batchDir = staged.batchDirectory {
                    do {
                        let destinations = try await trash.recycleReturningDestinations([batchDir])
                        guard !destinations.isEmpty else { throw TrashError.nothingToMove }
                        ledger.record(destinations.map { original, trashURL in
                            TrashLedgerEntry(
                                originalPath: original.path,
                                trashPath: trashURL.path,
                                bytes: staged.stagedBytes,
                                date: now,
                                batchID: staged.batchID,
                                batchTitle: batchTitle,
                                itemCount: staged.stagedCount
                            )
                        })
                    } catch {
                        throw staging.rollBack(batchDirectory: batchDir, after: error)
                    }
                    totalMovedBytes += staged.stagedBytes
                }

                if !staged.directTrashURLs.isEmpty {
                    let direct = try await trashDirectly(
                        staged.directTrashURLs,
                        batchID: staged.batchID,
                        batchTitle: batchTitle,
                        now: now
                    )
                    totalMovedBytes += direct.bytes
                    failedCount += direct.failed
                }
            } else {
                let direct = try await trashDirectly(verified, batchID: nil, batchTitle: nil, now: now)
                totalMovedBytes += direct.bytes
                failedCount += direct.failed
            }

            // 3. Clean up empty subdirectories strictly under `parentCleanupRoot` (never the root itself).
            if let root = candidate.parentCleanupRoot {
                await staging.cleanupEmptySubdirectories(under: root, startingFrom: parentDirs, trash: trash)
            }

            return Execution(
                outcome: totalMovedBytes > 0 ? .trashed(totalMovedBytes) : .unchanged,
                urls: affectedURLs,
                skippedModified: skippedModifiedCount,
                failureNote: failedCount > 0 ? "\(failedCount) 件はゴミ箱へ移動できませんでした" : nil
            )
        } catch is CancellationError {
            return Execution(outcome: .failed("キャンセルされました"), urls: affectedURLs, skippedModified: skippedModifiedCount)
        } catch is TrashError {
            return Execution(outcome: .failed("対象が見つかりませんでした"), urls: affectedURLs, skippedModified: skippedModifiedCount)
        } catch {
            return Execution(outcome: .failed(error.localizedDescription), urls: affectedURLs, skippedModified: skippedModifiedCount)
        }
    }

    private func trashDirectly(
        _ items: [(url: URL, bytes: Int64)],
        batchID: String?,
        batchTitle: String?,
        now: Date
    ) async throws -> (bytes: Int64, failed: Int) {
        let bytesByPath = Dictionary(uniqueKeysWithValues: items.map { ($0.url.standardizedFileURL.path, $0.bytes) })
        let destinations = try await trash.recycleReturningDestinations(items.map(\.url))

        var movedBytes: Int64 = 0
        var entries: [TrashLedgerEntry] = []
        for (original, trashURL) in destinations {
            let actualBytes = bytesByPath[original.standardizedFileURL.path] ?? DirectoryMeasurer.measure(trashURL).bytes
            movedBytes += actualBytes
            entries.append(TrashLedgerEntry(
                originalPath: original.path,
                trashPath: trashURL.path,
                bytes: actualBytes,
                date: now,
                batchID: batchID,
                batchTitle: batchTitle,
                itemCount: 1
            ))
        }
        ledger.record(entries)
        return (movedBytes, max(0, items.count - destinations.count))
    }
}
