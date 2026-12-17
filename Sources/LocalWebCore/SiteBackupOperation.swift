import Darwin
import Foundation

// These values cross the worker boundary. None of them is part of the CLI or vault encoding.
package struct BackupVaultSelection: Sendable {
    package var location: URL?
    package var allowShared: Bool
    package var marker: UUID?

    package init(location: URL? = nil, allowShared: Bool = false, marker: UUID? = nil) {
        self.location = location
        self.allowShared = allowShared
        self.marker = marker
    }
}

package struct BackupVaultIdentity: Codable, Sendable, Equatable {
    package let folder: URL
    package let marker: UUID
    package let shared: Bool
}

package struct BackupSiteReview: Sendable, Equatable {
    let site: Site
    let root: FolderIdentity
    let parent: FolderIdentity
    let folder: FolderIdentity?
    let file: BackupFileIdentity?
    package let location: URL
    package let currentURL: String
    package var name: String { site.name }

    init(site: Site, settings: Settings) throws {
        self.site = site
        let live = settings.htdocs.appending(path: site.path)
        guard SiteBackupArchive.isCanonical(live) else { throw CreationMismatch() }
        location = canonical(live)
        root = try FolderIdentity(settings.sharedRoot)
        parent = try FolderIdentity(live.deletingLastPathComponent())
        let single = site.isSingleFile(in: settings)
        folder = single ? nil : try FolderIdentity(live)
        file = single ? try BackupFileIdentity(live) : nil
        currentURL = "http://localhost:\(settings.sitePort)" + site.webPath(in: settings)
    }

    package var canOverwrite: Bool { site.folderIdentity == nil || site.folderIdentity == folder }
    package var id: String { site.id }
    package var creationId: UUID? { site.creationId }
    package var path: String { site.path }
    package var database: String? { site.database }
}

package struct BackupReceipt: Codable, Sendable, Equatable {
    package let vault: BackupVaultIdentity
    package let generation: UUID
    package let site: String
    package let creationId: UUID?
    package let manifestSHA256: String
    package var archive: URL { vault.folder.appending(path: generation.uuidString + "/generation.lws") }

    init(_ row: SiteBackupRecord, in vault: BackupVault) {
        self.vault = vault.identity
        generation = row.generation
        site = row.site
        creationId = row.creationId
        manifestSHA256 = row.manifestSHA256
    }
}

package struct BackupRow: Sendable {
    package enum Verification: String, Sendable { case verified, unverified, suspect, unsupported }
    package enum Freeze: Equatable, Sendable { case frozen(UUID), unfrozen, unknown }
    package let receipt: BackupReceipt
    package let createdAt: String
    package let purpose: String
    package let size: Int64?
    package let verification: Verification
    package let pinned: Bool?
    package let freeze: Freeze
    package var freezeGuidance: String?
    package var originalURL: String?
    package var name: String?
}

package struct VerifiedBackupFile: Sendable {
    var pin: VaultGenerationPin?
    package let source: BackupSource
    package let file: URL
    let identity: BackupFileIdentity
    package let generation: UUID
    package let site: String
    package let creationId: UUID?
    package let createdAt: String
    package let manifestSHA256: String
}

package enum BackupChange: String, Sendable { case pin, unpin, freeze, unfreeze, delete }
package enum RecoveryChoice: String, Sendable { case resume, rollback }

package enum BackupRequest: Sendable {
    case createVault
    case list(site: String? = nil)
    case create(BackupSiteReview, output: URL? = nil)
    case export(BackupReceipt, output: URL)
    case verifyFile(URL)
    case importCandidate(VerifiedBackupFile)
    case planImport(VerifiedBackupFile, BackupImportTarget)
    case confirmImport(BackupImportReview)
    case previewDuplicate(String, target: BackupImportTarget? = nil)
    case duplicate(BackupDuplicatePreview)
    case replanDuplicate(BackupDuplicateSession, BackupImportTarget)
    case cancelDuplicate(BackupDuplicateSession)
    case verifyGeneration(BackupReceipt)
    case change(BackupReceipt, BackupChange, representative: UUID? = nil)
    case restore(BackupSiteReview, BackupReceipt, confirmSharedFiles: Bool)
    case recover(BackupRecoveryReview, RecoveryChoice, confirmSharedFiles: Bool)
}

