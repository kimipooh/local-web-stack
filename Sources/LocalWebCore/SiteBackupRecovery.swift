import Darwin
import Foundation

package enum BackupRecoveryAction: Sendable {
    case resume, rollback, continueRollback, finishUnchanged, finishChecked
    package var choice: RecoveryChoice { self == .resume || self == .finishChecked ? .resume : .rollback }
}

package struct BackupRecoveryReview: Sendable, Equatable {
    package let site: String
    package let vault: BackupVaultIdentity
    package let target: BackupSiteReview
    package var finishChecked: Bool { completion != nil }
    let journalDigest: String
    let candidate: BackupReceipt?
    let before: BackupReceipt?
    let completion: Completion?

    struct Completion: Sendable, Equatable {
        let pin: VaultGenerationPin
        let journalStamp: BackupFileStamp
        let other: UUID

        func notice(in vault: BackupVault) -> String? {
            // Do not require or hash the unused generation.
            guard (try? vault.requireSupported(other).verification) != "verified" else { return nil }
            return coreText("siteBackup.other-unverified", other.uuidString)
        }
    }

    func checkCompletion(_ file: URL, vault: BackupVault, settings: Settings) throws {
        guard let completion, try BackupSiteReview(site: target.site, settings: settings) == target,
              try BackupFileStamp(file) == completion.journalStamp,
              try SiteBackupArchive.digest(Data(contentsOf: file)) == journalDigest else {
            throw backupError("identity", site)
        }
        try completion.pin.check(vault)
    }
}

package struct FullRestoreRecovery: Sendable {
    package enum Problem: String, Error, Sendable {
        case invalidJournal, registration, wrongVault, generation, changedFiles
        package var reason: String { coreText("backupRecovery." + rawValue) }
    }

    package let file: URL
    package var site: String?
    package var phase: String?
    package var rollingBack: Bool?
    package var candidate: UUID?
    package var before: UUID?
    package var beforeExists: Bool?
    package var actions: [BackupRecoveryAction] = []
    package var review: BackupRecoveryReview?
    var detail: StoredMessage?
    package var guidance: String? { detail?.display }
    package var notice: String?
    package var notPossible: Problem?
}

extension BackupRestoreJournal {
    var checkedResult: UUID? { phase == "checked" ? (rollingBack ? before : candidate) : nil }
    var early: Bool { ["quiescing", "evacuating", "unchanged"].contains(phase) }

    func recoveryActions() throws -> [BackupRecoveryAction] {
        guard early || ["prepared", "switching-files", "switching-database", "checked", "rolling-back"].contains(phase),
              site.creationId != nil, candidate != before, workID != candidate, workID != before,
              (state != nil) == (!early && site.database != nil),
              state?.pending == nil, state?.creationId == nil || state?.creationId == site.creationId,
              state?.database == nil || state?.database == site.database else {
            throw FullRestoreRecovery.Problem.invalidJournal
        }
        if phase == "checked" { return [.finishChecked] }
        if phase == "unchanged" { return [.finishUnchanged] }
        if rollingBack || phase == "rolling-back" { return [.continueRollback] }
        return early ? [.resume, .finishUnchanged] : [.resume, .rollback]
    }
}

extension LocalStack {
    // A checked site has already passed its live checks. An unavailable archive
    // is a separate issue. Only report damage for a stable, identified body.
    private func checkedGeneration(_ id: UUID, rollingBack: Bool, vault: BackupVault,
                                   run: BackupRun?) throws -> (SiteBackupManifest, VaultGenerationPin) {
        func failure(_ reason: String) -> LocalWebError {
            let site = StoredMessage(rollingBack ? "siteBackup.checked-rollback" : "siteBackup.checked-restore")
            return LocalWebError(.localized("siteBackup.checked-" + reason, [site, .text(id.uuidString)]))
        }
        let pin: VaultGenerationPin
        do {
            let receipt = BackupReceipt(try vault.requireSupported(id), in: vault)
            pin = try VaultGenerationPin(receipt, vault: vault)
        } catch {
            throw failure(entryIsMissing(vault.archive(id)) ? "missing" : "unverified")
        }
        do {
            let manifest = try vault.read(id, run: run, readOnly: true)
            try pin.check(vault)
            return (manifest, pin)
        } catch is CancellationError { throw CancellationError() }
        catch {
            if entryIsMissing(vault.archive(id)) { throw failure("missing") }
            let damaged = (error as? LocalWebError)?.message == backupError("invalid").message && (try? pin.check(vault)) != nil
            throw failure(damaged ? "damaged" : "unverified")
        }
    }

