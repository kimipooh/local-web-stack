import Foundation
import LocalWebCore

// Keep the Core token opaque and single-use, including when dismissal races
// the end of a review. Tests can substitute the two token operations.
struct ReviewedRecreation: Sendable {
    let comparison: RecreationComparison
    let archiveReasons: [StartBlocker]
    let deleteReasons: [StartBlocker]
    let discard: @Sendable () -> Void
    let run: @Sendable (ResolutionChoice, ResolutionContext) throws(ResolutionFailure) -> ResolutionResult
}

extension ReviewedRecreation {
    init(stack: LocalStack, review: RecreationReview) {
        comparison = review.comparison
        archiveReasons = review.optionA.reasons
        deleteReasons = review.optionB.reasons
        discard = { review.token?.discard() }
        run = { choice, context throws(ResolutionFailure) in
            try stack.resolveRecreation(review: review, choice: choice, context: context)
        }
    }
}

struct EarlierBackups {
    var comparisonExpanded = false
    var matches: [RecreationBackup] = []
    var selected: UUID?
    var error: String?
    var needsPermission = false
    var eligible: [RecreationBackup] { matches.filter(\.eligible) }
    var candidate: RecreationBackup? {
        eligible.first { $0.row.receipt.generation == selected } ?? eligible.first
    }
}

enum ResolutionScreen {
    case details(DashboardSite)
    case reviewing
    case review(ReviewedRecreation)
    case confirmDelete(ReviewedRecreation)
    case refused(StartBlocker)
    case record(UnresolvedResolution)
    case outcome(ResolutionOutcome)

    func discard() {
        switch self {
        case .review(let value), .confirmDelete(let value): value.discard()
        default: break
        }
    }

    var busy: Bool {
        switch self {
        case .refused(.busy): true
        case .review(let value): value.archiveReasons.contains(.busy)
        case .outcome(let value): value.failure?.kind == .busy
        default: false
        }
    }
}

extension DashboardModel {
    func inspectResolutions() async {
        do {
            let records = try await Task.detached { [stack] in try stack.unresolvedResolutions() }.value
            guard !Task.isCancelled else { return }
            resolutionRecords = records
            resolutionRecordError = nil
        } catch {
            guard !Task.isCancelled else { return }
            resolutionRecordError = error is LocalLockTimeout ? appText("backup.busy") : ResolutionFailureKind.journal.message
        }
    }

    func openResolution(_ site: DashboardSite, details: Bool = false) {
        guard canOpenBackup, site.id == selected, let presentation = StartPresentation(site),
              details || (presentation.canReview && !blocksSite(site.id)) else { return }
        backup = BackupWorkspace(entry: .vault(site.id))
        panel = .backup
        if details { backup.resolution = .details(site) }
        else { beginReview(site.id) }
    }

    func openRecord(_ item: UnresolvedResolution) {
        guard canOpenBackup else { return }
        backup = BackupWorkspace(entry: .vault(item.record.siteID))
        backup.resolution = .record(item)
        panel = .backup
    }

    private func beginReview(_ id: String) {
        backup.resolution = .reviewing
        backup.needsAttention = false
        startBackupWork(target: id, phase: DataPresentation.phase(.checking)) { model in
            await model.loadReview(id)
        }
    }

    private func loadReview(_ id: String) async {
        let retrying = failedSaves.contains(id)
        let review = reviewRecreation
        do {
            let value = try await Task.detached(priority: .userInitiated) { [stack] in
                try review(stack, id, retrying)
            }.value
            guard quitState == .idle else { value.discard(); return }
            await loadEarlier(value.comparison, location: selectedVault)
            guard quitState == .idle else { value.discard(); return }
            backup.resolution = .review(value)
        } catch {
            backup.resolution = .refused(error as? StartBlocker ?? .unverifiedIdentity)
        }
    }

    func checkEarlierVault(_ location: URL?, approved: Bool = false) {
        guard !busy, case .review(let value) = backup.resolution else { return }
        startBackupWork(target: value.comparison.siteID, phase: BackupPresentation.phase(.listing)) { model in
            await model.loadEarlier(value.comparison, location: location, approved: approved)
        }
    }

    private func loadEarlier(_ comparison: RecreationComparison, location: URL?, approved: Bool = false) async {
        backup.earlier = EarlierBackups()
        backup.folder = location
        backup.marker = nil
        do {
            let destination = try await Task.detached { [stack] in try stack.backupVaultDestination(location) }.value
            backup.selectVault(destination.folder, shared: destination.shared)
            selectedVault = location
            guard !destination.shared || (approved && location == destination.folder) else {
                backup.earlier.needsPermission = true
                return
            }
            let selection = BackupVaultSelection(location: destination.folder, allowShared: approved)
            let result = await backupWorker { stack, context in
                Result { () throws(BackupFailure) in
                    try stack.recreationBackups(comparison, vault: selection, context: context)
                }
            }
            backup.earlier.matches = try result.get()
            if let identity = backup.earlier.candidate?.row.receipt.vault {
                backup.folder = identity.folder
                backup.marker = identity.marker
            }
        } catch let failure as BackupFailure {
            backup.earlier.error = failure.safeDetail
        } catch { backup.earlier.error = appText("backup.notOpen") }
    }

