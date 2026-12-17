import Foundation

// A receipt identifies a logical generation. For a reviewed operation, also
// pin the local objects that supplied its bytes, even for a shared vault.
struct VaultGenerationPin: Equatable, Sendable {
    let receipt: BackupReceipt
    let folder: FolderIdentity
    let generation: FolderIdentity
    let marker: BackupFileStamp
    let record: BackupFileStamp
    let reservation: BackupFileStamp
    let file: BackupFileIdentity

    init(_ receipt: BackupReceipt, vault: BackupVault) throws {
        let id = receipt.generation
        guard vault.identity == receipt.vault, try BackupReceipt(vault.requireSupported(id), in: vault) == receipt else {
            throw ImportReviewChanged()
        }
        try vault.recheck(receipt.vault.marker)
        self.receipt = receipt
        folder = try FolderIdentity(vault.folder)
        generation = try FolderIdentity(vault.generation(id))
        marker = try BackupFileStamp(vault.folder.appending(path: ".localweb-vault"))
        record = try BackupFileStamp(vault.receipt(id))
        reservation = try BackupFileStamp(vault.generation(id).appending(path: ".reservation"))
        file = try BackupFileIdentity(vault.archive(id))
    }

    func check(_ vault: BackupVault) throws {
        guard (try? Self(receipt, vault: vault)) == self else { throw ImportReviewChanged() }
    }

    func check(_ stack: LocalStack, settings: Settings) throws {
        let identity = receipt.vault
        guard let vault = try? BackupVault(stack: stack, settings: settings, location: identity.folder,
                                          allowShared: identity.shared, mode: .openExisting) else { throw ImportReviewChanged() }
        try check(vault)
    }
}

package struct RecreationBackup: Sendable {
    package enum LocalChange: Sendable { case unsaved, savedLater, noLaterSave, unknown }
    package let row: BackupRow
    package let source: BackupSource?
    package let change: LocalChange
    package let limits: [BackupImportConflict]
    package var proposalFailure: String?
    package var eligible: Bool { row.verification == .verified && source != nil && limits.isEmpty && proposalFailure == nil }
}

extension LocalStack {
    func withReadOnlyVault<T>(_ selection: BackupVaultSelection, settings: Settings, _ body: (BackupVault) throws -> T) throws -> T {
        let vault = try BackupVault(stack: self, settings: settings, location: selection.location,
                                    allowShared: selection.allowShared, mode: .openExisting)
        return try withLocalLock(at: vault.folder.appending(path: ".lock"), deadline: .now, existingOnly: true) {
            try vault.recheck(selection.marker)
            return try body(vault)
        }
    }

    private func verifiedGeneration(_ receipt: BackupReceipt, vault: BackupVault, run: BackupRun) throws -> VerifiedBackupFile {
        let pin = try VaultGenerationPin(receipt, vault: vault)
        let manifest = try vault.read(receipt.generation, run: run, readOnly: true)
        try pin.check(vault)
        var file = VerifiedBackupFile(manifest, digest: receipt.manifestSHA256, file: receipt.archive, identity: pin.file)
        file.pin = pin
        return file
    }

    package func reviewGeneration(_ receipt: BackupReceipt, context: BackupContext = .init()) throws(BackupFailure) -> VerifiedBackupFile {
        let run = BackupRun(context)
        let identity = receipt.vault
        do {
            return try withImportLocks(run) { settings in
                try withReadOnlyVault(.init(location: identity.folder, allowShared: identity.shared, marker: identity.marker),
                                      settings: settings) { vault in
                    try verifiedGeneration(receipt, vault: vault, run: run)
                }
            }
        } catch { throw run.failure(error) }
    }

    package func recreationBackups(_ comparison: RecreationComparison, vault selected: BackupVaultSelection,
                                   context: BackupContext = .init()) throws(BackupFailure) -> [RecreationBackup] {
        guard let old = comparison.localCreationID, let new = comparison.sharedCreationID, old != new else { return [] }
        let run = BackupRun(context)
        do {
            return try withImportLocks(run) { settings in
                try withReadOnlyVault(selected, settings: settings) { vault in
                    try vault.list(run: run).compactMap { item in
                        guard item.site == comparison.siteID, item.creationId == old else { return nil }
                        var checked = item
                        var source: BackupSource?
                        var limits: [BackupImportConflict] = []
                        var proposalFailure: String?
                        if item.verification != "unsupported" {
                            do {
                                let file = try verifiedGeneration(BackupReceipt(item, in: vault), vault: vault, run: run)
                                source = file.source
                                checked.verification = "verified"
                                checked.checkedFile = file.identity.stamp
                                let registry = try SiteRegistry.checked(settings)
                                let target = try restoreCandidate(file, settings: settings, registry: registry, run: run)
                                // The next sheet can select any installed PHP series.
                                limits = try importConflicts(target, source: file.source, settings: settings, registry: registry,
                                                             checkPHP: file.source.kind == .staticSite || installations(settings).isEmpty)
                            } catch is CancellationError { throw CancellationError() }
                            catch {
                                if source == nil {
                                    checked.verification = (error as? LocalWebError)?.message == backupError("invalid").message
                                        ? "suspect" : "unverified"
                                }
                                else { proposalFailure = coreText("backupFailure." + BackupFailure.classify(error).rawValue) }
                            }
                        }
                        let change: RecreationBackup.LocalChange
                        if comparison.unsaved == true || comparison.pending == true { change = .unsaved }
                        else if comparison.unsaved == false, let last = comparison.applied?.createdAt,
                                let backup = ISO8601DateFormatter().date(from: item.createdAt) {
                            change = last > backup ? .savedLater : .noLaterSave
                        } else { change = .unknown }
                        return RecreationBackup(row: vault.summary(checked), source: source, change: change,
                                                limits: limits, proposalFailure: proposalFailure)
                    }
                }
            }
        } catch { throw run.failure(error) }
    }

