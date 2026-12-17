import Darwin
import Foundation

public struct SiteBackupResult: Codable {
    public var generations: [SiteBackupRecord] = []
    public var registry: String?
    public var site: String?
    public var name: String?
    public var creationId: UUID?
    public var vault: String?
    public var archivePath: String?
    public var beforeGeneration: UUID?
    public var fileName: String?
    public var destination: String?
    public var php: String?
    public var mariaDBVersion: String?
    public var schema: String?
    public var url: String?
    public var dryRun: Bool?
    public var conflicts: [String]?
    public var notice: String?

    mutating func addNotes(_ notes: [String]) {
        if !notes.isEmpty { notice = ([notice].compactMap { $0 } + notes).joined(separator: "\n") }
    }

    mutating func describeNetwork(_ network: BackupMultisite?) {
        if network?.mode == .subdomain { addNotes([coreText("siteBackup.subdomain-children")]) }
    }
}

private struct FullBackupFailure: Encodable {
    let operation: String
    let site: String
    let reason: String
    let time: String
}

func exportContents(database: Bool, wordpress: Bool) -> String {
    (["files"] + (database ? ["database"] : []) + (wordpress ? ["keys"] : []))
        .map { coreText("siteBackup.contains." + $0) }.joined(separator: Localization.listSeparator)
}

extension LocalStack {
    public func siteBackup(action: String, site id: String? = nil, generation: UUID? = nil,
                           vault location: URL? = nil, allowSharedVault: Bool = false, file: URL? = nil,
                           path: String? = nil, schema: String? = nil, confirm: Bool = false,
                           confirmSharedFiles: Bool = false, recovery: String? = nil,
                           retryCommand: String = "localweb") throws -> SiteBackupResult {
        try executeBackup(action: action, site: id, generation: generation, vault: location,
                          allowSharedVault: allowSharedVault, file: file, path: path, schema: schema, confirm: confirm,
                          confirmSharedFiles: confirmSharedFiles, recovery: recovery, retryCommand: retryCommand)
    }