    private func fullRestoreFiles() throws -> [URL] {
        if entryIsMissing(layout.state) { return [] }
        try requireRealDirectory(layout.state)
        return try fs.contentsOfDirectory(atPath: layout.state.path).filter { $0.hasPrefix(".full-restore-") }
            .sorted().map { layout.state.appending(path: $0) }
    }

    // A change is only a hint to schedule a locked inspection. Never report
    // an interrupted restore from this lightweight directory comparison.
    package func fullRestoreRecordsChanged(since known: Set<URL>) -> Bool {
        (try? Set(fullRestoreFiles())) != known
    }

    func requireNoFullRestoreJournals() throws {
        if try !fullRestoreFiles().isEmpty { throw LocalWebError(StoredMessage("backupRecovery.pending")) }
    }

    func requireBackupPublication(_ sites: [Site], admitting: String? = nil, allowing owner: ResolutionJournal? = nil) throws {
        for site in sites {
            try requireNoResolution(site, allowing: owner)
            if site.id == admitting { try requireBackupReadyForAdmission(site.id) }
            else { try requireNoBackupRestore(site.id) }
        }
    }

    // Inspection must not acquire a database lease or adopt legacy state.
    func requireRestoreOwner(_ journal: BackupRestoreJournal, settings: Settings, admission: SiteRegistry? = nil) throws {
        let site = journal.site
        guard try self.settings() == settings else { throw CreationMismatch() }
        try requireRestoreRegistration(site, registry: admission ?? SiteRegistry(settings))
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try store.checkOwnership { site.database != nil }
        guard let schema = site.database else { return }
        let current = try store.state()
        guard current.pending == nil, try !store.otherLocalSiteUses(schema),
              journal.early || (current.creationId == site.creationId && current.database == schema),
              journal.state?.creationId == nil || current.creationId == journal.state?.creationId,
              journal.state?.database == nil || current.database == journal.state?.database
        else { throw CreationMismatch() }
        let config = siteConfig(site.id, layout: layout)
        if !entryIsMissing(config), try GenerationStore.connectionDatabase(config) != schema { throw CreationMismatch() }
    }

    // Observation never calls list, starts services, reclaims work or updates a receipt.
    package func fullRestoreRecoveries(vault selection: BackupVaultSelection = .init()) throws(BackupFailure) -> [FullRestoreRecovery] {
        let run = BackupRun(.init())
        run.begin(.locking)
        do {
            let lock = layout.root.appending(path: ".lock")
            if entryIsMissing(lock), try fullRestoreFiles().isEmpty { return [] }
            return try withLocalLock(at: lock, deadline: .now, existingOnly: true) {
                let files = try fullRestoreFiles()
                guard !files.isEmpty else { return [] }
                let settings = try? settings()
                let vault = try? settings.map {
                    try BackupVault(stack: self, settings: $0, location: selection.location,
                                    allowShared: selection.allowShared, mode: .openExisting)
                }
                return files.map {
                    inspectRecovery($0, settings: settings, vault: vault, marker: selection.marker)
                }
            }
        } catch { throw run.failure(error) }
    }

