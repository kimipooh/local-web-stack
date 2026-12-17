import CryptoKit
import Darwin
import Foundation

package struct PreDeleteBackup: Codable, Equatable, Sendable {
    package let receipt: BackupReceipt
    package let bytes: Int64
    package var location: URL { receipt.archive }
}

package struct PreDeleteResult: Sendable {
    package let backup: PreDeleteBackup
    package let output: URL?
    package let reused: Bool
    package let notice: String?
}

package struct PreDeleteFailure: LocalizedError, Sendable {
    package enum Cause: String, Error, Sendable {
        case busy, stoppedRequired, identity, source, history, database, admin, vault, space
        case dump, verification, export, changed, resume, deletion, cancelled
    }
    package let cause: Cause
    package let phase: BackupPhase
    package let backup: BackupReceipt?
    package let output: URL?
    package let exportNotice: String?
    private let specificMessage: StoredMessage?
    package var nextStep: String { specificMessage?.display ?? coreText("preDelete." + cause.rawValue) }
    package var errorDescription: String? {
        [nextStep, backup.map { coreText("preDelete.retained", $0.archive.path) }, output?.path, exportNotice]
            .compactMap { $0 }.joined(separator: "\n")
    }

    init(_ error: Error, run: BackupRun) {
        // Failed verification can also leave an unverified dump in staging.
        var primary = StoredMessage(error)
        while case .localized("operation.cleanup-also-failed", let parts) = primary, let first = parts.first {
            primary = first
        }
        let failure = run.failure(error)
        if case .localized("database.foreign-definer", _) = primary { specificMessage = primary }
        else { specificMessage = failure.specific ?? BackupFailure.safeMessage(error) }
        phase = failure.phase
        backup = failure.committed.captured
        output = failure.committed.output
        exportNotice = failure.committed.exportNotice
        if let specific = error as? Cause { cause = specific }
        else if error is DatabaseObservationBusy || failure.kind == .busy { cause = .busy }
        else if failure.kind == .noSpace { cause = .space }
        else if failure.kind == .cancelled { cause = .cancelled }
        else if phase == .deletingSite { cause = .deletion }
        else if let problem = error as? LocalWebError, case .localized(let key, _) = problem.message,
                key.hasPrefix("dbAdmin.") { cause = .admin }
        else if failure.kind == .maintenance { cause = .database }
        else if failure.kind == .interrupted { cause = .resume }
        else if phase == .preflight && backup != nil { cause = .changed }
        else if phase == .dump { cause = .dump }
        else if phase == .testRestore || phase == .reading { cause = .verification }
        else if [.copying, .placing].contains(phase) { cause = .export }
        else if failure.kind == .identityChanged || failure.kind == .reviewChanged { cause = .changed }
        else if phase == .database { cause = .database }
        else if phase == .inventory || failure.kind == .input { cause = .source }
        else { cause = .vault }
    }
}

private typealias Refusal = PreDeleteFailure.Cause

// Store a digest, never the inventory itself, in local state. Order and member
// digests come from the same traversal as the per-entry lstat observations.
private struct DeleteInventory {
    let digest: String
    let resumeDigest: String
    let members: String
    let entries: [BackupMember]
    let bytes: UInt64
    let count: Int

    init(_ folder: URL, run: BackupRun? = nil) throws {
        var hash = SHA256()
        var resumeHash = SHA256()
        var root = true
        let list = try SiteBackupArchive.inventory(folder, run: run) { info in
            let m = info.st_mtimespec, c = info.st_ctimespec
            let stamp = "\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec)\n"
            hash.update(data: Data(stamp.utf8))
            // Moving the directory to Trash and back changes only its ctime.
            if root && info.st_mode & S_IFMT == S_IFDIR {
                resumeHash.update(data: Data("\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_size):\(m.tv_sec):\(m.tv_nsec)\n".utf8))
            } else { resumeHash.update(data: Data(stamp.utf8)) }
            root = false
        }
        entries = list
        members = try SiteBackupArchive.digest(backupJSON(list))
        hash.update(data: Data(members.utf8))
        resumeHash.update(data: Data(members.utf8))
        resumeDigest = resumeHash.finalize().map { String(format: "%02x", $0) }.joined()
        digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        bytes = list.reduce(0) { $0 + $1.size }
        count = list.filter { $0.kind == .file }.count
    }
}