    func executeBackup(action: String, site id: String? = nil, generation: UUID? = nil,
                       vault location: URL? = nil, allowSharedVault: Bool = false, file: URL? = nil,
                       path: String? = nil, schema: String? = nil, confirm: Bool = false,
                       confirmSharedFiles: Bool = false, recovery: String? = nil,
                       retryCommand: String = "localweb", run: BackupRun? = nil, marker: UUID? = nil) throws -> SiteBackupResult {
        let deadline: ContinuousClock.Instant? = run == nil ? nil : .now
        run?.begin(.locking)
        var captured = try withDatabaseAdminLock(deadline: deadline) {
            try locked(deadline: deadline) {
                run?.begin(.preflight)
                let settings = try settings()
                if let file, action != "export", action != "create", BackupVault.overlapsLegacyStorage(
                    file.standardizedFileURL, layout: layout, settings: settings
                ) { throw backupError("legacy-generation") }
                if ["verify", "check"].contains(action), let file {
                    let input = file.standardizedFileURL
                    let before = run == nil ? nil : try? BackupFileIdentity(input)
                    let (m, digest) = try SiteBackupArchive.read(input, run: run, cancellable: run != nil)
                    if let run {
                        guard let before, try BackupFileIdentity(input) == before else { throw ImportReviewChanged() }
                        run.verified = VerifiedBackupFile(m, digest: digest, file: input, identity: before)
                    }
                    return SiteBackupResult()
                }
                if action == "import", let file {
                    return try importFullBackup(file, settings: settings, id: id, path: path, schema: schema, confirm: confirm)
                }
                if action != "list", let id {
                    let registry = try SiteRegistry(settings)
                    try registry.requireSupportedID(id)
                    if action == "restore", let site = registry.sites.first(where: { $0.id == id }) {
                        if recovery == nil { try requireRestoreDestination(site, settings: settings, registry: registry) }
                        else { try requireRestoreRegistration(site, registry: registry) }
                    }
                    if action == "restore", !registry.sites.contains(where: { $0.id == id }) {
                        try SiteRegistry.requireNoLegacyData(id, in: settings, layout: layout)
                    }
                }
                if let run, let preview = run.duplicatePreview, let origin = preview.origin {
                    try origin.check(self, settings: settings)
                    let current = try duplicatePreview(origin.site.id, target: preview.target, settings: settings)
                    guard current.origin == origin, current.refusals.isEmpty, current.notices == preview.notices else {
                        throw ImportReviewChanged()
                    }
                    run.job = try DuplicateJob(self, settings: settings, run: run)
                }
                let creatingVault = run != nil && action == "createVault"
                if creatingVault && marker != nil { throw backupError("identity") }
                let mode: BackupVault.Mode = run == nil ? .automatic : (creatingVault ? .createNew : .openExisting)
                let vault = try BackupVault(stack: self, settings: settings, location: run?.job?.vault.folder ?? location,
                                            allowShared: allowSharedVault, mode: mode)
                run?.begin(.locking)
                return try withLocalLock(at: vault.folder.appending(path: ".lock"), deadline: deadline,
                                         existingOnly: run?.job != nil) {
                    run?.begin(.preflight)
                    if let run {
                        try vault.recheck(marker)
                        try run.job?.check(vault)
                        run.vault = vault.identity
                        if creatingVault { return SiteBackupResult() }
                        if let expected = run.expected, expected.vault != vault.identity { throw backupError("identity") }
                        if let review = run.recovery {
                            try validateRecovery(review, choice: recovery, settings: settings, vault: vault, run: run)
                        }
                    }
                    if let generation, action != "list" {
                        let row = try vault.requireSupported(generation)
                        if let expected = run?.expected, expected != BackupReceipt(row, in: vault) { throw backupError("identity") }
                    }
                    run?.begin(.reconcile)
                    try reconcileFullBackupWork(settings)
                    if run?.job == nil { try vault.cleanReservations() }
                    run?.begin(.preflight)
                    var result = SiteBackupResult()
                    if vault.shared { result.notice = coreText("siteBackup.shared-vault") }
                    switch action {
                    case "list":
                        result.vault = vault.folder.path
                        result.generations = try vault.list(run: run).filter { id == nil || $0.site == id }
                        if let run {
                            run.rows = result.generations.map {
                                var row = vault.summary($0)
                                row.originalURL = run.originalURLs[$0.generation]
                                row.name = run.siteNames[$0.generation]
                                return row
                            }
                        }
                        if result.generations.contains(where: { $0.verification == "unsupported" }) {
                            result.addNotes([coreText("siteBackup.legacy-generation-label"), coreText("siteBackup.legacy-generation")])
                        }
                    case "create", "restore":
                        guard let id, let site = try SiteRegistry(settings).sites.first(where: { $0.id == id }) else {
                            throw backupError("site", id ?? "")
                        }
                        if let reviewed = run?.reviewedSite, reviewed.site != site { throw backupError("identity", id) }
                        if action == "create", let file {
                            _ = try exportDestination(file, vault: vault, settings: settings)
                        }
                        result.site = id
                        try recordingFullBackupFailure(operation: action, site: id, run: run) {
                            if action == "restore", !confirmSharedFiles { throw backupError("shared-files", site.path) }
                            let source = try action == "create" ? BackupSiteReview(site: site, settings: settings) : nil
                            if let source, let reviewed = run?.reviewedSite, source != reviewed { throw CreationMismatch() }
                            try backupGuards(site, settings: settings, recovering: recovery != nil, capture: source)
                            // Even a checked journal must pass ownership and work cleanup before readmission.
                            var mayAdmit = recovery == nil
                            var checked: BackupRecoveryReview?
                            func ready() -> Bool {
                                guard mayAdmit else { return false }
                                guard let checked else { return true }
                                return (try? checked.checkCompletion(backupJournal(id), vault: vault, settings: settings)) != nil
                            }
                            var installed: MaintenanceFile?
                            var saved: UUID?
                            let row: SiteBackupRecord
                            do {
                                row = try withBackupMaintenance(site, settings: settings, run: run, mayAdmit: ready,
                                                               installedFile: { installed }, begin: {
                                    if action == "restore" {
                                        checked = try beginBackupRestore(site, settings: settings, vault: vault, id: generation, recovery: recovery, run: run)
                                    }
                                }) {
                                    try withBackupDatabase(site, settings: settings, run: run) { db in
                                        if action == "restore" {
                                            return try restoreFullBackup(site, settings: settings, vault: vault,
                                                                         recovery: recovery, db: db, run: run, checkedReview: checked,
                                                                         installedFile: { installed = $0 },
                                                                         onSwitching: { mayAdmit = false },
                                                                         onVerified: { mayAdmit = true }) { result.beforeGeneration = $0 }
                                        }
                                        let capture = try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "manual",
                                                                        id: run?.job?.generation ?? UUID(), run: run, capture: source,
                                                                        networkInfo: { result.describeNetwork($0) })
                                        saved = capture.generation
                                        return capture
                                    }
                                }
                            } catch {
                                if let saved, run == nil {
                                    throw LocalWebError(.joined([StoredMessage("siteBackup.saved-before-admission", saved.uuidString),
                                                                 StoredMessage(error)], separator: "\n"))
                                }
                                throw error
                            }
                            result.generations = [vault.currentVerification(row)]
                            if let notice = checked?.completion?.notice(in: vault) { result.addNotes([notice]) }
                            if action == "create" {
                                result.vault = vault.folder.path
                                result.archivePath = vault.archive(row.generation).path
                            }
                        }
                    default:
                        guard let generation else { throw backupError("generation") }
                        switch action {
                        case "verify", "check":
                            _ = try vault.read(generation, run: run)
                            result.generations = [try vault.currentVerification(vault.record(generation))]
                        case "export":
                            guard let file else { throw backupError("destination", "") }
                            result = try exportLocked(generation, to: file, vault: vault, settings: settings, run: run)
                        case "pin", "unpin", "delete", "freeze", "unfreeze":
                            run?.begin(action == "delete" ? .deleting : .protection)
                            if ["delete", "unfreeze"].contains(action) { try requireNoBackupRestore(vault.record(generation).site) }
                            if action == "unpin" || action == "delete" {
                                let files = try deletionFiles()
                                guard files.problemMessages.isEmpty else { throw LocalWebError(.joined(files.problemMessages, separator: "\n")) }
                                if let owner = files.entries.first(where: {
                                    guard let receipt = $0.record.fullBackup?.receipt else { return false }
                                    return receipt.generation == generation &&
                                        (receipt.vault.marker == vault.marker || receipt.vault.folder.path == vault.folder.path)
                                }) {
                                    throw LocalWebError(StoredMessage("preDelete.inUse", owner.record.siteID))
                                }
                            }
                            result.generations = [try vault.change(generation, action: action, run: run)]
                        default: throw backupError("invalid")
                        }
                        if action != "delete" && action != "export" { run?.rows = result.generations.map(vault.summary) }
                    }
                    return result
                }
            }
        }

