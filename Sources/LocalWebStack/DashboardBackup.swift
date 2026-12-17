import AppKit
import LocalWebCore

final class BackupCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var closed = false
    func request() { lock.withLock { if !closed { requested = true } } }
    var accepting: Bool { lock.withLock { !closed } }
    func finish() -> Bool {
        lock.withLock {
            closed = true
            return !requested
        }
    }
    var cancelled: Bool { lock.withLock { requested } }
}

struct BackupImportDraft {
    var file: VerifiedBackupFile?
    var preview: BackupDuplicatePreview?
    var session: BackupDuplicateSession?
    var target = BackupImportTarget(id: "", path: "") {
        didSet { if oldValue != target { invalidate() } }
    }
    var name: String {
        get { target.name ?? "" }
        set { target.name = newValue }
    }
    var requiresTrust = true
    var sourceAccepted: Bool { !requiresTrust || trusted }
    var trusted = false {
        didSet { if oldValue != trusted { invalidate() } }
    }
    private(set) var revision = UUID()
    private(set) var decision: BackupImportDecision?
    var source: BackupSource? { session?.summary ?? preview?.source ?? file?.source }

    mutating func invalidate() {
        revision = UUID()
        decision = nil
    }

    mutating func accept(_ decision: BackupImportDecision, revision: UUID) {
        guard revision == self.revision else { return }
        self.decision = decision
    }

    var ready: BackupImportPlan? {
        guard sourceAccepted || session != nil, case .ready(let plan) = decision, plan.target == target else { return nil }
        return plan
    }
}

enum BackupJob {
    case destination(URL?, new: Bool = false)
    case inspect
    case restoreCopy(BackupReceipt)
    case perform(BackupRequest)
    case reselect(BackupCreatedSite)

    var requiresSync: Bool {
        switch self {
        case .perform(.restore), .perform(.recover): true
        default: false
        }
    }

    var confirmation: String? {
        switch self {
        case .perform(.restore): appText("backup.restore")
        case .perform(.recover(let review, let choice, _)):
            appText(review.finishChecked ? "backup.finishChecked" : (choice == .resume ? "backup.resume" : "backup.confirmRecovery"))
        case .perform(.change(_, let change, _)): appText("backup." + change.rawValue)
        case .perform(.createVault): appText("backup.createVault")
        default: nil
        }
    }

    var usesVault: Bool {
        switch self {
        case .perform(.list), .perform(.createVault), .perform(.create), .perform(.change),
             .perform(.verifyGeneration), .perform(.export), .perform(.restore), .perform(.recover), .inspect, .restoreCopy: true
        default: false
        }
    }
}

struct BackupWorkspace {
    var entry: BackupEntry = .vault(nil)
    var resolution: ResolutionScreen?
    var earlier = EarlierBackups()
    var returningToConflict: String?
    var restoring: BackupReceipt?
    var importedCopy: BackupCreatedSite?
    var archives = ArchiveWorkspace()
    var lockBusy: Bool { failure?.kind == .busy || resolution?.busy == true || archives.error == .busy }
    var operationID: UUID?
    var cancellation = BackupCancellation()
    var progress: BackupProgress?
    var target = ""
    var folder: URL?
    var shared = false
    var marker: UUID?
    var rows: [BackupRow] = []
    var all = false
    var generation: UUID?
    var alsoExport = false
    var importing = BackupImportDraft()
    var created: BackupCreatedSite?
    var selectionFailed = false
    var prompt: BackupJob?
    var synchronized = false
    var failure: BackupFailure?
    var retryExport: BackupReceipt?
    var result: [String] = []
    var needsAttention = false
    var dismissAfterCleanup = false

    var visibleRows: [BackupRow] {
        guard !all, let id = entry.site else { return rows }
        return rows.filter { $0.receipt.site == id }
    }

    var row: BackupRow? { visibleRows.first { $0.receipt.generation == generation } }

    mutating func selectVault(_ folder: URL, shared: Bool) {
        self.folder = folder
        self.shared = shared
        marker = nil
        generation = nil
        rows = []
        retryExport = nil
    }

