import AppKit
import LocalWebCore

struct DeletionDraft {
    var enabled = true
    var trash = false
    var location: URL?
    var output: URL?
    var folder: URL?
    var shared = false
    var approved = false
    var reviewed: PreDeleteReview?
    var failure: PreDeleteFailure?
    var error: String?
    var targetChanged = false
    var attempted = false
    var retained: BackupReceipt?
    var written: URL?
    var result: PreDeleteResult?
    var resumed: PreDeleteBackup?
    var saved: PreDeleteBackup? { result?.backup ?? resumed }
    var restoreAfterDismissal: BackupReceipt?

    var requiresStop: Bool { failure?.cause == .stoppedRequired }
    var interrupted: Bool { failure?.cause == .resume || failure?.cause == .deletion }

    mutating func rejectTarget() {
        invalidate()
        targetChanged = true
        error = appText("delete.targetChanged")
    }

    mutating func invalidate() {
        reviewed = nil
        failure = nil
        error = nil
        attempted = false
    }

    mutating func failed(_ problem: PreDeleteFailure) {
        reviewed = nil
        failure = problem
        if let receipt = problem.backup { retained = receipt }
        if let output = problem.output { written = output }
    }

    func permits(_ plan: SiteDeletionPlan) -> Bool {
        guard !targetChanged, plan.blocked == nil, !requiresStop, !interrupted, error == nil, saved == nil else { return false }
        return !enabled || (reviewed?.plan == plan && failure == nil && (!shared || approved))
    }
}

extension DashboardModel {
    var deletionPresented: Bool { deleteReview != nil || deletion.saved != nil }

    func closeDeletion(restore: Bool = false) {
        guard !busy, backupPicker == nil else { return }
        if restore { deletion.restoreAfterDismissal = deletion.saved?.receipt }
        deletion.result = nil
        deletion.resumed = nil
        deleteReview = nil
    }

    func deletionDidClose() {
        let receipt = deletion.restoreAfterDismissal
        deletion = DeletionDraft()
        guard let receipt, canOpenBackup else { return }
        backup = BackupWorkspace(entry: .vault(nil))
        backup.selectVault(receipt.vault.folder, shared: receipt.vault.shared)
        backup.marker = receipt.vault.marker
        backup.generation = receipt.generation
        panel = .backup
        restoreAsNew(receipt)
    }

    func chooseDeletionVault() {
        let picker = NSOpenPanel()
        picker.title = appText("backup.chooseVault")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        pick(picker) { url in self.changeDeletion { $0.location = url } }
    }

    func chooseDeletionOutput() {
        guard let id = deleteReview?.id else { return }
        let picker = NSSavePanel()
        picker.nameFieldStringValue = BackupPresentation.filename(id)
        picker.message = appText("backup.newFile")
        pick(picker) { url in self.changeDeletion { $0.output = url } }
    }
}