        // Maintenance and all three locks have ended. Export rechecks the vault and destination.
        guard action == "create", let file, let row = captured.generations.first else { return captured }
        #if DEBUG
        backupCheckpoint?("before-export")
        #endif
        do {
            run?.expected = run?.committed.captured
            let exported = try executeBackup(action: "export", generation: row.generation, vault: location,
                                             allowSharedVault: allowSharedVault, file: file, run: run, marker: marker)
            captured.destination = exported.destination
            captured.fileName = exported.fileName
            if let notice = exported.notice { captured.addNotes([notice]) }
            return captured
        } catch {
            if run != nil { throw error }
            func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            var retry = "\(retryCommand) site-backup export --generation \(row.generation.uuidString) --output " + quoted(file.path)
            if let location { retry += " --vault " + quoted(location.path) }
            if allowSharedVault { retry += " --allow-shared-vault" }
            throw LocalWebError(StoredMessage("siteBackup.export-failed", row.generation.uuidString, error.localizedDescription, retry))
        }
    }

    func exportLocked(_ generation: UUID, to file: URL, vault: BackupVault, settings: Settings,
                      run: BackupRun?) throws -> SiteBackupResult {
        var result = SiteBackupResult()
        let output = try exportDestination(file, vault: vault, settings: settings)
        let tmp = output.deletingLastPathComponent().appending(path: ".export-" + UUID().uuidString)
        let manifest = try vault.read(generation, run: run)
        var temporary = BackupExportTemporary(url: tmp)
        defer { temporary.cleanup(run) }
        try SiteBackupArchive.copy(vault.archive(generation), to: tmp, run: run) { handle in
            temporary.handle = handle
            run?.cleanup.temporaryFile = .pending
        }
        let (_, digest) = try SiteBackupArchive.read(tmp, run: run)
        let row = try vault.record(generation)
        guard digest == row.manifestSHA256 else { throw backupError("invalid") }
        if let expected = run?.expected {
            try vault.recheck(expected.vault.marker)
            guard BackupReceipt(row, in: vault) == expected else { throw backupError("identity") }
        }
        run?.begin(.placing)
        guard temporary.matches else { throw backupError("changed", tmp.path) }
        guard renamex_np(tmp.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
            throw backupOutputError(errno, output)
        }
        temporary.placed = true
        run?.committed.output = output
        result.site = row.site
        result.vault = vault.folder.path
        result.archivePath = vault.archive(generation).path
        result.fileName = output.lastPathComponent
        result.generations = [vault.currentVerification(row)]
        result.destination = output.path
        let knownSync = exportIsShared(output, settings: settings)
        // The CLI retains its original notice. Do not forward arbitrary manifest strings to the UI.
        let contents = run == nil ? manifest.secretTypes.joined(separator: ", ")
            : exportContents(database: manifest.hasDatabase, wordpress: manifest.kind == .wordpress)
        result.notice = coreText(knownSync ? "siteBackup.export-shared" : "siteBackup.export", contents)
        return result
    }

    func exportIsShared(_ output: URL, settings: Settings) -> Bool {
        let path = canonical(output)
        return SiteBackupArchive.noFollowPath(path).hasPrefix(SiteBackupArchive.noFollowPath(settings.sharedRoot) + "/")
            || (try? checkLocalEnvironmentPath(path)) == nil
    }

    func exportDestination(_ file: URL, vault: BackupVault, settings: Settings) throws -> URL {
        try exportDestination(file, vaultFolder: vault.folder, settings: settings)
    }

    func exportDestination(_ file: URL, vaultFolder: URL, settings: Settings) throws -> URL {
        let output = file.standardizedFileURL
        var info = stat()
        if lstat(output.path, &info) == 0 {
            throw backupError(info.st_mode & S_IFMT == S_IFDIR ? "output-directory" : "output-exists", output.path)
        }
        guard errno == ENOENT else { throw backupOutputError(errno, output) }
        guard !file.hasDirectoryPath else { throw backupError("output-directory", output.path) }
        let protected = [vaultFolder, settings.htdocs, settings.dumps, settings.sharedRoot.appending(path: "config"), layout.root]
        guard !protected.contains(where: { BackupVault.overlaps($0, output) }) else {
            throw backupError("output-protected", output.path)
        }
        let parent = output.deletingLastPathComponent()
        let fd = open(SiteBackupArchive.noFollowPath(parent), O_EVTONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw backupOutputError(errno, output) }
        close(fd)
        return output
    }

    // Keep the failed observation even if rollback or candidate cleanup adds a second error.
    private func recordingFullBackupFailure<T>(operation: String, site: String, run: BackupRun?, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch {
            run?.remember(error)
            let reason: String
            if let run {
                let failure = run.failure(error)
                reason = failure.kind.rawValue + " / " + failure.phase.rawValue
            } else {
                reason = redacted(error.localizedDescription)
            }
            let failure = FullBackupFailure(operation: operation, site: site, reason: reason,
                                            time: ISO8601DateFormatter().string(from: Date()))
            try writePrivateFile(backupJSON(failure), to: layout.state.appending(path: ".full-backup-last-failure-" + site + ".json"))
            throw LocalWebError(reason)
        }
    }

    func importFullBackup(_ file: URL, settings: Settings, id: String?, path: String?, schema: String?,
                          confirm: Bool, transaction: BackupImportTransaction? = nil) throws -> SiteBackupResult {
        let manifest = try SiteBackupArchive.supportedManifest(file.standardizedFileURL).manifest
        let target = id ?? manifest.siteID
        try SiteRegistry.checked(settings).requireSupportedID(target)
        try SiteRegistry.requireNoLegacyData(target, in: settings, layout: layout)
        let proposed = manifest.site(id: target, path: path ?? manifest.path, creation: nil,
                                     schema: schema ?? manifest.database?.schema, target: transaction?.review.target)
        try proposed.validate(in: settings)
        try requireImportVolume(settings.htdocs.appending(path: proposed.path))
        let work = try backupWork()
        let originalWork = transaction == nil ? nil : try? FolderIdentity(work)
        let result = Result {
            guard transaction == nil || originalWork != nil else { throw ImportReviewChanged() }
            return try importFullBackup(file, work: work, settings: settings, id: id, path: path, schema: schema,
                                 confirm: confirm, transaction: transaction)
        }
        if case .failure(let error) = result { transaction?.run.remember(error) }
        return try result.finishing {
            do {
                if let transaction {
                    #if DEBUG
                    try transaction.run.context.beforeImportCleanup?()
                    #endif
                    let mark = try decodeUniqueRecord(BackupVault.Reservation.self, from: work.appending(path: ".full-work"))
                    guard mark.purpose == "site-work", mark.directory == originalWork, mark.directory == (try FolderIdentity(work)),
                          work.lastPathComponent == "full-" + mark.vault.uuidString else { throw ImportReviewChanged() }
                }
                try removeIfPresent(work)
            } catch {
                transaction?.run.cleanup.keep(work, error)
                throw error
            }
        }
    }

    private func importFullBackup(_ file: URL, work: URL, settings: Settings, id: String?, path: String?, schema: String?,
                                  confirm: Bool, transaction: BackupImportTransaction?) throws -> SiteBackupResult {
        let run = transaction?.run
        let content = work.appending(path: "content")
        try directory(content, privateAccess: true)
        let (manifest, digest) = try SiteBackupArchive.read(file.standardizedFileURL, into: content, run: run,
                                                            cancellable: !confirm && run != nil,
                                                            phase: transaction?.review.file.pin == nil ? .reading : .unpacking)
        try transaction?.review.check(self, digest: digest)
        run?.begin(.preflight, cancellable: !confirm)
        try run?.checkCancellation()
        let newID = id ?? manifest.siteID
        try SiteRegistry.requireNoLegacyData(newID, in: settings, layout: layout)
        try reconcileFullBackupWork(settings, keeping: work)
        let site = manifest.site(id: newID, path: path ?? manifest.path, creation: UUID(), schema: schema ?? manifest.database?.schema,
                                 target: transaction?.review.target)
        guard (site.database != nil) == manifest.hasDatabase else { throw backupError("unsupported", newID) }
        try manifest.multisite?.requireDestination(port: settings.sitePort, path: site.path)
        try site.validate(in: settings)
        let registry = try SiteRegistry.checked(settings)
        let registryDigest = transaction?.review.registryDigest ?? registry.digest
        guard registry.digest == registryDigest else { throw ImportReviewChanged() }
        try registry.requireSupportedID(newID)
        let existing = registry.sites
        let parent = settings.htdocs.appending(path: site.path).deletingLastPathComponent()
        let destination = settings.htdocs.appending(path: site.path)
        let staged = content.appending(path: "site")
        let singleFile = manifest.members.first?.kind == .file
        guard !singleFile || (site.kind == .php && !site.path.contains("/") && site.path.hasSuffix(".php")) else {
            throw backupError("file", site.path)
        }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let url = "http://localhost:\(settings.sitePort)/" + site.path
        var result = SiteBackupResult()
        result.registry = settings.sites.path
        result.destination = destination.path
        result.url = manifest.multisite?.networkURL ?? url
        result.php = site.php
        result.mariaDBVersion = manifest.database?.version
        result.schema = site.database
        result.dryRun = !confirm
        result.notice = coreText(confirm ? "siteBackup.imported" : "siteBackup.import-plan", site.id)
        result.describeNetwork(manifest.multisite)
        var conflicts: [String] = []
        let duplicating = transaction?.review.session != nil
        if let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: Set([site.database].compactMap { $0 }),
                                                                 duplicating: duplicating) {
            conflicts.append(blocker.guidance)
        }
        if existing.contains(where: { $0.id == site.id }) { conflicts.append(coreText("siteRegistry.duplicate-site-id", site.id)) }
        for peer in existing {
            if BackupVault.overlaps(settings.htdocs.appending(path: peer.path), destination) {
                conflicts.append(coreText("model.site-path-overlaps-another-site", site.id, site.path, peer.id))
            }
            if let schema = site.database, peer.database == schema {
                conflicts.append(coreText("model.duplicate-database-name", site.id))
            }
        }
        for occupied in [destination, store.folder, store.stateFile, siteConfig(site.id, layout: layout)] where !entryIsMissing(occupied) {
            conflicts.append(backupError("destination", occupied.path).localizedDescription)
        }
        if let php = site.php, installations(settings)[php] == nil { conflicts.append(backupError("php", php).localizedDescription) }
        if !conflicts.isEmpty {
            if confirm { throw LocalWebError(conflicts.joined(separator: "\n")) }
            result.conflicts = conflicts
            return result
        }
        _ = try checkedSites(existing + [site], in: settings)
        try backupGuards(site, settings: settings)
        try requireRealDirectory(parent)
        let originalParent = try FolderIdentity(parent)
        guard !(try databaseSaveRegistrations()).values.contains(where: { $0.hasPrefix(newID + ":") }),
              try entryIsMissing(layout.account) || decode(Accounts.self, from: layout.account).sites[newID] == nil
        else { throw backupError("destination", destination.path) }
        try requireNoDeletion(site)
        var expectedMembers = manifest.members.filter { $0.path != "database.sql" }
        if site.kind == .php, let transaction, phpNeedsReview(staged, schema: manifest.database?.schema) {
            transaction.notices.append(.phpConnection)
        }
        if site.kind == .wordpress {
            transaction?.notices.append(.wordpress)
            if manifest.multisite == nil {
                let original = manifest.site(id: manifest.siteID, path: manifest.path, creation: manifest.creationId,
                                             schema: manifest.database?.schema, target: transaction?.review.target)
                do {
                    let rewrite = try wordpressMove(original, folder: staged, settings: settings,
                                                    destination: destination, path: site.path)
                    expectedMembers = try BackupImportTransaction.stagedMembers(expectedMembers, at: staged, rewrite: rewrite)
                    if rewrite != nil { transaction?.notices.append(.rewrite) }
                } catch let issue as BackupImportConflict {
                    if let transaction { try transaction.block([issue], confirm: confirm) }
                    else if confirm { throw LocalWebError(issue.message) }
                    else { result.conflicts = [issue.message] }
                    return result
                }
            }
        }
        let wordpress = try backupWordPressConfiguration(site, folder: staged, settings: settings, placingAt: destination)
        guard wordpress?.mode == manifest.multisite?.mode else { throw backupError("network-config", site.id) }
        let apache = owned(try verifiedStopRecord("apache"))
        if apache != nil, try publicationState().currentMode != .site { throw backupError("htdocs") }
        try run?.checkCancellation()
        try transaction?.review.check(self, digest: digest)
        run?.begin(.preflight)
        let sql = content.appending(path: "database.sql")
        if let meta = manifest.database {
            run?.begin(.testRestore)
            try checkDumpTrailer(sql)
            let source = manifest.site(id: manifest.siteID, path: manifest.path, creation: manifest.creationId, schema: meta.schema)
            let verifier = Database(settings: settings, layout: layout)
            let archivedWP = try backupWordPressConfiguration(source, folder: staged, settings: settings, placingAt: destination)
            var usesSourceAccount = false
            try verifier.verifyRestoreCandidate(source, sql: sql, expected: meta) { candidate in
                guard try archivedWP?.networkMetadata(in: candidate) == manifest.multisite else { throw backupError("network-config", site.id) }
                if site.database != source.database {
                    let objects = [("VIEWS", "TABLE_SCHEMA"), ("TRIGGERS", "TRIGGER_SCHEMA"),
                                   ("ROUTINES", "ROUTINE_SCHEMA"), ("EVENTS", "EVENT_SCHEMA")]
                    let checks = objects.map { table, owner in
                        "EXISTS(SELECT 1 FROM information_schema.\(table) WHERE \(owner)='\(meta.schema)' AND BINARY DEFINER='\(meta.schema)@localhost')"
                    }
                    usesSourceAccount = try candidate.serverValue("SELECT " + checks.joined(separator: " OR ")) == "1"
                }
            }
            if site.database != source.database {
                // Keep object definers unchanged. Prove this exact schema/user can
                // reload the dump before creating anything in the destination database.
                do {
                    #if DEBUG
                    try run?.context.beforeRenamedVerification?()
                    #endif
                    try verifier.verifyRestoreCandidate(site, sql: sql, expected: meta)
                } catch where usesSourceAccount && Database.isRestorePrivilegeError(error) {
                    throw LocalWebError(StoredMessage("siteBackup.import-definer", meta.schema))
                }
            }
        }
        if !confirm, !entryIsMissing(layout.data), entryIsMissing(layout.data.appending(path: "mysql")) {
            guard try fs.contentsOfDirectory(atPath: layout.data.path).isEmpty else { throw backupError("database", newID) }
            return result
        }
        try transaction?.review.check(self, digest: digest)
        try withBackupDatabase(site, settings: settings, creating: true, run: run) { db in
            if let db, let schema = site.database, let meta = manifest.database {
                do { try db.requireResolutionDestination(schema) }
                catch StartBlocker.sharedDatabase {
                    guard let transaction else {
                        throw LocalWebError(StoredMessage("database.local-database-or-account-same-name-already", schema))
                    }
                    try transaction.block([.schemaUsed], confirm: confirm)
                    return
                }
                let version = try db.serverValue("SELECT VERSION()")
                guard version.split(separator: ".").prefix(2) == meta.version.split(separator: ".").prefix(2) else {
                    throw backupError("database", schema)
                }
            }
            guard confirm else { return }
            let connection = siteConfig(site.id, layout: layout)
            // Creation is enough to report a leftover. Only a verified write permits removal.
            var connectionCreated = false
            var stateCreated = false
            var connectionWrite: BackupImportWrite?
            var stateWrite: BackupImportWrite?
            var addedPassword: String?
            var claim = Database.ImportClaim()
            var placed = false
            var placedFolder: FolderIdentity?
            var placedFile: BackupFileStamp?
            do {
                if let db, let meta = manifest.database, let schema = site.database {
                    try transaction?.review.check(self, digest: digest)
                    try db.requireResolutionDestination(schema)
                    if transaction?.review.file.pin != nil { run?.begin(.restoringDatabase) }
                    try db.createImportDatabase(site, collation: meta.collation, claim: &claim, addedPassword: &addedPassword)
                    connectionCreated = true
                    #if DEBUG
                    try run?.context.beforeImportProof?(connection)
                    #endif
                    connectionWrite = try BackupImportWrite(connection)
                    guard let addedPassword else { throw ImportReviewChanged() }
                    try db.loadSQL(schema: schema, password: addedPassword, sql: sql)
                    guard try db.backupMetadata(schema).inventory == meta.inventory else { throw backupError("database", schema) }
                }
                run?.begin(.placing)
                try transaction?.review.check(self, digest: digest)
                guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw backupError("volume", destination.path)
                }
                placed = true
                if singleFile { placedFile = try BackupFileStamp(destination) }
                else { placedFolder = try FolderIdentity(destination) }
                guard try SiteBackupArchive.inventory(destination) == expectedMembers else {
                    throw backupError("changed", destination.path)
                }
                if let db, let network = manifest.multisite {
                    guard try wordpress?.networkMetadata(in: db) == network else { throw backupError("network-config", site.id) }
                } else if let db, site.kind == .wordpress {
                    if transaction?.review.file.pin != nil { run?.begin(.updatingWordPress) }
                    let source = try backupWordPress(site, folder: destination)
                    let urls = try wordpressURLs(source, db: db)
                    let cli = try WordPressCLI(settings: settings, layout: layout, site: site, php: site.php.flatMap { installations(settings)[$0]?.cli })
                    let target = MAMPWordPressDatabaseTarget(site: source, layout: layout)
                    try target.verify(cli)
                    try replaceMAMPURLs(cli: cli, target: target, originals: [urls.home, urls.site], url: URL(string: url)!, job: work)
                    let after = try wordpressURLs(source, db: db)
                    guard after.home == url, after.site == url else { throw backupError("wordpress", site.id) }
                    let options = try target.run(cli, arguments: ["eval", "echo get_option('home'), PHP_EOL, get_option('siteurl');"],
                                                 commandName: "eval")
                    guard options.ok, options.text.trimmingCharacters(in: .newlines) == url + "\n" + url else {
                        throw backupError("wordpress", site.id)
                    }
                }
                var registered = site
                if site.kind == .wordpress {
                    registered.createdFolder = true
                    registered.folderIdentity = try FolderIdentity(destination)
                }
                try transaction?.review.check(self, digest: digest)
                if db != nil {
                    guard entryIsMissing(store.stateFile) else { throw CreationMismatch() }
                    let state = GenerationState(unsaved: true, creationId: site.creationId, database: site.database)
                    try writePrivateFile(backupJSON(state), to: store.stateFile, exclusive: true)
                    stateCreated = true
                    #if DEBUG
                    try run?.context.beforeImportProof?(store.stateFile)
                    #endif
                    stateWrite = try BackupImportWrite(store.stateFile)
                }
                var writer = SiteRegistry.Writer()
                writer.checkImport = {
                    guard try FolderIdentity(parent) == (transaction?.review.parent ?? originalParent),
                          singleFile ? try BackupFileStamp(destination) == placedFile : try FolderIdentity(destination) == placedFolder,
                          try SiteBackupArchive.inventory(destination) == expectedMembers,
                          entryIsMissing(store.folder),
                          try BackupImportWrite.matches(connection, connectionWrite),
                          try BackupImportWrite.matches(store.stateFile, stateWrite) else { throw ImportReviewChanged() }
                    try transaction?.review.check(self, digest: digest)
                    if transaction == nil, try SiteRegistry.checked(settings).digest != registryDigest {
                        throw ImportReviewChanged()
                    }
                    if let db, let schema = site.database, let meta = manifest.database {
                        try db.checkImportDatabase(schema, claim: claim, collation: meta.collation)
                    }
                    if let addedPassword {
                        guard try decodeUniqueRecord(Accounts.self, from: layout.account).sites[site.id] == addedPassword else {
                            throw ImportReviewChanged()
                        }
                    }
                }
                #if DEBUG
                writer.beforeSwap = run?.context.beforeImportSwap
                #endif
                try writer.apply(.add(SiteRegistry.registration(for: registered)), id: site.id, in: settings, layout: layout)
                if let creation = registered.creationId, let transaction {
                    transaction.run.committed.imported = BackupCreatedSite(id: site.id, creationId: creation,
                        url: result.url ?? url, notices: transaction.notices)
                }
            } catch {
                run?.remember(error)
                func rollback() throws {
                    // A concurrently registered destination is never ours to remove.
                    let latest = try SiteRegistry.checked(settings)
                    try latest.requireUnusedID(site.id)
                    if latest.unsupportedRegistrationBlocker(for: site, schemas: Set([site.database].compactMap { $0 }),
                                                              duplicating: duplicating && latest.digest == registryDigest) != nil {
                        throw ImportReviewChanged()
                    }
                    guard !latest.sites.contains(where: {
                        (site.database != nil && $0.database == site.database) || importPathOverlaps($0, site, settings: settings)
                    }) else { throw backupError("changed", site.id) }
                    if placed {
                        guard try FolderIdentity(parent) == originalParent,
                              singleFile ? try BackupFileStamp(destination) == placedFile : try FolderIdentity(destination) == placedFolder
                        else { throw ImportReviewChanged() }
                        guard try SiteBackupArchive.inventory(destination) == expectedMembers,
                              renamex_np(destination.path, staged.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("changed", destination.path) }
                        placed = false
                    }
                    if claim.schemaCreated, let schema = site.database, let db, let meta = manifest.database {
                        try db.checkImportDatabase(schema, claim: claim, collation: meta.collation)
                        try db.dropDatabase(schema)
                        claim.schemaCreated = false
                        if claim.userCreated {
                            try db.checkImportAccount(schema, claim: claim)
                            try db.dropAccount(schema)
                            claim.userCreated = false
                        }
                        var retained: Error?
                        func clean(_ body: () throws -> Void) {
                            do { try body() }
                            catch {
                                retained = retained ?? error
                            }
                        }
                        clean {
                            if let addedPassword {
                                try db.forgetCredentials(for: site.id, matching: addedPassword)
                            } else if !entryIsMissing(layout.account),
                                      try decode(Accounts.self, from: layout.account).sites[site.id] != nil {
                                throw CreationMismatch()
                            }
                        }
                        clean { try BackupImportWrite.remove(connection, matching: connectionWrite) }
                        clean { try BackupImportWrite.remove(store.stateFile, matching: stateWrite) }
                        if let retained { throw retained }
                    }
                }
                try rethrowAfterCleanup(error) {
                    do { try rollback() }
                    catch {
                        // A failed rollback can be partial. Report only outstanding resources,
                        // never the values in the connection or credentials files.
                        var remaining = BackupCleanup()
                        func reportFile(_ path: URL) {
                            var info = stat()
                            if lstat(path.path, &info) == 0 { remaining.keep(path, error) }
                            else if errno != ENOENT { remaining.unknownPaths.append(path) }
                        }
                        if placed { reportFile(destination) }
                        if let schema = site.database, let db {
                            if claim.schemaCreated {
                                do { if try db.contains(site) { remaining.retainedDatabase = schema } }
                                catch { remaining.unknownDatabase = schema }
                            }
                            if claim.userCreated {
                                do { if try db.accountExists(schema) { remaining.retainedAccount = schema } }
                                catch { remaining.unknownAccount = schema }
                            }
                            if addedPassword != nil, !entryIsMissing(layout.account) {
                                if let accounts = try? decodeUniqueRecord(Accounts.self, from: layout.account) {
                                    if accounts.sites[site.id] != nil { remaining.keep(layout.account, error) }
                                } else { remaining.unknownPaths.append(layout.account) }
                            }
                            if connectionCreated { reportFile(connection) }
                            if stateCreated { reportFile(store.stateFile) }
                        }
                        run?.cleanup.retainedDatabase = remaining.retainedDatabase
                        run?.cleanup.retainedAccount = remaining.retainedAccount
                        run?.cleanup.unknownDatabase = remaining.unknownDatabase
                        run?.cleanup.unknownAccount = remaining.unknownAccount
                        run?.cleanup.unknownPaths += remaining.unknownPaths
                        for item in remaining.leftovers { run?.cleanup.keep(item.path, error) }
                        let details = remaining.importDetails
                        guard !details.isEmpty else { throw error }
                        throw LocalWebError(StoredMessage("siteBackup.import-retained", details.joined(separator: "\n")))
                    }
                }
            }
        }
        return result
    }
}

// A failed exclusive open never grants ownership of the temporary name.
// Keep a descriptor open so a replacement cannot reuse the original inode.
private struct BackupExportTemporary {
    let url: URL
    var placed = false
    var handle: FileHandle?

    var matches: Bool {
        guard let handle else { return false }
        var original = stat(), current = stat()
        return fstat(handle.fileDescriptor, &original) == 0 && lstat(url.path, &current) == 0 &&
            current.st_dev == original.st_dev && current.st_ino == original.st_ino
    }

    func cleanup(_ run: BackupRun?) {
        guard let handle else { return }
        defer { try? handle.close() }
        if placed || entryIsMissing(url) || (matches && unlink(url.path) == 0) {
            run?.cleanup.temporaryFile = .completed
        } else {
            run?.cleanup.temporaryFile = .failed
            run?.cleanup.retained = url
        }
    }
}