    mutating func list(_ identity: BackupVaultIdentity, rows: [BackupRow]) {
        folder = identity.folder
        shared = identity.shared
        marker = identity.marker
        self.rows = rows
        if row == nil { generation = visibleRows.first?.receipt.generation }
    }
}

extension DashboardModel {
    var canOpenBackup: Bool {
        !busy && !manualDatabaseOperation
            && panel == nil && !showingHelp && !choosingSharedRoot && backupPicker == nil
            && restore == nil && alertText == nil && adoptionReview == nil && resumeReview == nil
            && archiveReview == nil && !deletionPresented && connectionInfo == nil && log == nil && branchDialog == nil
    }

    func openBackup(_ entry: BackupEntry) {
        guard canOpenBackup else { return }
        if case .duplicate(let id) = entry, !canManageSite(id) { return }
        if configuration == nil && entry != .recovery {
            guard !recoveryBlocked, statusError == nil else { return }
            chooseDataFolder(continuing: entry)
            return
        }
        backup = BackupWorkspace(entry: entry)
        panel = .backup
        switch entry {
        case .vault: requestBackup(.destination(selectedVault))
        case .recovery: requestBackup(.destination(nil))
        case .duplicate(let site): requestBackup(.perform(.previewDuplicate(site)))
        case .file: break
        }
    }

    func closeBackup() {
        guard !busy, backupPicker == nil else { return }
        if let id = backup.returningToConflict, backup.prompt == nil {
            returnToConflict(id)
            return
        }
        backup.resolution?.discard()
        if backup.archives.confirmation != nil { backup.archives.confirmation = nil; return }
        if backup.prompt != nil {
            backup.prompt = nil
            if let id = backup.returningToConflict, backup.restoring == nil { returnToConflict(id) }
            return
        }
        if let session = backup.importing.session {
            backup.dismissAfterCleanup = true
            startBackupWork(target: session.summary.original.id) { await $0.retireDuplicate(session) }
            return
        }
        let wasBusy = backup.lockBusy || recoveryError?.kind == .busy
        backup = BackupWorkspace()
        panel = nil
        if !wasBusy {
            resumeRequestedDatabaseObservation()
            if configuration != nil { checkStatus() }
        }
    }