    func inspectRecovery(_ file: URL, settings: Settings?, vault: BackupVault?, marker: UUID?,
                         run: BackupRun? = nil) -> FullRestoreRecovery {
        var result = FullRestoreRecovery(file: file)
        var problem = FullRestoreRecovery.Problem.invalidJournal
        do {
            try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
            let stamp = try BackupFileStamp(file)
            let data = try Data(contentsOf: file)
            try requireUniqueJSONKeys(data)
            let journal = try JSONDecoder().decode(BackupRestoreJournal.self, from: data)
            let site = journal.site
            guard try backupJournal(site.id).lastPathComponent == file.lastPathComponent else { throw problem }
            result.site = site.id
            result.phase = journal.phase
            result.rollingBack = journal.rollingBack
            result.candidate = journal.candidate
            result.before = journal.before
            let actions = try journal.recoveryActions()
            problem = .registration
            guard let settings else { throw problem }
            try requireRestoreOwner(journal, settings: settings)
            let live = settings.htdocs.appending(path: site.path)
            guard try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                  journal.folder == (try? FolderIdentity(live)),
                  journal.folder != nil || site.isSingleFile(in: settings),
                  site.folderIdentity == nil || site.folderIdentity == journal.folder else { throw problem }
            let target = try BackupSiteReview(site: site, settings: settings)
            problem = .wrongVault
            guard let vault, journal.vault == vault.marker else { throw problem }
            try vault.recheck(marker)
            problem = .generation
            let exists = !entryIsMissing(vault.generation(journal.before))
            result.beforeExists = exists
            let digest = SiteBackupArchive.digest(data)
            if let id = journal.checkedResult {
                let (manifest, pin) = try checkedGeneration(id, rollingBack: journal.rollingBack, vault: vault, run: run)
                try restoreMatches(manifest, site)
                guard !journal.rollingBack || manifest.purpose == "pre-restore" else { throw problem }
                let other = journal.rollingBack ? journal.candidate : journal.before
                let review = BackupRecoveryReview(site: site.id, vault: vault.identity, target: target,
                    journalDigest: digest, candidate: journal.rollingBack ? nil : pin.receipt,
                    before: journal.rollingBack ? pin.receipt : nil, completion: .init(pin: pin, journalStamp: stamp, other: other))
                result.notice = review.completion?.notice(in: vault)
                try review.checkCompletion(file, vault: vault, settings: settings)
                result.review = review
                result.actions = actions
                return result
            }
            guard exists || journal.early else { throw problem }
            func checked(_ id: UUID) throws -> (SiteBackupManifest, BackupReceipt) {
                let row = try vault.requireSupported(id)
                let manifest = try vault.read(id, run: run, readOnly: true)
                try restoreMatches(manifest, site)
                guard try vault.requireSupported(id).manifestSHA256 == row.manifestSHA256 else { throw problem }
                return (manifest, BackupReceipt(row, in: vault))
            }
            let candidate = try checked(journal.candidate)
            var before: BackupReceipt?
            if exists {
                let (previous, saved) = try checked(journal.before)
                guard previous.purpose == "pre-restore" else { throw problem }
                before = saved
                problem = .changedFiles
                let current = try SiteBackupArchive.inventory(live, run: run)
                guard compatibleRestoreFiles(current, candidate.0.members, previous.members) else { throw problem }
            }
            result.review = BackupRecoveryReview(site: site.id, vault: vault.identity, target: target,
                journalDigest: digest, candidate: candidate.1, before: before, completion: nil)
            result.actions = actions
        } catch {
            result.notPossible = problem
            if problem == .registration || result.phase == "checked" { result.detail = BackupFailure.safeMessage(error) }
        }
        return result
    }

    // The journal digest includes the work ID, both generation IDs, direction and phase.
    func validateRecovery(_ review: BackupRecoveryReview, choice: String?, settings: Settings,
                          vault: BackupVault, run: BackupRun) throws {
        let current = inspectRecovery(try backupJournal(review.site), settings: settings,
                                      vault: vault, marker: review.vault.marker, run: run)
        if review.finishChecked, let detail = current.detail { throw LocalWebError(detail) }
        guard current.review == review, current.actions.contains(where: { $0.choice.rawValue == choice }) else {
            throw backupError("identity", review.site)
        }
        run.reviewedSite = review.target
        run.committed.rollingBack = choice == "rollback"
        if let before = review.before { run.committed.before = before }
    }

    private func compatibleRestoreFiles(_ current: [BackupMember], _ candidate: [BackupMember],
                                        _ previous: [BackupMember]) -> Bool {
        let next = candidate.filter { $0.path != "database.sql" }
        let old = previous.filter { $0.path != "database.sql" }
        guard current.first == next.first || current.first == old.first,
              next.first?.kind == old.first?.kind else { return false }
        if current.first?.kind == .file { return current == next || current == old }
        let have = backupChildren(current), want = backupChildren(next), prior = backupChildren(old)
        return Set(have.keys).union(want.keys).union(prior.keys).allSatisfy {
            have[$0] == want[$0] || have[$0] == prior[$0]
        }
    }
}