private struct DeleteFacts: Codable, Equatable, Sendable {
    let creation: UUID
    let registration: String
    let root: FolderIdentity
    let parent: FolderIdentity
    let folder: FolderIdentity?
    let files: String
    // The member proof includes metadata except root directory ctime. Older proofs
    // contain only the manifest digest and must match the strict files hash.
    let members: String
    let state: String?
    let connection: String?
    let history: String
    let url: String
    let php: String?
}

private struct DeleteJournal: Codable, Equatable {
    let facts: DeleteFacts
    let receipt: BackupReceipt
    let database: String?
}

private struct ProtectedPlan: OperationPlan, Sendable {
    var token: UUID?
    let plan: SiteDeletionPlan
    let facts: DeleteFacts
    let vault: URL
    let marker: UUID?
    let parent: FolderIdentity
    let directory: FolderIdentity?
    let shared: Bool
    let output: URL?
    let outputParent: FolderIdentity?
    let sharedOutput: Bool
}

package struct PreDeleteReview: Sendable {
    fileprivate let expected: ProtectedPlan
    fileprivate let manifestMembers: String
    package let neededBytes: UInt64?
    package let freeBytes: UInt64?
    package let fileCount: Int
    package let fileBytes: UInt64
    package var plan: SiteDeletionPlan { expected.plan }
    package var token: UUID? { expected.token }
    package var vault: URL { expected.vault }
    package var shared: Bool { expected.shared }
    package var exportNotice: String? {
        guard expected.sharedOutput else { return nil }
        return coreText("siteBackup.export-shared", exportContents(database: database != nil, wordpress: plan.isWordPress))
    }
    package var database: String? { plan.conditions?.database }
    package var registrationOnly: Bool { plan.registrationOnly }
    package var singleFile: Bool { expected.facts.folder == nil }
    package var path: String { plan.conditions?.path ?? plan.id }
}