package enum BackupEffect: Sendable { case restored, rolledBack, unchanged }
package enum BackupOperationResult: Sendable {
    case vaultCreated(BackupVaultIdentity)
    case listed(BackupVaultIdentity, [BackupRow])
    case captured(BackupReceipt, output: URL?, notice: String?)
    case exported(BackupReceipt, output: URL, notice: String?)
    case fileVerified(VerifiedBackupFile)
    case candidate(BackupImportTarget)
    case importPlanned(BackupImportDecision)
    case duplicatePreview(BackupDuplicatePreview)
    case duplicatePlanned(BackupDuplicateSession, BackupImportDecision)
    case duplicateCancelled(BackupCleanup)
    case imported(BackupCreatedSite, BackupCleanup)
    case generationVerified(BackupRow)
    case changed(BackupRow)
    case deleted(UUID)
    case restored(BackupEffect, before: UUID?, admission: BackupCleanup.Status)
}

package enum BackupPhase: String, Sendable {
    case starting, locking, preflight, reconcile, listing, maintenance, inventory
    case database, dump, testRestore, writing, reading, publishing, copying, placing, protection, deleting
    case quiescing, evacuating, prepared, switchingFiles, switchingDatabase, checked, rollingBack, unchanged
    case databaseRelease, admission, unpacking, restoringDatabase, updatingWordPress, deletingSite
}

package struct BackupProgress: Sendable {
    package let operationID: UUID
    package let phase: BackupPhase
    package let pass: Int
    package var count: Int?
    package var totalCount: Int?
    package var bytes: UInt64?
    package var totalBytes: UInt64?
    package let cancellable: Bool
}

package struct BackupContext: Sendable {
    package let operationID: UUID
    package let progress: (@Sendable (BackupProgress) -> Void)?
    package let cancelled: @Sendable () -> Bool
    package var finishCancellation: (@Sendable () -> Bool)?
    #if DEBUG
    var preDeleteFreeBytes: UInt64?
    var preDeleteCheckpoint: (@Sendable (String) throws -> Void)?
    var copyError: Int32?
    var beforeImportProof: (@Sendable (URL) throws -> Void)?
    var beforeRenamedVerification: (@Sendable () throws -> Void)?
    var beforeImportSwap: (@Sendable () throws -> Void)?
    var beforeImportCleanup: (@Sendable () throws -> Void)?
    #endif

    package init(operationID: UUID = UUID(), progress: (@Sendable (BackupProgress) -> Void)? = nil,
                 cancelled: @escaping @Sendable () -> Bool = { false }) {
        self.operationID = operationID
        self.progress = progress
        self.cancelled = cancelled
    }
}

package struct BackupCommitted: Sendable {
    package internal(set) var imported: BackupCreatedSite?
    var deleted: PreDeleteResult?
    var exportNotice: String?
    package fileprivate(set) var captured: BackupReceipt?
    package internal(set) var before: BackupReceipt?
    package internal(set) var output: URL?
    package internal(set) var effect: BackupEffect?
    package internal(set) var rollingBack = false
}

package struct BackupCleanup: Sendable {
    package enum Status: Sendable { case notRequired, pending, completed, failed }
    package internal(set) var database: Status = .notRequired
    package internal(set) var admission: Status = .notRequired
    package internal(set) var temporaryFile: Status = .notRequired
    package internal(set) var retained: URL?
    package internal(set) var leftovers: [BackupLeftover] = []
    var retainedDatabase: String?
    var retainedAccount: String?
    var unknownDatabase: String?
    var unknownAccount: String?
    var unknownPaths: [URL] = []
    package var retainedNames: [String] {
        [retainedDatabase.map { coreText("siteBackup.retained-database", $0) },
         retainedAccount.map { coreText("siteBackup.retained-account", $0) },
         unknownDatabase.map { coreText("siteBackup.unknown-database", $0) },
         unknownAccount.map { coreText("siteBackup.unknown-account", $0) }].compactMap { $0 }
            + unknownPaths.map { coreText("siteBackup.unknown-path", $0.path) }
    }
    var importDetails: [String] { retainedNames + leftovers.map(\.path.path) }
    package internal(set) var sourceAdmission: Status = .notRequired
    package internal(set) var sourceDatabase: Status = .notRequired
}