    // All panels are asynchronous. Quit revokes the token before dismissing
    // sheets, including a save panel on top of the backup sheet.
    func pick(_ picker: NSSavePanel, apply: @escaping (URL) -> Void) {
        guard !busy, backupPicker == nil else { return }
        let token = UUID()
        backupPicker = token
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.backupPicker == token else { return }
            self.backupPicker = nil
            if response == .OK, let url = picker.url, !self.busy { apply(url) }
        }
        if let window = NSApp.keyWindow { picker.beginSheetModal(for: window, completionHandler: finish) }
        else { picker.begin(completionHandler: finish) }
    }

    func chooseDataFolder(continuing entry: BackupEntry? = nil) {
        guard !busy, !recoveryBlocked, !choosingSharedRoot, backupPicker == nil else { return }
        let picker = NSOpenPanel()
        picker.title = appText("dashboardView.choose-data-folder-2")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = configuration?.sharedRoot
        let token = UUID()
        backupPicker = token
        choosingSharedRoot = true
        picker.begin { [weak self] result in
            guard let self, self.backupPicker == token else { return }
            self.choosingSharedRoot = false
            self.backupPicker = nil
            if result == .OK, let url = picker.url, !self.busy { self.setSharedRoot(url, continuing: entry) }
        }
    }

    func chooseVault() {
        let panel = NSOpenPanel()
        panel.title = appText("backup.chooseVault")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        pick(panel) { url in
            if case .review = self.backup.resolution { self.checkEarlierVault(url) }
            else { self.requestBackup(.destination(url)) }
        }
    }

    func chooseNewVault() {
        let panel = NSSavePanel()
        panel.title = appText("backup.newVault")
        panel.message = appText("backup.vaultHint")
        panel.nameFieldStringValue = appText("backup.folderName")
        pick(panel) { self.requestBackup(.destination($0, new: true)) }
    }

    func chooseBackupFile() {
        let panel = NSOpenPanel()
        panel.title = appText("backup.chooseFile")
        panel.allowsMultipleSelection = false
        pick(panel) { url in
            self.backup.importing = BackupImportDraft()
            self.requestBackup(.perform(.verifyFile(url)))
        }
    }

    func chooseOutput(site: String, request: @escaping (URL) -> BackupRequest) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = BackupPresentation.filename(site)
        panel.message = appText("backup.newFile")
        pick(panel) { self.requestBackup(.perform(request($0))) }
    }

    func restoreAsNew(_ receipt: BackupReceipt) {
        guard !busy, panel == .backup, backupPicker == nil, backup.prompt == nil, !backup.archives.visible,
              receipt.vault.folder == backup.folder, receipt.vault.marker == backup.marker else { return }
        if case .review(let review) = backup.resolution {
            guard backup.earlier.candidate?.row.receipt == receipt else { return }
            review.discard()
            backup.returningToConflict = review.comparison.siteID
            backup.resolution = nil
        }
        requestBackup(.restoreCopy(receipt))
    }

    func planBackupImport() {
        let draft = backup.importing
        if let session = draft.session {
            requestBackup(.perform(.replanDuplicate(session, draft.target)))
        } else if let file = draft.file, draft.sourceAccepted {
            requestBackup(.perform(.planImport(file, draft.target)))
        } else if case .duplicate(let id) = backup.entry, !blocksSite(id) {
            if let preview = draft.preview, preview.target == draft.target, preview.refusals.isEmpty {
                requestBackup(.perform(.duplicate(preview)))
            } else {
                requestBackup(.perform(.previewDuplicate(id, target: draft.target)))
            }
        }
    }

    func confirmBackupImport() {
        guard let plan = backup.importing.ready, !blocksSite(plan.target.id) else { return }
        requestBackup(.perform(.confirmImport(plan.review)))
    }

    func canRestoreBackup(_ row: BackupRow) -> Bool {
        guard backupSite?.restoreRefusal == nil, let review = backupSite?.backupReview, review.canOverwrite, canManageSite(review.id), review.id == row.receipt.site,
              let creation = review.creationId, row.receipt.creationId == creation else { return false }
        return row.verification == .verified || row.verification == .unverified
    }

    var backupSite: DashboardSite? {
        configuration?.sites.first { $0.id == backup.entry.site }
    }

    func requestBackup(_ job: BackupJob) {
        guard !busy, panel == .backup, backup.prompt == nil, backupPicker == nil,
              backup.resolution == nil, !backup.archives.visible,
              allowed(job) else { return }
        let readsGeneration: Bool
        switch job {
        case .perform(.importCandidate), .perform(.planImport), .perform(.confirmImport):
            readsGeneration = backup.restoring != nil
        default: readsGeneration = false
        }
        if job.confirmation != nil || ((job.usesVault || readsGeneration) && backup.shared) {
            backup.synchronized = false
            backup.prompt = job
        } else {
            runBackup(job, allowShared: false)
        }
    }

    private func allowed(_ job: BackupJob) -> Bool {
        switch job {
        case .restoreCopy(let receipt):
            return receipt.vault.folder == backup.folder && receipt.vault.marker == backup.marker
        case .perform(.restore(let review, let receipt, let confirm)):
            guard let row = backup.row else { return false }
            return confirm && row.receipt == receipt && canRestoreBackup(row)
                && review.id == receipt.site && review.creationId == receipt.creationId
        case .perform(.recover(let review, let choice, let confirm)):
            return confirm && recoveryError == nil && backup.marker == review.vault.marker &&
                recoveries.contains { $0.review == review && $0.actions.contains { $0.choice == choice } }
        case .perform(.create(let review, _)):
            return backup.marker != nil && review.id == backup.entry.site && canManageSite(review.id)
        case .perform(.change(let receipt, let change, let representative)):
            guard let row = backup.row, row.receipt == receipt, canManageSite(receipt.site) else { return false }
            switch change {
            case .pin: return row.pinned == false
            case .unpin: return row.pinned == true
            case .freeze: return row.freeze == .unfrozen
            case .unfreeze: return representative.map { row.freeze == .frozen($0) } == true
            case .delete: return row.pinned == false && row.freeze == .unfrozen
            }
        case .perform(.createVault):
            return backup.entry != .recovery && backup.folder != nil && backup.marker == nil
        case .perform(.duplicate), .perform(.previewDuplicate), .perform(.replanDuplicate):
            guard case .duplicate(let id) = backup.entry else { return false }
            return !blocksSite(id)
        case .perform(.confirmImport):
            guard let plan = backup.importing.ready, !blocksSite(plan.target.id) else { return false }
            return backup.entry.site.map { !blocksSite($0) } ?? true
        default: return true
        }
    }

    func confirmBackupPrompt() {
        guard let job = backup.prompt, !job.requiresSync || backup.synchronized, !busy, allowed(job) else { return }
        backup.prompt = nil
        runBackup(job, allowShared: backup.shared)
    }

    private func runBackup(_ job: BackupJob, allowShared: Bool) {
        let target: String
        switch job {
        case .restoreCopy(let receipt): target = receipt.site
        case .perform(.verifyFile(let url)): target = url.lastPathComponent
        case .perform(.recover(let review, _, _)): target = review.site
        case .perform(.verifyGeneration(let receipt)), .perform(.export(let receipt, _)),
             .perform(.change(let receipt, _, _)): target = receipt.site
        case .perform(.confirmImport), .perform(.planImport), .perform(.replanDuplicate):
            target = backup.importing.target.id
        case .destination(let url, _): target = url?.lastPathComponent ?? appText("backup.default")
        case .inspect, .perform(.list), .perform(.createVault): target = backup.folder?.lastPathComponent ?? backup.entry.title
        default: target = backup.entry.site ?? backup.entry.title
        }
        let selection = BackupVaultSelection(location: backup.folder, allowShared: allowShared, marker: backup.marker)
        startBackupWork(target: target) { model in
            await model.executeBackupJob(job, selection: selection)
        }
    }

    private func executeBackupJob(_ job: BackupJob, selection: BackupVaultSelection) async {
        backup.failure = nil
        backup.result = []
        backup.needsAttention = false
        switch job {
        case .destination(let location, let new):
            showBackupPhase(BackupPresentation.phase(.preflight))
            do {
                let destination = try await Task.detached { [stack] in
                    try stack.backupVaultDestination(location)
                }.value
                backup.selectVault(destination.folder, shared: destination.shared)
                if case .vault = backup.entry { selectedVault = location }
                if new {
                    backup.result = [appText("backup.vaultHint")]
                } else if !destination.shared {
                    let next: BackupJob = backup.entry == .recovery ? .inspect : .perform(.list())
                    await executeBackupJob(next, selection: .init(location: destination.folder))
                }
            } catch let failure as BackupFailure { backup.failure = failure }
            catch { assertionFailure("Unexpected destination error") }
        case .inspect:
            showBackupPhase(appText("backup.inspect"))
            await inspectRecoveries(selection)
            if let vault = recoveries.compactMap(\.review).first?.vault {
                backup.folder = vault.folder
                backup.marker = vault.marker
                backup.shared = vault.shared
            }
        case .restoreCopy(let receipt):
            backup.entry = .file
            backup.restoring = receipt
            backup.importing = BackupImportDraft()
            backup.created = nil
            let result = await backupWorker { stack, context in
                Result { () throws(BackupFailure) in
                    let file = try stack.reviewGeneration(receipt, context: context)
                    // Use the verified receipt, including when returning from deletion or a conflict.
                    let destination = try? stack.backupVaultDestination()
                    let local = !receipt.vault.shared && destination?.shared == false
                        && destination?.folder.path == receipt.vault.folder.path
                    return (file, local)
                }
            }
            switch result {
            case .success(let (file, local)):
                backup.importing.file = file
                backup.importing.requiresTrust = !local
                await performBackup(.importCandidate(file), selection: selection)
            case .failure(let failure): backup.failure = failure
            }
        case .reselect(let created):
            await selectCreated(created)
        case .perform(let request):
            await performBackup(request, selection: selection)
        }
    }

    private func worker(_ request: BackupRequest, selection: BackupVaultSelection) async -> Result<BackupOperationResult, BackupFailure> {
        await backupWorker { stack, context in
            Result { () throws(BackupFailure) in
                try stack.performBackup(request, vault: selection, context: context)
            }
        }
    }

    func backupWorker<T: Sendable>(_ work: @escaping @Sendable (LocalStack, BackupContext) -> T) async -> T {
        let (events, continuation) = AsyncStream.makeStream(of: BackupProgress.self, bufferingPolicy: .bufferingNewest(1))
        let cancellation = backup.cancellation
        var context = BackupContext(operationID: backup.operationID ?? UUID(),
            progress: { continuation.yield($0) }, cancelled: { cancellation.cancelled })
        context.finishCancellation = { cancellation.finish() }
        let language = Localization.languageOverride
        let worker = Task.detached(priority: .userInitiated) { [stack, context] in
            defer { continuation.finish() }
            return Localization.$languageOverride.withValue(language) { work(stack, context) }
        }
        for await event in events { showBackupProgress(event) }
        return await worker.value
    }

    private func performBackup(_ request: BackupRequest, selection: BackupVaultSelection) async {
        let revision = backup.importing.revision
        switch request {
        case .confirmImport, .replanDuplicate:
            // Core owns and cleans the session on every terminal path, including busy.
            backup.importing.session = nil
        default: break
        }
        let outcome = await worker(request, selection: selection)
        var reload = false
        var refresh = false
        switch outcome {
        case .success(let value):
            switch value {
            case .vaultCreated(let identity):
                backup.list(identity, rows: [])
                backup.result = [appText("backup.vaultCreated")]
            case .listed(let identity, let rows):
                backup.list(identity, rows: rows)
            case .captured(let receipt, let output, let notice):
                recordCapture(receipt, output, notice)
                reload = true
                refresh = true
            case .exported(let receipt, let output, let notice):
                recordCapture(receipt, output, notice)
                reload = true
            case .generationVerified(let row), .changed(let row):
                backup.generation = row.receipt.generation
                backup.result = [BackupPresentation.summary(row), BackupPresentation.states(row)]
                reload = true
            case .deleted(let id):
                backup.rows.removeAll { $0.receipt.generation == id }
                if backup.retryExport?.generation == id { backup.retryExport = nil }
                backup.generation = backup.visibleRows.first?.receipt.generation
                backup.result = [appText("backup.deleted", id.uuidString)]
            case .restored(let effect, let before, _):
                recordEffect(effect, before: before)
                reload = backup.entry != .recovery
                refresh = true
            case .fileVerified(let file):
                backup.importing = BackupImportDraft(file: file)
                backup.importing.target = file.source.original
            case .candidate(let target):
                if revision == backup.importing.revision { backup.importing.target = target }
            case .importPlanned(let decision):
                backup.importing.accept(decision, revision: revision)
            case .duplicatePreview(let preview):
                guard revision == backup.importing.revision else { return }
                backup.importing.preview = preview
                if let target = preview.target { backup.importing.target = target }
            case .duplicatePlanned(let session, let decision):
                backup.importing.session = session
                backup.importing.accept(decision, revision: revision)
            case .imported(let created, let cleanup):
                backup.importing = BackupImportDraft()
                await selectCreated(created)
                recordCleanup(cleanup)
            case .duplicateCancelled(let cleanup): recordCleanup(cleanup)
            }
        case .failure(let failure):
            backup.failure = failure
            let facts = failure.committed
            backup.importing.invalidate()
            if let created = facts.imported {
                backup.importing = BackupImportDraft()
                await selectCreated(created)
                backup.needsAttention = true
            }
            if let receipt = facts.captured {
                backup.generation = receipt.generation
                backup.needsAttention = true
                backup.result.append(appText("backup.saved", receipt.generation.uuidString))
                if case .create(_, .some) = request, facts.output == nil {
                    backup.retryExport = receipt
                    backup.result.append(appText("backup.unwritten"))
                }
                reload = true
            }
            if let output = facts.output { backup.result.append(appText("backup.written", output.path)) }
            if case .export(let receipt, _) = request, receipt == backup.retryExport {
                backup.needsAttention = true
                backup.result.append(appText("backup.unwritten"))
            }
            if facts.effect != nil || facts.before != nil || facts.rollingBack {
                recordEffect(facts.effect, before: facts.before?.generation)
                backup.needsAttention = true
            }
            recordCleanup(failure.cleanup)
            switch request {
            case .restore, .recover:
                refresh = true
                if case .restore = request { reload = true }
                if facts.effect == nil { backup.result.append(appText("backup.checkState")) }
            case .create(_, let output):
                refresh = true
                if facts.captured == nil { backup.result.append(appText("backup.noCapture")) }
                if output != nil && facts.output == nil { backup.result.append(appText("backup.newFile")) }
            case .duplicate, .confirmImport, .replanDuplicate:
                if facts.imported == nil && failure.kind != .cancelled && failure.kind != .busy { backup.result.append(appText("backup.checkTarget")) }
            case .list:
                backup.rows = []
                if failure.kind == .vault && backup.marker == nil {
                    backup.failure = nil
                    backup.result = [appText("backup.notOpen"), appText("backup.vaultHint")]
                }
            case .verifyGeneration, .change: reload = true
            case .export:
                backup.result.append(appText("backup.newFile"))
                reload = true
            default: break
            }
            guard failure.kind != .busy || facts.imported != nil || failure.cleanup.admission != .notRequired else { return }
        }

        if refresh {
            showBackupPhase(appText("backup.refresh"))
            if !(await refreshBackupPublication()) {
                backup.result.append(appText("backup.stale"))
                backup.needsAttention = true
            }
        }
        if reload {
            // Refresh only the reviewed vault, with the same marker. A failed
            // refresh cannot undo a committed generation or authorize recapture.
            backup.cancellation = BackupCancellation()
            switch await worker(.list(), selection: selection) {
            case .success(.listed(let identity, let rows)): backup.list(identity, rows: rows)
            case .failure(let error):
                backup.rows = []
                backup.result += [appText("backup.stale"), error.safeDetail]
                if backup.failure == nil { backup.failure = error }
                if error.kind == .busy { return }
            default: break
            }
        }
        if let id = backup.returningToConflict, let created = backup.created {
            backup.importedCopy = created
            await reloadConflict(id)
        }
        showBackupPhase(appText("backup.inspect"))
        await inspectRecoveries(backup.entry == .recovery ? selection : .init())
        if case .recover = request, recoveryError != nil { backup.needsAttention = true }
    }

    private func recordCapture(_ receipt: BackupReceipt, _ output: URL?, _ notice: String?) {
        backup.generation = receipt.generation
        backup.retryExport = nil
        backup.result = [appText("backup.saved", receipt.generation.uuidString)]
        if let output { backup.result.append(appText("backup.written", output.path)) }
        if let notice { backup.result.append(notice) }
    }

    private func recordEffect(_ effect: BackupEffect?, before: UUID?) {
        if let effect { backup.result.append(BackupPresentation.effect(effect)) }
        if let before {
            backup.result.append(appText("backup.savedBefore", before.uuidString))
            backup.generation = before
        }
    }

    private func recordCleanup(_ cleanup: BackupCleanup) {
        let lines = BackupPresentation.cleanup(cleanup, reported: backup.failure?.safeDetail)
        backup.result += lines
        if !lines.isEmpty { backup.needsAttention = true }
    }

    private func selectCreated(_ site: BackupCreatedSite) async {
        backup.created = site
        showBackupPhase(appText("backup.registration"))
        backup.selectionFailed = !(await refreshConfiguration(imported: site, immediate: true))
        backup.needsAttention = backup.selectionFailed
    }

    func retireDuplicate(_ session: BackupDuplicateSession) async {
        backup.importing = BackupImportDraft()
        backup.cancellation = BackupCancellation()
        switch await worker(.cancelDuplicate(session), selection: .init()) {
        case .success(.duplicateCancelled(let cleanup)): recordCleanup(cleanup)
        case .failure(let failure):
            backup.failure = failure
            backup.needsAttention = true
            recordCleanup(failure.cleanup)
        default: break
        }
    }
}