// A full SQL payload hash, including data and DDL. Strip only the final dated
// completion comment. An ambiguous trailer is never a proof of equality.
private func dumpFingerprint(_ file: URL, run: BackupRun? = nil, administrative: BackupDatabase? = nil,
                             hasViews: Bool = false) throws -> String {
    try checkDumpTrailer(file)
    let input = try SiteBackupArchive.input(file)
    defer { try? input.close() }
    let size = try input.seekToEnd()
    let offset = size > 256 ? size - 256 : 0
    try input.seek(toOffset: offset)
    let tail = try input.readToEnd() ?? Data()
    guard let marker = tail.range(of: Data("\n-- Dump completed".utf8), options: .backwards),
          let trailer = String(data: tail[(marker.lowerBound + 1)..<(tail.last == 10 ? tail.endIndex - 1 : tail.endIndex)], encoding: .utf8),
          dumpCompletionComment(trailer)
    else { throw Refusal.dump }
    var left = offset + UInt64(marker.lowerBound)
    try input.seek(toOffset: 0)
    var hash = SHA256()
    var viewWrapper: Range<UInt64>?
    if let meta = administrative {
        // The recovery copy includes --databases. Remove only the exact
        // prologue for the verified schema and defaults, never SQL in a row.
        let schema = "`\(meta.schema)`"
        let create = "CREATE DATABASE /*!32312 IF NOT EXISTS*/ \(schema) /*!40100 DEFAULT CHARACTER SET \(meta.charset) COLLATE \(meta.collation) */;"
        let wrapper = Data("--\n-- Current Database: \(schema)\n--\n\n\(create)\n\nUSE \(schema);\n\n".utf8)
        let header = try input.read(upToCount: Int(min(left, 16384))) ?? Data()
        guard let range = header.range(of: wrapper), range.lowerBound > 0,
              header[range.lowerBound - 1] == 10 else { throw Refusal.changed }
        hash.update(data: header[..<range.lowerBound])
        // --databases repeats USE immediately before the final view section.
        // Search backwards so a similar string in a routine is never stripped.
        if hasViews {
            let use = "--\n-- Current Database: \(schema)\n--\n\nUSE \(schema);\n\n"
            let section = Data("\n\(use)--\n-- Final view structure for view `".utf8)
            var end = left
            while end > UInt64(range.upperBound + section.count) {
                let start = end - min(end - UInt64(range.upperBound), 1_048_576)
                try input.seek(toOffset: start)
                let chunk = try input.read(upToCount: Int(end - start)) ?? Data()
                guard chunk.count == Int(end - start) else { throw Refusal.dump }
                if let found = chunk.range(of: section, options: .backwards) {
                    let offset = start + UInt64(found.lowerBound) + 1
                    viewWrapper = offset..<(offset + UInt64(use.utf8.count))
                    break
                }
                end = start + UInt64(section.count - 1)
            }
            guard viewWrapper != nil else { throw Refusal.changed }
        }
        try input.seek(toOffset: UInt64(range.upperBound))
        left -= UInt64(range.upperBound)
    }
    while left > 0 {
        try run?.checkCancellation()
        var count = min(left, 1_048_576)
        if let wrapper = viewWrapper {
            let position = try input.offset()
            if position == wrapper.lowerBound {
                try input.seek(toOffset: wrapper.upperBound)
                left -= UInt64(wrapper.count)
                viewWrapper = nil
                continue
            }
            count = min(count, wrapper.lowerBound - position)
        }
        guard let block = try input.read(upToCount: Int(count)), !block.isEmpty else { throw Refusal.dump }
        hash.update(data: block)
        left -= UInt64(block.count)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

private func freeBytes(_ path: URL, run: BackupRun?) -> UInt64? {
    #if DEBUG
    if let forced = run?.context.preDeleteFreeBytes { return forced }
    #endif
    return (try? fs.attributesOfFileSystem(forPath: path.path)[.systemFreeSize] as? NSNumber)?.uint64Value
}

extension LocalStack {
    func checkPreDeleteSpace(_ manifest: SiteBackupManifest, vault: BackupVault, run: BackupRun?) throws {
        let files = manifest.members.reduce(0) { $0 + $1.size }
        let archive = try files + UInt64(backupJSON(manifest).count + SiteBackupArchive.signature.count + 8 + 32)
        let same = try FolderIdentity(layout.staging).device == FolderIdentity(vault.folder).device
        guard let local = freeBytes(layout.staging, run: run), let available = freeBytes(vault.folder, run: run),
              available >= archive + (same ? files : 0), local >= files else { throw Refusal.space }
    }

    private func requireNoAdminForDelete() throws {
        guard try databaseHold() == nil, try !databaseAdminWebUses("stack") else { throw Refusal.admin }
    }

    private func deleteFacts(_ plan: SiteDeletionPlan, settings: Settings, source: BackupSiteReview,
                             run: BackupRun?) throws -> (DeleteFacts, DeleteInventory) {
        let site = source.site
        guard let creation = site.creationId, try self.settings() == settings,
              (try? BackupSiteReview(site: site, settings: settings)) == source else { throw Refusal.identity }
        let registry = try SiteRegistry.checked(settings)
        _ = try registry.requireRegistration(plan.id, matching: plan.registration, rawDigest: plan.registrationDigest)
        let schemas = Set([site.database].compactMap { $0 })
        if let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: schemas) {
            throw LocalWebError(blocker.guidanceMessage)
        }
        guard !registry.sites.contains(where: { $0.id != site.id && importPathOverlaps($0, site, settings: settings) })
        else { throw Refusal.identity }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let connection = siteConfig(site.id, layout: layout)
        try requireNoAdminForDelete()
        if plan.conditions?.deleteFolder == true, plan.canTrashFolder {
            guard let expected = site.folderIdentity, expected == source.folder else { throw Refusal.identity }
        }
        try backupGuards(site, settings: settings, capture: source)
        try store.checkOwnership { site.database != nil }
        if let schema = site.database {
            guard let state = try? store.state(), state.creationId == creation, state.database == schema,
                  (try? GenerationStore.connectionDatabase(connection)) == schema,
                  !entryIsMissing(layout.data.appending(path: "mysql")),
                  (try? decode(Accounts.self, from: layout.account).sites[site.id]) != nil,
                  (try? requireRegisteredDatabase(settings)) != nil else { throw Refusal.database }
        }
        let history = try store.scan()
        guard history.scanIssues.isEmpty, history.unexpectedFiles.isEmpty,
              history.heads == (try store.state().generation.map { [$0] } ?? []) else { throw Refusal.history }
        let inventory: DeleteInventory
        do { inventory = try DeleteInventory(source.location, run: run) }
        catch is CancellationError { throw CancellationError() }
        catch { throw Refusal.source }
        let facts = DeleteFacts(creation: creation, registration: registry.digest, root: source.root,
            parent: source.parent, folder: source.folder, files: inventory.digest, members: inventory.resumeDigest,
            state: try DeletionRecord.hash(store.stateFile), connection: try DeletionRecord.hash(connection),
            history: try SiteBackupArchive.digest(backupJSON(history.records)), url: source.currentURL, php: site.php)
        return (facts, inventory)
    }

    private func deletionReview(_ plan: SiteDeletionPlan, selection: BackupVaultSelection, output: URL?,
                                run: BackupRun) throws -> (PreDeleteReview, Settings, BackupSiteReview) {
        run.begin(.preflight)
        try requireReadableRecoveryRecords()
        guard try deletionRecords().isEmpty else { throw Refusal.resume }
        guard let (settings, _, site, current) = try? deletion(plan.id, deleteFolder: plan.conditions?.deleteFolder == true)
        else { throw Refusal.identity }
        guard current == plan, site.creationId != nil else { throw Refusal.identity }
        guard current.blocked == nil, try owned(readRecord("apache", layout)) == nil || publicationState().currentMode == .site
        else { throw Refusal.stoppedRequired }
        guard let source = try? BackupSiteReview(site: site, settings: settings),
              (try? backupWordPressConfiguration(site, folder: source.location, settings: settings)) != nil || site.kind != .wordpress
        else { throw Refusal.source }
        let (facts, inventory) = try deleteFacts(current, settings: settings, source: source, run: run)
        run.begin(.preflight)
        let (folder, shared) = try BackupVault.destination(stack: self, settings: settings, location: selection.location,
                                                          allowShared: selection.allowShared)
        let parent = folder.deletingLastPathComponent()
        let missing = entryIsMissing(folder)
        let existing = missing ? parent : folder
        guard SiteBackupArchive.isCanonical(existing), access(existing.path, R_OK | W_OK | X_OK) == 0 else { throw Refusal.vault }
        var marker: UUID?
        if !missing {
            try requirePrivateFile(folder, mode: 0o700, type: S_IFDIR)
            if try !fs.contentsOfDirectory(atPath: folder.path).isEmpty {
                let vault = try BackupVault(stack: self, settings: settings, location: folder, allowShared: shared, mode: .openExisting)
                marker = vault.marker
                if try databaseOperationIsActive(folder.appending(path: ".lock")) { throw Refusal.busy }
            }
        }
        guard selection.marker == nil || marker == selection.marker else { throw Refusal.vault }
        if let output {
            guard (try? exportDestination(output, vaultFolder: folder, settings: settings)) != nil,
                  access(output.deletingLastPathComponent().path, W_OK | X_OK) == 0 else { throw Refusal.export }
        }
        let available = freeBytes(existing, run: run)
        // The UUID and ISO timestamp have fixed widths. SQL size is unknown
        // until capture, so use just the file payload as a lower bound for DB sites.
        var amount = inventory.bytes
        if site.database == nil {
            let manifest = captureManifest(site, settings: settings, members: inventory.entries,
                                           purpose: "pre-delete", id: UUID(), metadata: nil, network: nil)
            try SiteBackupArchive.validate(manifest)
            amount += try UInt64(backupJSON(manifest).count + SiteBackupArchive.signature.count + 8 + 32)
        }
        try requirePrivateFile(layout.staging, mode: 0o700, type: S_IFDIR)
        try requirePrivateFile(layout.state, mode: 0o700, type: S_IFDIR)
        let sameDisk = try FolderIdentity(existing).device == FolderIdentity(layout.staging).device
        guard available.map({ $0 >= amount + (sameDisk ? inventory.bytes : 0) }) ?? true,
              freeBytes(layout.staging, run: run).map({ $0 >= inventory.bytes }) ?? true else { throw Refusal.space }
        let expected = ProtectedPlan(plan: current, facts: facts, vault: folder, marker: marker,
            parent: try FolderIdentity(parent), directory: missing ? nil : try FolderIdentity(folder), shared: shared,
            output: output, outputParent: try output.map { try FolderIdentity($0.deletingLastPathComponent()) },
            sharedOutput: output.map { exportIsShared($0, settings: settings) } ?? false)
        return (PreDeleteReview(expected: expected, manifestMembers: inventory.members, neededBytes: site.database == nil ? amount : nil,
            freeBytes: available, fileCount: inventory.count, fileBytes: inventory.bytes), settings, source)
    }

    // Observation never creates a lock, vault, journal, or database process.
    package func reviewPreDelete(_ plan: SiteDeletionPlan, vault: BackupVaultSelection = .init(),
                                 output: URL? = nil) throws(PreDeleteFailure) -> PreDeleteReview {
        let run = BackupRun(.init())
        do {
            return try observingDatabaseLocks([".db-admin.lock", ".lock"].map { layout.root.appending(path: $0) }) { _ in
                try deletionReview(plan, selection: vault, output: output, run: run).0
            }
        } catch { throw PreDeleteFailure(error, run: run) }
    }

    // The CLI token is deliberately incompatible with a plain deletion plan.
    package func rememberPreDelete(id: String, deleteFolder: Bool, vault: BackupVaultSelection,
                                   output: URL?) throws(PreDeleteFailure) -> PreDeleteReview {
        let run = BackupRun(.init())
        do {
            return try withImportLocks(run) { _ in
                guard let plan = try? deletion(id, deleteFolder: deleteFolder).plan else { throw Refusal.identity }
                let review = try deletionReview(plan, selection: vault, output: output, run: run).0
                let saved = try remember(review.expected, at: layout.state.appending(path: ".delete-plan-\(id).json"))
                return PreDeleteReview(expected: saved, manifestMembers: review.manifestMembers,
                                       neededBytes: review.neededBytes, freeBytes: review.freeBytes,
                                       fileCount: review.fileCount, fileBytes: review.fileBytes)
            }
        } catch { throw PreDeleteFailure(error, run: run) }
    }

    package func deleteSiteWithBackup(_ review: PreDeleteReview, context: BackupContext = .init()) throws(PreDeleteFailure) -> PreDeleteResult {
        let target = review.expected
        return try protectedDeletion(id: review.plan.id, deleteFolder: review.plan.conditions?.deleteFolder == true,
            vault: .init(location: target.vault, allowShared: target.shared, marker: target.marker),
            output: target.output, token: review.token, expected: target, context: context)
    }

    package func deleteSiteWithBackup(id: String, deleteFolder: Bool, planToken: UUID, vault: BackupVaultSelection,
                                      output: URL?) throws(PreDeleteFailure) -> PreDeleteResult {
        try protectedDeletion(id: id, deleteFolder: deleteFolder, vault: vault, output: output,
                              token: planToken, expected: nil, context: .init())
    }

    private func protectedDeletion(id: String, deleteFolder: Bool, vault selection: BackupVaultSelection, output: URL?,
                                   token: UUID?, expected: ProtectedPlan?, context: BackupContext) throws(PreDeleteFailure) -> PreDeleteResult {
        let run = BackupRun(context)
        do {
            return try withImportLocks(run) { settings in
                guard try deletionRecords().isEmpty else { throw Refusal.resume }
                guard let plan = try? deletion(id, deleteFolder: deleteFolder).plan else { throw Refusal.identity }
                let (review, current, source) = try deletionReview(plan, selection: selection, output: output, run: run)
                let target = review.expected
                guard current == settings, expected == nil || target == expected else { throw Refusal.changed }
                if let token {
                    do { try consume(target, token: token, at: layout.state.appending(path: ".delete-plan-\(id).json")) }
                    catch { throw Refusal.changed }
                } else if expected == nil { throw Refusal.identity }
                cleanComparisonFiles(includingDirectories: false)
                try requireDeletionServicesReady(source.site)
                try reconcileFullBackupWork(settings)
                guard try FolderIdentity(target.vault.deletingLastPathComponent()) == target.parent else { throw Refusal.vault }
                let vault = try BackupVault(stack: self, settings: settings, location: target.vault,
                    allowShared: target.shared, mode: target.marker == nil ? .createNew : .openExisting)
                let directory = try FolderIdentity(vault.folder)
                guard target.directory == nil || directory == target.directory else { throw Refusal.vault }
                return try withLocalLock(at: vault.folder.appending(path: ".lock"), deadline: .now) {
                    try vault.recheck(target.marker)
                    try vault.cleanReservations()
                    return try withBackupMaintenance(source.site, settings: settings, run: run, begin: {
                        guard try deletion(id, deleteFolder: deleteFolder).plan == plan else { throw Refusal.changed }
                    }) {
                        try withBackupDatabase(source.site, settings: settings, normal: true, run: run) { db in
                            try captureAndDelete(target, manifestMembers: review.manifestMembers, source: source, settings: settings, db: db,
                                                 vault: vault, directory: directory, run: run)
                        }
                    }
                }
            }
        } catch {
            if let deleted = run.committed.deleted {
                let warning = coreText("preDelete.cleanup")
                return PreDeleteResult(backup: deleted.backup, output: deleted.output, reused: deleted.reused,
                    notice: [deleted.notice, warning].compactMap { $0 }.joined(separator: "\n"))
            }
            throw PreDeleteFailure(error, run: run)
        }
    }

    private func deletionProof(_ saved: PreDeleteBackup) throws -> DeleteJournal {
        let file = layout.state.appending(path: ".pre-delete-\(saved.receipt.site).json")
        let proof = try decodeUniqueRecord(DeleteJournal.self, from: file)
        guard proof.receipt == saved.receipt else { throw CreationMismatch() }
        return proof
    }

    func checkDeletionInventory(_ saved: PreDeleteBackup, folder: URL, resuming: Bool) throws {
        let proof = try deletionProof(saved)
        guard let inventory = try? DeleteInventory(folder),
              inventory.digest == proof.facts.files || (resuming && inventory.resumeDigest == proof.facts.members) else {
            throw LocalWebError(StoredMessage("deletionRecovery.site-folder-changed"))
        }
    }

    func verifyDeletionDump(_ dump: URL, schema: String, db: Database, saved: PreDeleteBackup) throws {
        let proof = try deletionProof(saved)
        let header = try SiteBackupArchive.supportedManifest(saved.location)
        guard header.digest == saved.receipt.manifestSHA256, let metadata = header.manifest.database,
              metadata.schema == schema, let expected = proof.database,
              try dumpFingerprint(dump, administrative: metadata, hasViews: db.serverValue(
                "SELECT EXISTS(SELECT 1 FROM information_schema.VIEWS WHERE TABLE_SCHEMA='\(schema)')") == "1") == expected else {
            throw LocalWebError(StoredMessage("deletionRecovery.database-changed", schema))
        }
    }

    func finishPreDelete(_ receipt: BackupReceipt) {
        let journal = layout.state.appending(path: ".pre-delete-\(receipt.site).json")
        if (try? decodeUniqueRecord(DeleteJournal.self, from: journal))?.receipt == receipt {
            try? removeIfPresent(journal)
        }
    }

    private func captureAndDelete(_ target: ProtectedPlan, manifestMembers: String, source: BackupSiteReview, settings: Settings, db: Database?,
                                  vault: BackupVault, directory: FolderIdentity, run: BackupRun) throws -> PreDeleteResult {
        let site = source.site
        let journal = layout.state.appending(path: ".pre-delete-\(site.id).json")
        func checkVault() throws {
            guard (try? FolderIdentity(vault.folder)) == directory,
                  (try? vault.recheck(target.marker)) != nil else { throw Refusal.vault }
        }
        func checkFacts() throws {
            let progress = run.progress.cancellable ? run : nil
            guard try deleteFacts(target.plan, settings: settings, source: source, run: progress).0 == target.facts else {
                throw Refusal.changed
            }
        }
        func currentDatabase() throws -> String? {
            guard let db, let schema = site.database else { return nil }
            try requireNoAdminForDelete()
            try db.requireBackupDatabaseQuiet(schema)
            let temporary = layout.staging.appending(path: "\(UUID()).sql")
            guard entryIsMissing(temporary) else { throw Refusal.dump }
            defer { try? removeIfPresent(temporary) }
            try db.dumpForSave(site, to: temporary, live: false, fullBackup: true, cancelled: run.context.cancelled)
            #if DEBUG
            try run.context.preDeleteCheckpoint?("comparison")
            #endif
            try run.checkCancellation()
            let hash = try dumpFingerprint(temporary, run: run)
            try run.checkCancellation()
            try db.requireBackupDatabaseQuiet(schema)
            return hash
        }
        func reusable() throws -> (SiteBackupRecord, String?)? {
            guard let saved = try? decodeUniqueRecord(DeleteJournal.self, from: journal),
                  saved.facts == target.facts, saved.receipt.vault == vault.identity,
                  let row = try? vault.requireSupported(saved.receipt.generation),
                  row.site == site.id, row.creationId == site.creationId, row.pinned, row.purpose == "pre-delete",
                  saved.receipt == BackupReceipt(row, in: vault),
                  let copy = try? vault.read(row.generation, run: run, readOnly: true),
                  try SiteBackupArchive.digest(backupJSON(copy.members.filter { $0.path != "database.sql" })) == manifestMembers,
                  try currentDatabase() == saved.database else { return nil }
            return (row, saved.database)
        }
        try checkVault()
        let prior = try reusable()
        let row: SiteBackupRecord
        var database: String?
        if let prior {
            (row, database) = prior
            run.published(row, in: vault)
        } else {
            row = try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "pre-delete",
                                    run: run, capture: source, beforePublish: { record, sql in
                try checkFacts()
                try checkVault()
                database = try sql.map { try dumpFingerprint($0) }
                let entry = DeleteJournal(facts: target.facts, receipt: BackupReceipt(record, in: vault), database: database)
                try writePrivateFile(backupJSON(entry), to: journal)
                #if DEBUG
                try run.context.preDeleteCheckpoint?("before-publish")
                #endif
            })
        }
        let receipt = BackupReceipt(row, in: vault)
        run.expected = receipt
        run.begin(.reading)
        #if DEBUG
        try run.context.preDeleteCheckpoint?("published")
        #endif
        try checkVault()
        let pin = try VaultGenerationPin(receipt, vault: vault)
        let manifest = try vault.read(row.generation, run: run, readOnly: true)
        guard manifest.purpose == "pre-delete", manifest.creationId == target.facts.creation,
              try SiteBackupArchive.digest(backupJSON(manifest.members.filter { $0.path != "database.sql" })) == manifestMembers,
              try vault.requireSupported(row.generation).pinned else { throw Refusal.verification }
        try pin.check(vault)
        let backup = PreDeleteBackup(receipt: receipt, bytes: pin.file.stamp.size)
        var notices = vault.shared ? [coreText("siteBackup.shared-vault")] : []
        if let output = target.output {
            guard try FolderIdentity(output.deletingLastPathComponent()) == target.outputParent else { throw Refusal.export }
            let export = try exportLocked(row.generation, to: output, vault: vault, settings: settings, run: run)
            run.committed.exportNotice = export.notice
            if let notice = export.notice { notices.append(notice) }
        }
        #if DEBUG
        try run.context.preDeleteCheckpoint?("verified")
        #endif
        run.begin(.preflight, cancellable: true)
        try run.checkCancellation()
        let notice = try deleteSiteLocked(id: site.id, deleteFolder: target.plan.conditions?.deleteFolder == true,
            confirmedPlan: target.plan, planToken: nil, fullBackup: backup, pin: pin, validate: {
                try run.checkCancellation()
                guard try currentDatabase() == database else { throw Refusal.changed }
                try run.checkCancellation()
                try checkFacts()
                try run.checkCancellation()
                if let schema = site.database { try db?.requireBackupDatabaseQuiet(schema) }
                try checkVault()
                try pin.check(vault)
                guard try vault.requireSupported(row.generation).pinned else { throw Refusal.verification }
                try requireNoAdminForDelete()
                guard try fileDigest(settings.sites).sha256 == target.facts.registration else { throw Refusal.changed }
                guard run.context.finishCancellation?() ?? !run.context.cancelled() else { throw CancellationError() }
                run.begin(.deletingSite)
            }, trash: { folder in
                var trashed: NSURL?
                try fs.trashItem(at: folder, resultingItemURL: &trashed)
                return trashed as URL?
            })
        if let notice { notices.append(notice) }
        let result = PreDeleteResult(backup: backup, output: run.committed.output, reused: prior != nil,
                               notice: notices.isEmpty ? nil : notices.joined(separator: "\n"))
        run.committed.deleted = result
        return result
    }
}