package struct BackupFailure: LocalizedError, Sendable {
    package enum Kind: String, Error, Sendable {
        case busy, input, protected, identityChanged, conflict, maintenance, noSpace, permission
        case interrupted, cancelled, invalid, vault, reviewChanged, other
        case candidateParent, candidateLimit, freezeChanged, freezeUnavailable
    }
    package let kind: Kind
    package let phase: BackupPhase
    package let committed: BackupCommitted
    package let cleanup: BackupCleanup
    var specific: StoredMessage?
    package var safeDetail: String { specific?.display ?? coreText("backupFailure." + kind.rawValue) }

    // Only messages with known, non-sensitive arguments may replace the generic GUI reason.
    static func safeMessage(_ error: Error) -> StoredMessage? {
        var message = StoredMessage(error)
        while case .localized("operation.cleanup-also-failed", let parts) = message, let first = parts.first {
            message = first
        }
        if case .joined(let parts, _) = message, let first = parts.first { message = first }
        guard case .localized(let key, _) = message else { return nil }
        switch key {
        case "deletionRecovery.review-again", "deletionRecovery.review-protected", "deletionRecovery.undo-incomplete",
             "siteBackup.peer", "siteBackup.finish-checked", "preDelete.inUse", "preDelete.reconnect", "deletionRecovery.database-changed",
             "deletionRecovery.account-changed", "deletionRecovery.account-unverified", "deletionRecovery.site-folder-changed",
             "startBlocker.unrecognizedRegistration.guidance", "startBlocker.sharedFolder.guidance",
             "startBlocker.sharedDatabase.guidance", "siteRegistry.unsupported-id", "siteRegistry.legacy-redmine-id",
             "siteBackup.import-definer", "siteBackup.volume", "siteBackup.generation-missing",
             "backupFailure.freezeUnavailable", "siteBackup.freeze-unavailable",
             "siteBackup.checked-damaged", "siteBackup.checked-missing", "siteBackup.checked-unverified":
            return message
        default: return nil
        }
    }
    package var errorDescription: String? {
        ([safeDetail] + cleanup.importDetails).joined(separator: "\n")
    }

    static func classify(_ error: Error) -> Kind {
        if let kind = error as? Kind { return kind }
        if error is LocalLockTimeout { return .busy }
        if error is CancellationError { return .cancelled }
        if error is ImportReviewChanged { return .reviewChanged }
        if error is CreationMismatch { return .identityChanged }
        if let message = (error as? LocalWebError)?.message, case .localized(let key, _) = message {
            switch key {
            case "siteBackup.space": return .noSpace
            case "siteBackup.permission", "model.private-file-ownership", "model.private-directory-ownership": return .permission
            case "siteBackup.identity", "siteBackup.changed": return .identityChanged
            case "siteBackup.vault": return .vault
            case "backupFailure.freezeUnavailable", "siteBackup.freeze-unavailable": return .freezeUnavailable
            case "siteBackup.checked-damaged", "siteBackup.checked-missing", "siteBackup.checked-unverified": return .interrupted
            case "siteBackup.protected", "siteBackup.output-protected", "siteBackup.shared-files", "preDelete.inUse": return .protected
            case "siteBackup.journal", "siteBackup.finish-checked", "siteBackup.delete-retained": return .interrupted
            case "database.local-database-or-account-same-name-already", "siteBackup.output-exists", "siteBackup.history": return .conflict
            case "siteBackup.maintenance", "siteBackup.htdocs", "siteBackup.shared-pool": return .maintenance
            case "siteBackup.invalid", "siteBackup.legacy-generation", "siteBackup.generation-missing", "siteBackup.format-version": return .invalid
            case "siteBackup.output-directory", "siteBackup.output-parent", "siteBackup.output-symlink",
                 "siteBackup.input-type", "siteBackup.input-missing", "siteBackup.site", "siteBackup.destination": return .input
            default: break
            }
        }
        let ns = error as NSError
        let cause = ns.userInfo[NSUnderlyingErrorKey] as? NSError ?? ns
        if cause.domain == NSPOSIXErrorDomain {
            switch Int32(cause.code) {
            case ENOSPC: return .noSpace
            case EACCES, EPERM, EROFS: return .permission
            case EEXIST: return .conflict
            default: break
            }
        }
        return .other
    }
}

// Synchronous, confined to a single operation. Keep the first failure even when
// rollback, recording or admission later throws a combined/localized error.
final class BackupRun {
    let context: BackupContext
    var progress: BackupProgress
    var committed = BackupCommitted()
    var cleanup = BackupCleanup()
    var reviewedSite: BackupSiteReview?
    var expected: BackupReceipt?
    var representative: UUID?
    var originalURLs: [UUID: String] = [:]
    var siteNames: [UUID: String] = [:]
    var recovery: BackupRecoveryReview?
    var vault: BackupVaultIdentity?
    var rows: [BackupRow] = []
    var verified: VerifiedBackupFile?
    var duplicatePreview: BackupDuplicatePreview?
    var job: DuplicateJob?
    private var primary: (BackupFailure.Kind, BackupPhase, StoredMessage?)?