    // Unlike a duplicate, a multisite installation can keep its path after
    // deletion. A still-occupied path or different port is a field conflict.
    func restoreCandidate(_ file: VerifiedBackupFile, settings: Settings, registry: SiteRegistry, run: BackupRun) throws -> BackupImportTarget {
        guard let pin = file.pin else { throw ImportReviewChanged() }
        try pin.check(self, settings: settings)
        let source = file.source
        func candidate(_ db: Database?) throws -> BackupImportTarget {
            for index in 1...256 {
                try run.checkCancellation()
                let suffix = index == 1 ? "-old" : "-old-\(index)"
                let id = String(source.original.id.prefix(32 - suffix.count)) + suffix
                let path = source.network == nil ? id + (source.singleFile ? ".php" : "") : source.original.path
                let target = BackupImportTarget(id: id, path: path, schema: source.hasDatabase ? "lw_" + id : nil,
                                                 name: id, php: source.php)
                let conflicts = try importConflicts(target, source: source, settings: settings, registry: registry,
                                                    checkPHP: false)
                if conflicts.contains(.unrecognized) { return target }
                guard conflicts.allSatisfy({ source.network != nil && [.networkURL, .destination, .overlap, .parent].contains($0) })
                else { continue }
                if let db, let schema = target.schema {
                    do { try db.requireResolutionDestination(schema) }
                    catch StartBlocker.sharedDatabase { continue }
                }
                return target
            }
            throw BackupFailure.Kind.candidateLimit
        }
        guard source.hasDatabase, !entryIsMissing(layout.data.appending(path: "mysql")) else { return try candidate(nil) }
        let probe = Site(id: source.original.id, name: source.name, path: source.original.path, kind: source.kind,
                         database: source.original.schema, php: source.php)
        return try withBackupDatabase(probe, settings: settings, run: run, candidate)
    }

    package func importGeneration(_ generation: UUID, vault selected: BackupVaultSelection, site: String?, name: String?,
                                  path: String?, schema: String?, php: String?, confirm: Bool) throws -> SiteBackupResult {
        let run = BackupRun(.init())
        let file = try withImportLocks(run) { settings in
            try withReadOnlyVault(selected, settings: settings) { vault in
                try verifiedGeneration(BackupReceipt(vault.requireSupported(generation), in: vault), vault: vault, run: run)
            }
        }
        guard case .candidate(var target) = try performBackup(.importCandidate(file)) else { throw backupError("invalid") }
        if let site {
            target.id = site
            if file.source.network == nil { target.path = site + (file.source.singleFile ? ".php" : "") }
            if file.source.hasDatabase { target.schema = "lw_" + site }
            target.name = site
        }
        if let name { target.name = name }
        if let path { target.path = path }
        if let schema { target.schema = schema }
        if let php { target.php = php }
        var result = SiteBackupResult()
        result.site = target.id
        result.name = target.name
        result.php = target.php
        result.schema = target.schema
        result.mariaDBVersion = file.source.databaseVersion
        result.vault = file.pin?.receipt.vault.folder.path
        result.archivePath = file.file.path
        result.dryRun = !confirm
        switch try reviewedImport(file, target: target, run: run) {
        case .blocked(let issues):
            if confirm { throw LocalWebError(issues.map(\.message).joined(separator: "\n")) }
            result.conflicts = issues.map(\.message)
        case .ready(let plan):
            result.registry = plan.registry.path
            result.destination = plan.destination.path
            result.url = plan.url
            result.notice = coreText(confirm ? "siteBackup.imported" : "siteBackup.import-plan", target.id)
            if confirm {
                guard case .imported(let created, _) = try performBackup(.confirmImport(plan.review)) else { throw backupError("invalid") }
                result.creationId = created.creationId
            }
        }
        return result
    }
}