    func returnToConflict(_ id: String) {
        startBackupWork(target: id, phase: DataPresentation.phase(.checking)) { model in
            await model.reloadConflict(id)
        }
    }

    func reloadConflict(_ id: String) async {
        // An import changes registry bytes. Never use the previous confirmation.
        guard quitState == .idle else { return }
        backup.entry = .vault(id)
        backup.returningToConflict = nil
        backup.restoring = nil
        backup.importing = BackupImportDraft()
        backup.created = nil
        backup.resolution = .reviewing
        if backup.importedCopy == nil {
            backup.failure = nil
            backup.result = []
        }
        selected = id
        await loadReview(id)
    }

    func chooseResolution(_ choice: ResolutionChoice) {
        guard !busy, backupPicker == nil, panel == .backup, case .review(let review) = backup.resolution,
              review.archiveReasons.isEmpty else { return }
        switch choice {
        case .deleteAndUseNew:
            guard review.deleteReasons.isEmpty else { return }
            backup.resolution = .confirmDelete(review)
        case .archiveAndUseNew: runResolution(review, choice)
        }
    }

    func canDeleteEarlier(_ typed: String) -> Bool {
        guard !busy, panel == .backup, case .confirmDelete(let review) = backup.resolution else { return false }
        return !typed.isEmpty && typed == review.comparison.siteID && review.deleteReasons.isEmpty
    }

    func confirmDeleteEarlier(_ typed: String) {
        guard canDeleteEarlier(typed), case .confirmDelete(let review) = backup.resolution else { return }
        runResolution(review, .deleteAndUseNew)
    }

    private func runResolution(_ review: ReviewedRecreation, _ choice: ResolutionChoice) {
        // Remove the cancel handle before the non-cancellable worker is scheduled.
        backup.resolution = .reviewing
        resolve(site: review.comparison.siteID, choice: choice) { context throws(ResolutionFailure) in
            defer { review.discard() }
            return try review.run(choice, context)
        }
    }

    func confirmResolutionRecord() {
        guard !busy, panel == .backup, case .record(let item) = backup.resolution,
              item.nextAction != .inspect, resolutionRecordError == nil,
              resolutionRecords.contains(where: { $0.record == item.record && $0.nextAction == item.nextAction
                  && $0.currentHead == item.currentHead && $0.reviewedRegistry == item.reviewedRegistry }) else { return }
        resolve(site: item.record.siteID, choice: item.record.choice, action: item.nextAction) { [stack] context throws(ResolutionFailure) in
            try stack.continueResolution(item, action: item.nextAction, context: context)
        }
    }

    func followResolutionFailure() {
        guard !busy, panel == .backup, case .outcome(let value) = backup.resolution,
              let failure = value.failure else { return }
        // Never replay a destructive choice. Even retry requires fresh consent.
        if let item = resolutionRecords.first(where: { $0.record.siteID == value.site }) {
            backup.resolution = .record(item)
        } else if failure.nextAction == .review || failure.nextAction == .retry,
                  let site = selectedSite, site.id == value.site, StartPresentation(site)?.canReview == true {
            beginReview(value.site)
        } else {
            recheckResolution()
        }
    }

    func recheckResolution() {
        guard !busy else { return }
        closeBackup()
        reloadSites()
    }

    private func resolve(site: String, choice: ResolutionChoice, action: ResolutionAction? = nil,
                         work: @escaping @Sendable (ResolutionContext) throws(ResolutionFailure) -> ResolutionResult) {
        backup.needsAttention = false
        startBackupWork(target: site, phase: DataPresentation.phase(.checking)) { model in
            let operation = model.backup.operationID
            let (events, continuation) = AsyncStream.makeStream(of: ResolutionProgress.self)
            let worker = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                let context = ResolutionContext { continuation.yield($0) }
                return Result { () throws(ResolutionFailure) in try work(context) }
            }
            for await event in events where operation == model.backup.operationID {
                model.showBackupPhase(DataPresentation.phase(event))
            }
            let result = await worker.value
            guard operation == model.backup.operationID else { return }
            let outcome = ResolutionOutcome(site: site, result: result, choice: choice, action: action)
            model.backup.resolution = .outcome(outcome)
            model.backup.needsAttention = outcome.failure != nil
            guard outcome.failure?.kind != .busy else { return }
            model.showBackupPhase(appText("backup.refresh"))
            await model.refreshAfterResolution(outcome)
            await model.inspectRecoveries()
        }
    }
}