    func resumeDuplicate(_ session: BackupDuplicateSession) {
        job = session.job
        cleanup.sourceAdmission = session.admission
        cleanup.sourceDatabase = session.database
    }

    func finishDuplicate(_ stack: LocalStack) {
        if duplicatePreview != nil {
            cleanup.sourceAdmission = cleanup.admission
            cleanup.sourceDatabase = cleanup.database
        }
        job?.remove(stack, run: self)
    }

    init(_ context: BackupContext) {
        self.context = context
        progress = BackupProgress(operationID: context.operationID, phase: .starting, pass: 0, cancellable: true)
    }

    func begin(_ phase: BackupPhase, count: Int? = nil, totalCount: Int? = nil,
               bytes: UInt64? = nil, totalBytes: UInt64? = nil, cancellable: Bool = false) {
        progress = BackupProgress(operationID: context.operationID, phase: phase, pass: progress.pass + 1,
                                  count: count, totalCount: totalCount, bytes: bytes, totalBytes: totalBytes,
                                  cancellable: cancellable)
        context.progress?(progress)
    }

    func startTransfer(_ phase: BackupPhase, _ manifest: SiteBackupManifest, cancellable: Bool = false) {
        // Called only after validate has bounded both the member count and total size.
        let count = manifest.members.lazy.filter { $0.kind == .file }.count
        begin(phase, count: 0, totalCount: count, bytes: 0,
              totalBytes: manifest.members.reduce(0) { $0 + $1.size }, cancellable: cancellable)
    }

    func advance(count: Int = 0, bytes: Int = 0) {
        progress.count? += count
        progress.bytes? += UInt64(bytes)
        context.progress?(progress)
    }

    func checkCancellation() throws {
        if progress.cancellable && context.cancelled() { throw CancellationError() }
    }

    func published(_ row: SiteBackupRecord, in vault: BackupVault) {
        let receipt = BackupReceipt(row, in: vault)
        if row.purpose == "pre-restore" { committed.before = receipt }
        else if job != nil { job?.receipt = receipt }
        else { committed.captured = receipt }
    }

    // A failed capture can already have a primary error when readmission excludes a site.
    func reportExcludedSites(_ messages: [StoredMessage]) {
        let reasons = primary.map { [$0.2 ?? StoredMessage("backupFailure." + $0.0.rawValue)] } ?? []
        primary = (primary?.0 ?? .maintenance, primary?.1 ?? progress.phase, .joined(reasons + messages, separator: "\n"))
    }

    func remember(_ error: Error) {
        if primary == nil { primary = (BackupFailure.classify(error), progress.phase, BackupFailure.safeMessage(error)) }
    }

    func failure(_ error: Error) -> BackupFailure {
        remember(error)
        return BackupFailure(kind: primary?.0 ?? .other, phase: primary?.1 ?? progress.phase,
                             committed: committed, cleanup: cleanup, specific: primary?.2)
    }
}

extension LocalStack {
    package func backupVaultDestination(_ location: URL? = nil) throws(BackupFailure) -> (folder: URL, shared: Bool) {
        let run = BackupRun(.init())
        run.begin(.locking)
        do {
            return try withLocalLock(at: layout.root.appending(path: ".lock"), deadline: .now, existingOnly: true) {
                run.begin(.preflight)
                return try BackupVault.destination(stack: self, settings: settings(), location: location, allowShared: true)
            }
        } catch { throw run.failure(error) }
    }

    package func reviewBackupSite(_ id: String) throws(BackupFailure) -> BackupSiteReview {
        let run = BackupRun(.init())
        run.begin(.locking)
        do {
            return try withLocalLock(at: layout.root.appending(path: ".lock"), deadline: .now, existingOnly: true) {
                run.begin(.preflight)
                let settings = try settings()
                guard let site = try SiteRegistry(settings).sites.first(where: { $0.id == id }) else {
                    throw backupError("site", id)
                }
                return try BackupSiteReview(site: site, settings: settings)
            }
        } catch { throw run.failure(error) }
    }

    package func performBackup(_ request: BackupRequest, vault: BackupVaultSelection = .init(),
                               context: BackupContext = .init()) throws(BackupFailure) -> BackupOperationResult {
        let run = BackupRun(context)
        do {
            switch request {
            case .confirmImport(let review):
                if let session = review.session { run.resumeDuplicate(session) }
            case .replanDuplicate(let session, _), .cancelDuplicate(let session):
                run.resumeDuplicate(session)
            default: break
            }
            run.begin(.starting, cancellable: true)
            try run.checkCancellation()
            func execute(_ action: String, site: String? = nil, receipt: BackupReceipt? = nil, file: URL? = nil,
                         confirm: Bool = false, recovery: RecoveryChoice? = nil) throws -> SiteBackupResult {
                run.expected = receipt
                return try executeBackup(action: action, site: site, generation: receipt?.generation,
                    vault: vault.location ?? receipt?.vault.folder ?? run.recovery?.vault.folder,
                    allowSharedVault: vault.allowShared, file: file, confirmSharedFiles: confirm,
                    recovery: recovery?.rawValue, run: run, marker: vault.marker)
            }
            switch request {
            case .createVault:
                _ = try execute("createVault")
                guard let identity = run.vault else { throw backupError("invalid") }
                return .vaultCreated(identity)
            case .list(let site):
                _ = try execute("list", site: site)
                guard let identity = run.vault else { throw backupError("invalid") }
                return .listed(identity, run.rows)
            case .create(let review, let output):
                run.reviewedSite = review
                let result = try execute("create", site: review.id, file: output)
                guard let receipt = run.committed.captured else { throw backupError("invalid") }
                return .captured(receipt, output: run.committed.output, notice: result.notice)
            case .export(let receipt, let output):
                let result = try execute("export", receipt: receipt, file: output)
                guard let placed = run.committed.output else { throw backupError("invalid") }
                return .exported(receipt, output: placed, notice: result.notice)
            case .verifyFile(let url):
                _ = try execute("verify", file: url)
                guard let summary = run.verified else { throw backupError("invalid") }
                return .fileVerified(summary)
            case .importCandidate(let file):
                return try withImportLocks(run) { settings in
                    if file.pin != nil { return .candidate(try restoreCandidate(file, settings: settings, registry: SiteRegistry.checked(settings), run: run)) }
                    return .candidate(try copyCandidate(for: file.source, settings: settings, registry: SiteRegistry.checked(settings),
                                                        duplicating: false, run: run))
                }
            case .planImport(let file, let target):
                return .importPlanned(try reviewedImport(file, target: target, run: run))
            case .previewDuplicate(let id, let target):
                return try withImportLocks(run) { settings in
                    .duplicatePreview(try duplicatePreview(id, target: target, settings: settings, run: run))
                }
            case .duplicate(let preview):
                guard let target = preview.target else { throw backupError("site") }
                let session = try captureDuplicate(preview, run: run)
                let decision = try reviewedImport(session.file, target: target, session: session, run: run)
                return .duplicatePlanned(session, decision)
            case .replanDuplicate(let session, let target):
                let decision = try reviewedImport(session.file, target: target, session: session, run: run)
                return .duplicatePlanned(session, decision)
            case .cancelDuplicate:
                run.finishDuplicate(self)
                return .duplicateCancelled(run.cleanup)
            case .confirmImport(let review):
                _ = try reviewedImport(review.file, target: review.target, session: review.session, confirming: review, run: run)
                guard let created = run.committed.imported else { throw backupError("invalid") }
                run.finishDuplicate(self)
                return .imported(created, run.cleanup)
            case .verifyGeneration(let receipt):
                _ = try execute("verify", receipt: receipt)
                guard let row = run.rows.first else { throw backupError("invalid") }
                return .generationVerified(row)
            case .change(let receipt, let change, let representative):
                run.representative = representative
                _ = try execute(change.rawValue, receipt: receipt)
                if change == .delete { return .deleted(receipt.generation) }
                guard let row = run.rows.first else { throw backupError("invalid") }
                return .changed(row)
            case .restore(let review, let receipt, let confirm):
                run.reviewedSite = review
                _ = try execute("restore", site: review.id, receipt: receipt, confirm: confirm)
            case .recover(let review, let choice, let confirm):
                run.recovery = review
                _ = try execute("restore", site: review.site, confirm: confirm, recovery: choice)
            }
            guard let effect = run.committed.effect else { throw backupError("invalid") }
            return .restored(effect, before: run.committed.before?.generation, admission: run.cleanup.admission)
        } catch {
            run.remember(error)
            run.finishDuplicate(self)
            throw run.failure(error)
        }
    }
}
