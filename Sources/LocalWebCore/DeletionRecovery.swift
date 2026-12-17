import Foundation

#if DEBUG
struct DeletionInterruption: Error {}
#endif

enum DeletionStep: String, Codable, CaseIterable {
    case backup, generations, connection, credentials, publication, registration, registrationRemoving, trash, database, account, state, pending, cleanup
}

struct DeletionFolderConflict: MessageError {
    let message: StoredMessage
}

enum WordPressTrashCheck: Codable, Equatable, Sendable {
    case eligible, missing, notDirectory, outsideHtdocs, symbolicLink, changed, unverified
    case overlappingSite(String), overlappingDeletion(String)

    var reason: StoredMessage? {
        switch self {
        case .eligible: nil
        case .missing: StoredMessage("siteLifecycle.wordpress-folder-missing")
        case .notDirectory: StoredMessage("siteLifecycle.wordpress-folder-not-directory")
        case .outsideHtdocs: StoredMessage("siteLifecycle.wordpress-folder-outside-htdocs")
        case .symbolicLink: StoredMessage("siteLifecycle.wordpress-folder-symbolic-link")
        case .changed: StoredMessage("deletionRecovery.site-folder-changed")
        case .unverified: StoredMessage("siteLifecycle.wordpress-folder-unverified")
        case let .overlappingSite(id): StoredMessage("siteLifecycle.wordpress-folder-overlapping-site", id)
        case let .overlappingDeletion(id): StoredMessage("siteLifecycle.wordpress-folder-overlapping-deletion", id)
        }
    }
}

struct DeletionRecord: Codable {
    let transaction: UUID
    var creationId: UUID
    let originalRegistration: Data
    var registration: Data
    let index: Int
    let sharedRoot: URL
    let path: String
    let folderIdentity: FolderIdentity?
    let generationFolder: FolderIdentity?
    var trash: Bool
    // Old journals can only replay an app-owned folder move.
    var wordpressTrashReviewed: Bool?
    let database: String?
    let account: String?
    let stateHash: String?
    let connectionHash: String?
    let pendingName: String?
    let pendingHash: String?
    let siteID: String
    struct References: Codable, Equatable {
        let work: String
        let generations: String
        let backup: String
        let state: String
        let pending: String?
        let connection: String

        init(site: String, suffix: String, pendingName: String?) {
            work = "state/.delete-\(suffix)"
            generations = "deleted-site-generations/\(suffix)"
            backup = "backups/deleted-\(suffix).sql"
            state = "state/\(site).json"
            connection = "config/db-\(site).php"
            pending = pendingName.map { "dumps-staging/\($0)" }
        }
    }

    let references: References
    var detachedGeneration: String?
    var backupHash: String?
    var fullBackup: PreDeleteBackup?
    var retainedFile: BackupFileIdentity?
    // 1.2.0 and 5.3.1 require step. 5.3.2 understands guardedStep for
    // single files and full backups, but cannot preserve pending dumps.
    private var legacyStep: DeletionStep?
    private var guardedStep: DeletionStep?
    private var pendingStep: DeletionStep?
    private var requiresGuard: Bool { database != nil || pendingName != nil || fullBackup != nil || retainedFile != nil }
    private var needsStepMigration = false
    var accountDigest: String?
    var accountRetained: Bool?
    var step: DeletionStep {
        get { pendingStep ?? guardedStep ?? legacyStep ?? .backup }
        set {
            pendingStep = pendingName != nil ? newValue : nil
            guardedStep = pendingName == nil && requiresGuard ? newValue : nil
            legacyStep = requiresGuard ? nil : newValue
        }
    }
    private enum CodingKeys: String, CodingKey {
        case transaction, creationId, originalRegistration, registration, index, sharedRoot, path, folderIdentity
        case generationFolder, trash, wordpressTrashReviewed, database, account, stateHash, connectionHash
        case pendingName, pendingHash, siteID, references, detachedGeneration, backupHash, fullBackup, retainedFile
        case legacyStep = "step", guardedStep, pendingStep, accountDigest, accountRetained, mayReviewAgain, registrationNotStarted
    }

    var mayReviewAgain = false
    // Absent in old journals, whose .registration step straddled the registry write.
    var registrationNotStarted: Bool? = true

    var registrationWriteUncertain: Bool {
        step == .registrationRemoving || (step == .registration && registrationNotStarted != true)
            || (step == .backup && registrationNotStarted != true && !mayReviewAgain)
    }

    // Derive every destination from validated IDs and roots, including during replay.
    var suffix: String { "\(siteID)-\(transaction.uuidString.lowercased())" }
    func file(_ layout: Layout) -> URL { layout.state.appending(path: ".deletion-\(transaction.uuidString).json") }
    func work(_ layout: Layout) -> URL { layout.root.appending(path: references.work) }
    func backup(_ layout: Layout) -> URL { layout.root.appending(path: references.backup) }
    var archive: URL { sharedRoot.appending(path: references.generations) }

    init(site: Site, registration: Data, index: Int, settings: Settings, layout: Layout,
         folderIdentity: FolderIdentity?, trash: Bool, schema: String?, pending: URL?) throws {
        creationId = site.creationId ?? UUID()
        originalRegistration = registration
        transaction = UUID()
        siteID = site.id
        self.registration = registration
        self.index = index
        sharedRoot = settings.sharedRoot
        path = site.path
        self.folderIdentity = folderIdentity
        self.trash = trash
        database = schema
        account = schema
        pendingName = pending?.lastPathComponent
        references = References(site: site.id, suffix: "\(site.id)-\(transaction.uuidString.lowercased())", pendingName: pendingName)
        pendingHash = try pending.map { try fileDigest($0).sha256 }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        generationFolder = entryIsMissing(store.folder) ? nil : try FolderIdentity(store.folder)
        stateHash = try Self.hash(store.stateFile)
        connectionHash = try Self.hash(siteConfig(site.id, layout: layout))
        step = .backup
    }

    // Normalize on decode so even an immediate re-encode cannot reissue an
    // unsafe step key. Remember when replay must durably upgrade the original.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let keys = [CodingKeys.legacyStep, .guardedStep, .pendingStep].filter { fields.contains($0) }
        guard keys.count == 1, let key = keys.first else { throw CreationMismatch() }
        transaction = try fields.decode(UUID.self, forKey: .transaction)
        creationId = try fields.decode(UUID.self, forKey: .creationId)
        originalRegistration = try fields.decode(Data.self, forKey: .originalRegistration)
        registration = try fields.decode(Data.self, forKey: .registration)
        index = try fields.decode(Int.self, forKey: .index)
        sharedRoot = try fields.decode(URL.self, forKey: .sharedRoot)
        path = try fields.decode(String.self, forKey: .path)
        folderIdentity = try fields.decodeIfPresent(FolderIdentity.self, forKey: .folderIdentity)
        generationFolder = try fields.decodeIfPresent(FolderIdentity.self, forKey: .generationFolder)
        trash = try fields.decode(Bool.self, forKey: .trash)
        wordpressTrashReviewed = try fields.decodeIfPresent(Bool.self, forKey: .wordpressTrashReviewed)
        database = try fields.decodeIfPresent(String.self, forKey: .database)
        account = try fields.decodeIfPresent(String.self, forKey: .account)
        stateHash = try fields.decodeIfPresent(String.self, forKey: .stateHash)
        connectionHash = try fields.decodeIfPresent(String.self, forKey: .connectionHash)
        pendingName = try fields.decodeIfPresent(String.self, forKey: .pendingName)
        pendingHash = try fields.decodeIfPresent(String.self, forKey: .pendingHash)
        siteID = try fields.decode(String.self, forKey: .siteID)
        references = try fields.decode(References.self, forKey: .references)
        detachedGeneration = try fields.decodeIfPresent(String.self, forKey: .detachedGeneration)
        backupHash = try fields.decodeIfPresent(String.self, forKey: .backupHash)
        fullBackup = try fields.decodeIfPresent(PreDeleteBackup.self, forKey: .fullBackup)
        retainedFile = try fields.decodeIfPresent(BackupFileIdentity.self, forKey: .retainedFile)
        accountDigest = try fields.decodeIfPresent(String.self, forKey: .accountDigest)
        accountRetained = try fields.decodeIfPresent(Bool.self, forKey: .accountRetained)
        mayReviewAgain = try fields.decode(Bool.self, forKey: .mayReviewAgain)
        registrationNotStarted = try fields.decodeIfPresent(Bool.self, forKey: .registrationNotStarted)
        guard key != .guardedStep || requiresGuard, key != .pendingStep || pendingName != nil else {
            throw CreationMismatch()
        }
        step = try fields.decode(DeletionStep.self, forKey: key)
        needsStepMigration = (key == .legacyStep && requiresGuard) || (key == .guardedStep && pendingName != nil)
    }

    mutating func prepareForReplay(_ layout: Layout, restarting: Bool = false) throws {
        guard needsStepMigration || (restarting && step != .backup) else { return }
        if restarting { step = .backup }
        try LocalWebCore.encode(self, to: file(layout))
        needsStepMigration = false
    }

    func validatedSite(in settings: Settings) throws -> Site {
        let site = try JSONDecoder().decode(Site.self, from: registration)
        try site.validate(in: settings)
        guard settings.sharedRoot.path == sharedRoot.path, siteID == site.id, index >= 0,
              references == References(site: siteID, suffix: suffix, pendingName: pendingName),
              site.path == path, database == nil || database == site.database, account == database,
              site.creationId == creationId || (site.creationId == nil && step == .backup && registration == originalRegistration),
              pendingName.map({ $0.hasSuffix(".sql.gz") && UUID(uuidString: String($0.dropLast(7))) != nil }) ?? true
        else { throw LocalWebError(StoredMessage("deletionRecovery.site-creation-id-path-or-database-name")) }
        if let retainedFile {
            guard folderIdentity == nil, !trash, site.kind == .php,
                  path.hasSuffix(".php"), !path.contains("/"),
                  settings.htdocs.appending(path: path).path == retainedFile.realPath else { throw CreationMismatch() }
        }
        if let fullBackup {
            guard fullBackup.receipt.site == siteID, fullBackup.receipt.creationId == creationId,
                  fullBackup.bytes > 0 else { throw CreationMismatch() }
        }
        return site
    }

    func matchesDeletionTarget(_ url: URL) -> Bool {
        if let retainedFile { return (try? BackupFileIdentity(url)) == retainedFile }
        return folderIdentity.map { (try? FolderIdentity(url)) == $0 } ?? entryIsMissing(url)
    }

    static func hash(_ url: URL) throws -> String? {
        entryIsMissing(url) ? nil : try fileDigest(url).sha256
    }
}

struct RecoveryFiles<Record> {
    var entries: [(file: URL, record: Record)] = []
    var problemMessages: [StoredMessage] = []
    var problems: [String] { problemMessages.map(\.display) }
}

// Decode just the record-bound fields of the existing confirmation file.
// Discard never needs authority over the current registration or vault.
private struct DiscardDeletionPlan: OperationPlan {
    let id: String
    let transaction: UUID
    let journalHash: String
    var token: UUID?
}

public struct ResumeDeletionPlan: OperationPlan, Identifiable, Sendable {
    public let id: String
    public let creationId: UUID
    let transaction: UUID
    let currentRegistration: Data?
    let journalHash: String
    let blockingRegistrations: [Site]
    let registryDigest: String
    var unsupported: StoredMessage?
    package var mayReviewAgain: Bool?
    package var backupPinned: Bool?
    package var fullBackup: PreDeleteBackup?
    public var token: UUID?

    public var blocked: String? {
        if let fullBackup, backupPinned != true {
            return coreText(backupPinned == false ? "preDelete.repin" : "preDelete.reconnect", fullBackup.receipt.vault.folder.path)
        }
        if let unsupported { return unsupported.display }
        guard !blockingRegistrations.isEmpty else { return nil }
        return Self.blockedMessage(id, registrations: blockingRegistrations).display
    }

    fileprivate static func blockedMessage(_ id: String, registrations: [Site]) -> StoredMessage {
        let rows = registrations.map { "\($0.id) (\($0.path), DB: \($0.database ?? "—"))" }
        return StoredMessage("deletionRecovery.registration-write-uncertain", id, rows.joined(separator: Localization.listSeparator))
    }
}

extension LocalStack {
    func recoveryFiles<Record>(prefix: String, read: (URL) throws -> Record) throws -> RecoveryFiles<Record> {
        var result = RecoveryFiles<Record>()
        for name in try fs.contentsOfDirectory(atPath: layout.state.path).sorted()
            where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            let file = layout.state.appending(path: name)
            do { result.entries.append((file, try read(file))) }
            catch { result.problemMessages.append(.localized("deletionRecovery.cannot-read-recovery-record", [.text(file.path), StoredMessage(error)])) }
        }
        return result
    }

    func deletionFiles() throws -> RecoveryFiles<DeletionRecord> {
        let settings = try settings()
        return try recoveryFiles(prefix: ".deletion-") { file in
            let data = try Data(contentsOf: file)
            try requireUniqueJSONKeys(data, topLevelOnly: true)
            let record = try JSONDecoder().decode(DeletionRecord.self, from: data)
            guard record.file(layout).lastPathComponent == file.lastPathComponent else {
                throw LocalWebError(StoredMessage("deletionRecovery.deletion-record-name-does-not-match"))
            }
            _ = try record.validatedSite(in: settings)
            return record
        }
    }

    func deletionRecords() throws -> [DeletionRecord] { try deletionFiles().entries.map(\.record) }

    public func recoveryProblems() throws -> [String] {
        try deletionFiles().problems + restoreFiles().problems
    }

    func requireReadableRecoveryRecords() throws {
        let problems = try deletionFiles().problemMessages + restoreFiles().problemMessages
        guard problems.isEmpty else { throw LocalWebError(.joined(problems, separator: "\n")) }
    }

    public func interruptedDeletions() throws -> [String] {
        try locked { try deletionRecords().map(\.siteID) }
    }

    func requireNoDeletion(_ site: Site, allowing owner: ResolutionJournal? = nil) throws {
        try requireNoResolution(site, allowing: owner)
        try requireNoBackupRestore(site.id)
        let deletions = try deletionFiles()
        let restores = try restoreFiles()
        let problems = deletions.problemMessages + restores.problemMessages
        guard problems.isEmpty else { throw LocalWebError(.joined(problems, separator: "\n")) }
        if let schema = site.database, restores.entries.contains(where: {
            $0.record.site != site.id && $0.record.state.database == schema
        }) { throw CreationMismatch(StoredMessage("deletionRecovery.another-site-s-restore-record-references-same")) }
        guard !deletions.entries.map(\.record).contains(where: {
            $0.siteID == site.id || (site.database != nil && $0.database == site.database)
        }) else { throw LocalWebError(StoredMessage("deletionRecovery.deletion-was-interrupted-choose-finish-deletion-first")) }
    }

    private func deletionRecord(_ id: String) throws -> DeletionRecord {
        let records = try deletionRecords().filter { $0.siteID == id }
        guard records.count == 1, let record = records.first else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-identify-deletion-record", String(describing: id))) }
        return record
    }

    private func resumeTarget(_ id: String) throws -> (DeletionRecord, ResumeDeletionPlan) {
        let record = try deletionRecord(id)
        let settings = try settings()
        try requireNoResolution(record.validatedSite(in: settings))
        let current: SiteRegistry
        do {
            current = try SiteRegistry.checked(settings, allowSharedDatabase: true)
            try current.requireSupportedID(id)
        } catch {
            let plan = try ResumeDeletionPlan(id: id, creationId: record.creationId, transaction: record.transaction,
                                              currentRegistration: nil, journalHash: fileDigest(record.file(layout)).sha256,
                                              blockingRegistrations: [], registryDigest: "",
                                              unsupported: StoredMessage("deletionRecovery.registry-unavailable", id),
                                              fullBackup: record.fullBackup)
            return (record, plan)
        }
        let row = try current.sites.firstIndex { $0.id == id }.map { try current.registration(at: $0) }
        let blockers = try blockingDeletionRegistrations(record, current: current, settings: settings)
        let site = try record.validatedSite(in: settings)
        let unsupported = current.unsupportedRegistrationBlocker(for: site, schemas: Set([site.database].compactMap { $0 }))
        let plan = try ResumeDeletionPlan(id: id, creationId: record.creationId, transaction: record.transaction,
                                          currentRegistration: row, journalHash: fileDigest(record.file(layout)).sha256,
                                          blockingRegistrations: blockers, registryDigest: current.digest,
                                          unsupported: unsupported?.guidanceMessage, fullBackup: record.fullBackup)
        return (record, plan)
    }

    private func blockingDeletionRegistrations(_ record: DeletionRecord, current: SiteRegistry,
                                               settings: Settings) throws -> [Site] {
        guard record.registrationWriteUncertain, !current.sites.isEmpty else { return [] }
        let site = try record.validatedSite(in: settings)
        let sensitive = try deletionVolumeIsCaseSensitive(settings)
        return current.sites.filter {
            $0.id == record.siteID || (site.database != nil && $0.database == site.database)
                || deletionPathsOverlap(record.path, $0.path, caseSensitive: sensitive)
        }
    }

    private func deletionVolumeIsCaseSensitive(_ settings: Settings) throws -> Bool {
        guard let sensitive = try settings.htdocs.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-determine-how-site-folder-compares-file")) }
        return sensitive
    }

    func checkWordPressTrash(_ site: Site, in settings: Settings, sites: [Site],
                             expectedIdentity: FolderIdentity?) throws -> WordPressTrashCheck {
        let htdocs = settings.htdocs.standardizedFileURL
        guard let components = site.folderPathComponents, !site.path.isEmpty else { return .outsideHtdocs }
        let folder = htdocs.appending(path: site.path).standardizedFileURL
        guard folder.path != htdocs.path, inside(folder, htdocs) else { return .outsideHtdocs }

        var location = htdocs.deletingLastPathComponent()
        for component in [htdocs.lastPathComponent] + components.map(String.init) {
            location.append(path: component)
            var info = stat()
            guard lstat(location.path, &info) == 0 else { return errno == ENOENT ? .missing : .notDirectory }
            if info.st_mode & S_IFMT == S_IFLNK { return .symbolicLink }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .notDirectory }
        }
        let resolvedRoot = canonical(htdocs)
        let resolvedFolder = canonical(folder)
        guard resolvedFolder.path != resolvedRoot.path, inside(resolvedFolder, resolvedRoot) else { return .outsideHtdocs }
        guard let expectedIdentity, (try? FolderIdentity(folder)) == expectedIdentity else { return .changed }

        let deletions = try deletionFiles()
        guard deletions.problemMessages.isEmpty else { throw LocalWebError(.joined(deletions.problemMessages, separator: "\n")) }
        let sensitive = try deletionVolumeIsCaseSensitive(settings)
        func overlaps(_ path: String) -> Bool {
            if deletionPathsOverlap(site.path, path, caseSensitive: sensitive) { return true }
            let resolved = canonical(htdocs.appending(path: path))
            return deletionPathsOverlap(resolvedFolder.path, resolved.path, caseSensitive: sensitive)
                || (try? FolderIdentity(resolved)) == expectedIdentity
        }
        if let peer = sites.first(where: { $0.id != site.id && overlaps($0.path) }) {
            return .overlappingSite(peer.id)
        }
        if let peer = deletions.entries.map(\.record).first(where: {
            $0.siteID != site.id && (overlaps($0.path) || $0.folderIdentity == expectedIdentity)
        }) {
            return .overlappingDeletion(peer.siteID)
        }

        let isWordPressFolder = site.ownsFolder(identity: expectedIdentity) || ["wp-config.php", "wp-load.php"].contains { name in
            var info = stat()
            return lstat(folder.appending(path: name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        guard isWordPressFolder else { return .unverified }
        return (try? FolderIdentity(folder)) == expectedIdentity ? .eligible : .changed
    }

    private func withDeletionBackup<T>(_ saved: PreDeleteBackup, settings: Settings,
                                       _ body: (Bool, VaultGenerationPin) throws -> T) throws -> T {
        let receipt = saved.receipt
        let selection = BackupVaultSelection(location: receipt.vault.folder, allowShared: receipt.vault.shared,
                                             marker: receipt.vault.marker)
        var verified = false
        do {
            return try withReadOnlyVault(selection, settings: settings) { vault in
                let pin = try VaultGenerationPin(receipt, vault: vault)
                let row = try vault.requireSupported(receipt.generation)
                guard row.purpose == "pre-delete", pin.file.stamp.size == saved.bytes,
                      try vault.read(receipt.generation, readOnly: true).purpose == "pre-delete" else { throw CreationMismatch() }
                try pin.check(vault)
                verified = true
                return try body(row.pinned, pin)
            }
        } catch where !verified {
            throw LocalWebError(StoredMessage("preDelete.reconnect", receipt.vault.folder.path))
        }
    }

    public func resumeDeletionPlan(id: String) throws -> ResumeDeletionPlan {
        try withDatabaseAdminLock {
            try locked {
                let (record, plan) = try resumeTarget(id)
                var review = try remember(plan, at: layout.state.appending(path: ".resume-plan-\(id).json"))
                // Like the pin status, this is presentation data only, outside the saved plan.
                review.mayReviewAgain = record.mayReviewAgain && record.fullBackup == nil
                    && plan.currentRegistration == record.registration && plan.blocked == nil
                if let saved = record.fullBackup {
                    review.backupPinned = try? withDeletionBackup(saved, settings: settings()) { pinned, _ in pinned }
                }
                return review
            }
        }
    }

    public func resumeDeletion(id: String, planToken: UUID? = nil) throws {
        _ = try resumeDeletionWithNotice(id: id, planToken: planToken)
    }

    package func resumeDeletionWithNotice(id: String, planToken: UUID?) throws -> String? {
        try resumeDeletion(id: id, planToken: planToken) { folder in
            var result: NSURL?
            try fs.trashItem(at: folder, resultingItemURL: &result)
            return result as URL?
        }
    }

    @discardableResult
    func resumeDeletion(id: String, planToken: UUID? = nil, trash: (URL) throws -> URL?) throws -> String? {
        try withDatabaseAdminLock {
            try locked {
                let (record, plan) = try resumeTarget(id)
                func resume(_ pinned: Bool?, _ pin: VaultGenerationPin?) throws -> String? {
                    var checked = plan
                    checked.backupPinned = pinned
                    if let blocked = checked.blocked { throw DeletionFolderConflict(message: .text(blocked)) }
                    if let token = planToken { try consume(plan, token: token, at: layout.state.appending(path: ".resume-plan-\(id).json")) }
                    return try completeDeletion(record, initial: false, pin: pin, trash: trash)
                }
                if let saved = record.fullBackup {
                    return try withDeletionBackup(saved, settings: settings()) { try resume($0, $1) }
                } else { return try resume(nil, nil) }
            }
        }
    }

    public func discardDeletionRecord(id: String, planToken: UUID) throws {
        try locked {
            let record = try deletionRecord(id)
            let plan = try DiscardDeletionPlan(id: id, transaction: record.transaction,
                                               journalHash: fileDigest(record.file(layout)).sha256)
            try consume(plan, token: planToken, at: layout.state.appending(path: ".resume-plan-\(id).json"))
            try fs.removeItem(at: record.file(layout))
        }
    }

    func requireDeletionServicesReady(_ site: Site) throws {
        if site.database != nil { try requireDatabaseAdminReleased() }
        else { _ = try deliveryPools() }
    }

    @discardableResult
    func completeDeletion(_ saved: DeletionRecord, initial: Bool, pin: VaultGenerationPin? = nil,
                          trash: (URL) throws -> URL?) throws -> String? {
        var record = saved
        let settings = try settings()
        var site = try record.validatedSite(in: settings)
        // Upgrade a legacy journal before replay can change any resource.
        try record.prepareForReplay(layout)
        try requireDeletionServicesReady(site)
        let db = Database(settings: settings, layout: layout)
        let id = site.id

        func checkPin() throws {
            guard let backup = saved.fullBackup else { return }
            let identity = backup.receipt.vault
            guard let pin, pin.receipt == backup.receipt,
                  let vault = try? BackupVault(stack: self, settings: settings, location: identity.folder,
                                               allowShared: identity.shared, mode: .openExisting),
                  (try? pin.check(vault)) != nil, (try? vault.record(pin.receipt.generation).pinned) == true else {
                throw LocalWebError(StoredMessage("preDelete.reconnect", identity.folder.path))
            }
        }

        func checkRegistrations(_ current: SiteRegistry) throws {
            try current.requireSupportedID(id)
            if let blocker = current.unsupportedRegistrationBlocker(for: site, schemas: Set([site.database].compactMap { $0 })) {
                throw DeletionFolderConflict(message: blocker.guidanceMessage)
            }
        }
        func registry() throws -> SiteRegistry {
            let current = try SiteRegistry.checked(settings, allowSharedDatabase: true)
            try checkRegistrations(current)
            return current
        }
        func registeredFolderOverlaps(_ current: SiteRegistry, excludingTarget: Bool) throws -> Bool {
            let sites = current.sites.filter { (!excludingTarget || $0.id != id) }
            guard !sites.isEmpty else { return false }
            // The target may not exist after trashing. Compare paths according to
            // the volume even when no inode can be inspected.
            let sensitive = try deletionVolumeIsCaseSensitive(settings)
            return sites.contains { deletionPathsOverlap(record.path, $0.path, caseSensitive: sensitive) }
        }
        func registrationRemoved() -> Bool {
            [.trash, .database, .account].contains(record.step)
        }
        func requireUnsharedFolder(_ current: SiteRegistry) throws {
            if try registeredFolderOverlaps(current, excludingTarget: !registrationRemoved()) {
                throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.folder-used-by-another-site", record.path))
            }
        }

        _ = try registry()

        // Stop a replay before any further changes, including legacy row identification.
        if !initial, ![.state, .pending, .cleanup].contains(record.step) {
            try requireUnsharedFolder(registry())
        }
        if site.database != nil { try db.verifiedDatadir(allowStopped: true) }
        if site.creationId == nil {
            guard record.step == .backup, record.registration == record.originalRegistration else { throw CreationMismatch() }
            #if DEBUG
            try deletionCheckpoint?("before-identify")
            #endif
            let current = try registry().sites.first { $0.id == id }
            if let current, current.isLegacyCreation {
                record.registration = try SiteRegistry.identify(record.originalRegistration, id: id, proposed: record.creationId,
                                                               in: settings, sharedDB: true)
            } else {
                // The old row vanished during sync. No write to the replacement registration.
                record.registration = try SiteRegistry.legacyRegistration(record.originalRegistration, identity: record.creationId)
            }
            #if DEBUG
            try deletionCheckpoint?("after-identify")
            #endif
            site = try JSONDecoder().decode(Site.self, from: record.registration)
            guard let winner = site.creationId else { throw CreationMismatch() }
            record.creationId = winner
            try encode(record, to: record.file(layout))
        }
        guard site.creationId == record.creationId else { throw CreationMismatch() }
        let deletionRow = record.registration
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let work = record.work(layout)
        let journal = record.file(layout)
        let backup = record.backup(layout)
        let folder = settings.htdocs.appending(path: site.path)
        let connection = siteConfig(id, layout: layout)
        try requireRealDirectory(work, mayBeMissing: true)
        try directory(work, privateAccess: true)
        var started: [String] = []
        defer { if started.contains("mariadb") { try? stop("mariadb") } }
        var undo: [() throws -> Void] = []
        var comparisonFailed = false
        var trashFailed = false

        func deletionError(_ error: Error, detail: String) -> LocalWebError {
            if let message = BackupFailure.safeMessage(error) {
                return LocalWebError(.joined([message, .text(detail)], separator: ""))
            }
            let reason = redacted(error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
            // The localized recovery detail supplies the sentence separator.
            let reasonWithoutPeriod = reason.hasSuffix("。") || reason.hasSuffix(".") ? String(reason.dropLast()) : reason
            return LocalWebError(reasonWithoutPeriod + detail)
        }

        func move(_ source: URL, to target: URL) throws {
            guard entryIsMissing(target), !entryIsMissing(source) else { return }
            try fs.moveItem(at: source, to: target)
            if initial {
                undo.append {
                    guard try !replacement() else { throw CreationMismatch() }
                    try fs.moveItem(at: target, to: source)
                }
            }
        }

        func advance(_ step: DeletionStep, next: DeletionStep? = nil, action: () throws -> Void) throws {
            guard record.step == step else { return }
            #if DEBUG
            try deletionCheckpoint?("before-\(step.rawValue)")
            #endif
            try action()
            #if DEBUG
            try deletionCheckpoint?("after-\(step.rawValue)")
            #endif
            if let next = next ?? DeletionStep.allCases.drop(while: { $0 != step }).dropFirst().first {
                record.step = next
                try encode(record, to: journal)
            }
        }

        func replacement(in currentRegistry: SiteRegistry? = nil) throws -> Bool {
            guard let current = try (currentRegistry ?? registry()).sites.first(where: { $0.id == id }) else { return false }
            if current.creationId != record.creationId { return true }
            guard current.database == site.database, current.path == record.path else { throw CreationMismatch() }
            return false
        }
        func ownsLocal(in current: SiteRegistry? = nil) throws -> Bool {
            let hash = try DeletionRecord.hash(store.stateFile)
            if hash != record.stateHash { return false }
            if try replacement(in: current) {
                guard hash != nil, try decode(GenerationStore.Ownership.self, from: store.stateFile).creationId == record.creationId
                else { return false }
            }
            return true
        }
        func canDrop() throws -> Bool {
            let current = try registry()
            let canDropLocally = try record.database.map { schema in
                try !entryIsMissing(layout.data.appending(path: "mysql")) && ownsLocal(in: current) && !store.otherLocalSiteUses(schema)
            } ?? false
            try requireUnsharedFolder(current)
            guard canDropLocally, let schema = record.database else { return false }
            return !current.sites.contains { candidate in
                candidate.database == schema && (registrationRemoved() || candidate.id != id || candidate.creationId != record.creationId)
            }
        }
        func verifiedBackup() throws {
            if let digest = record.backupHash {
                guard try fileDigest(backup).sha256 == digest else { throw LocalWebError(StoredMessage("deletionRecovery.pre-deletion-dump-s-sha-256-does")) }
                try checkDumpTrailer(backup)
            }
        }
        // The pending file can be the only surviving copy, even with a newer live DB.
        // Also cover a replay that already moved it into work before interruption.
        func preservePendingDump() throws {
            guard let name = record.pendingName else { return }
            try verifiedBackup()
            let held = work.appending(path: name)
            guard !entryIsMissing(held) else { return }
            guard let hash = record.pendingHash, try fileDigest(held).sha256 == hash else {
                throw LocalWebError(StoredMessage("generations.pending-dump-s-sha-256-does-not"))
            }
            for folder in [record.archive, store.folder] {
                guard (try? requireRealDirectory(folder)) != nil,
                      let names = try? fs.contentsOfDirectory(atPath: folder.path) else { continue }
                for leaf in names where leaf.hasSuffix(".json") {
                    let id = String(leaf.dropLast(5))
                    guard (try? store.manifest(id, in: folder).sha256) == hash else { continue }
                    if (try? store.verified(id, in: folder).sha256) == hash { return }
                }
            }
            if record.backupHash != nil {
                let expanded = work.appending(path: "\(UUID()).sql")
                defer { try? removeIfPresent(expanded) }
                if command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", held.path],
                           timeout: 180, outputFile: expanded).ok,
                   let pending = try? comparableDump(expanded), try comparableDump(backup) == pending {
                    try verifiedBackup()
                    return
                }
            }
            let saved = backup.appendingPathExtension("gz")
            if entryIsMissing(saved) {
                try writePrivateFile(Data(contentsOf: held, options: .mappedIfSafe), to: saved,
                                     privateParent: false, exclusive: true)
            }
            try requirePrivateFile(saved, mode: 0o600, type: S_IFREG)
            try syncResolutionFile(saved)
            try syncResolutionFile(layout.backups)
            guard try fileDigest(saved).sha256 == hash else {
                throw LocalWebError(StoredMessage("generations.pending-dump-s-sha-256-does-not"))
            }
        }
        func verifyAccount(_ schema: String, afterDrop: Bool = true) throws -> Bool {
            if afterDrop, try db.contains(site) { throw CreationMismatch() }
            guard let sql = try db.deletionAccountSQL(schema) else {
                if !afterDrop, record.accountDigest?.isEmpty == false {
                    throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.account-changed", schema))
                }
                return false
            }
            if record.accountDigest == nil {
                guard record.fullBackup == nil, record.retainedFile == nil,
                      (try? db.verifyLegacyDeletionAccount(record, schema: schema)) == true else {
                    throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.account-unverified", schema))
                }
            } else if SiteBackupArchive.digest(Data(sql.utf8)) != record.accountDigest {
                throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.account-changed", schema))
            }
            return true
        }
        func compareDatabase(_ schema: String) throws {
            guard record.backupHash != nil, try db.matchesDeletionDump(site, backup: backup, in: work, verify: verifiedBackup) else {
                throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.database-changed", schema))
            }
            _ = try verifyAccount(schema, afterDrop: false)
        }
        func finishDetachedGeneration() throws {
            guard let generation = record.detachedGeneration else { return }
            try requireRealDirectory(record.archive.deletingLastPathComponent())
            let files = try store.historyFiles(generation, in: record.archive)
            guard files.record.creationId == record.creationId else { throw CreationMismatch() }
            let names = files.names
            for name in names {
                let source = store.folder.appending(path: name)
                if !entryIsMissing(source),
                   try fileDigest(source).sha256 != fileDigest(record.archive.appending(path: name)).sha256 {
                    throw CreationMismatch()
                }
            }
            for name in names { try removeIfPresent(store.folder.appending(path: name)) }
            record.detachedGeneration = nil
            try encode(record, to: journal)
        }

        func archiveGenerations() throws {
            try requireRealDirectory(store.folder, mayBeMissing: true)
            try finishDetachedGeneration()
            guard !entryIsMissing(store.folder) else { return }
            let identity = try FolderIdentity(store.folder)
            let sameDirectory = identity == record.generationFolder
            let replaced = try replacement()
            let history = try store.scan()
            var metadataOnly = false
            if !sameDirectory || replaced {
                // A late generation can reference a parent already moved to the archive.
                let old = Set(history.records.values.filter { $0.creationId == record.creationId }.map(\.id))
                var files = Set(try old.flatMap { try store.historyFiles($0, in: store.folder).names })
                var new: Set<String> = []
                if replaced, let current = try registry().sites.first(where: { $0.id == id }),
                   let owner = current.creationId, owner != record.creationId {
                    let replacementStore = GenerationStore(site: current, settings: settings, layout: layout)
                    new = try Set(replacementStore.scan().records.values.filter { $0.creationId == owner }.map(\.id))
                    files.formUnion(try new.flatMap { try replacementStore.historyFiles($0, in: store.folder).names })
                    try replacementStore.requireCurrentRegistration()
                }
                let names = try fs.contentsOfDirectory(atPath: store.folder.path)
                guard files.isSubset(of: names), try Set(names).subtracting(files).allSatisfy(store.isFinderMetadata) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.cannot-verify-creation-id-newly-synced-generation", String(describing: store.folder.path)))
                }
                metadataOnly = files.isEmpty
                if metadataOnly && replaced { return }
                if !new.isEmpty {
                    // Keep the replacement folder in place. Publish and verify both old files
                    // before journaling their removal, which may be interrupted between unlinks.
                    guard !old.isEmpty else { return }
                    try requireRealDirectory(record.archive.deletingLastPathComponent(), mayBeMissing: true)
                    try requireRealDirectory(record.archive, mayBeMissing: true)
                    try directory(record.archive)
                    for generation in old.sorted() {
                        for name in try store.historyFiles(generation, in: store.folder).names {
                            let source = store.folder.appending(path: name)
                            let target = record.archive.appending(path: name)
                            if entryIsMissing(target) {
                                let temporary = record.archive.appending(path: ".\(UUID()).partial")
                                defer { try? removeIfPresent(temporary) }
                                try fs.copyItem(at: source, to: temporary)
                                try fs.moveItem(at: temporary, to: target)
                            }
                            guard try fileDigest(target).sha256 == fileDigest(source).sha256 else { throw CreationMismatch() }
                        }
                        guard try store.historyFiles(generation, in: record.archive).record.creationId == record.creationId else { throw CreationMismatch() }
                        record.detachedGeneration = generation
                        try encode(record, to: journal)
                        try finishDetachedGeneration()
                    }
                    return
                }
            } else {
                guard history.issues.isEmpty else { throw LocalWebError(history.issueMessages.joinedForDisplay) }
                guard !history.hasForeignGenerations else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-move-shared-generations-because-some-have")) }
            }
            let parent = record.archive.deletingLastPathComponent()
            try requireRealDirectory(parent, mayBeMissing: true)
            try directory(parent)
            let target = entryIsMissing(record.archive) ? record.archive : parent.appending(path: "\(record.suffix)-\(UUID())")
            guard try FolderIdentity(store.folder) == identity else { throw CreationMismatch() }
            if metadataOnly {
                guard try !replacement() else { return }
                guard try fs.contentsOfDirectory(atPath: store.folder.path).allSatisfy(store.isFinderMetadata) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.generations-folder-changed-just-before-archiving-resume"))
                }
            }
            try move(store.folder, to: target)
            if metadataOnly, !entryIsMissing(store.folder), try !replacement() {
                throw LocalWebError(StoredMessage("deletionRecovery.cannot-finish-archiving-generations-folder-resume-deletion"))
            }
        }
        do {
            if !initial, let full = record.fullBackup {
                let mayHaveMoved = record.trash && [.trash, .database, .account, .state, .pending, .cleanup].contains(record.step)
                if !mayHaveMoved || !entryIsMissing(folder) {
                    try checkDeletionInventory(full, folder: folder, resuming: true)
                }
            }
            try advance(.backup) {
                let temporary = work.appending(path: "backup.sql")
                if record.backupHash != nil {
                    try record.recoverRotatedDump(layout)
                    if record.backupHash == nil { try encode(record, to: journal) }
                }
                if record.backupHash == nil {
                    guard try canDrop() else {
                        if record.fullBackup != nil && site.database != nil { throw CreationMismatch() }
                        return
                    }
                    try startDatabase(db, started: &started)
                    guard entryIsMissing(backup) else { throw LocalWebError(StoredMessage("deletionRecovery.found-pre-deletion-dump-missing-from-record")) }
                    guard let schema = record.database else { throw CreationMismatch() }
                    if try !db.contains(site) {
                        if record.fullBackup != nil { throw CreationMismatch() }
                        // Without a DB, the saved login is the remaining link to this site's account.
                        record.accountDigest = ""
                        if let sql = try? db.deletionAccountSQL(schema),
                           (try? db.verifyLegacyDeletionAccount(record, schema: schema)) == true {
                            record.accountDigest = SiteBackupArchive.digest(Data(sql.utf8))
                        }
                        return
                    }
                    try removeIfPresent(temporary)
                    try db.dump(site, to: temporary, live: true, asAdministrator: true)
                    try checkDumpTrailer(temporary)
                    if let saved = record.fullBackup {
                        try verifyDeletionDump(temporary, schema: schema, db: db, saved: saved)
                    }
                    // nil is reserved for old journals. An absent account cannot match a later digest.
                    record.accountDigest = try db.deletionAccountSQL(schema).map { SiteBackupArchive.digest(Data($0.utf8)) } ?? ""
                    record.backupHash = try fileDigest(temporary).sha256
                    try encode(record, to: journal)
                }
                if entryIsMissing(backup) {
                    guard try fileDigest(temporary).sha256 == record.backupHash else {
                        throw LocalWebError(StoredMessage("deletionRecovery.pre-deletion-dump-has-changed-since-verification"))
                    }
                    try fs.moveItem(at: temporary, to: backup)
                }
                try verifiedBackup()
            }
            // On replay there is no synchronous undo. Check surviving resources before
            // moving history, settings or credentials, and again at the removal boundary.
            if !initial, let schema = record.database,
               ![.database, .account, .state, .pending, .cleanup].contains(record.step) {
                if try canDrop() {
                    try startDatabase(db, started: &started)
                    if try db.contains(site) {
                        do { try compareDatabase(schema) }
                        catch {
                            throw DeletionFolderConflict(message: .joined([StoredMessage(error),
                                StoredMessage("deletionRecovery.review-resume")], separator: " "))
                        }
                    }
                } else if record.fullBackup != nil { throw CreationMismatch() }
            }
            // Keep a restored deletion eligible for a fresh review until replay can move files.
            if record.mayReviewAgain {
                record.mayReviewAgain = false
                try encode(record, to: journal)
            }
            try advance(.generations) { try archiveGenerations() }
            try advance(.connection) {
                if try ownsLocal(), try DeletionRecord.hash(connection) == record.connectionHash {
                    try move(connection, to: work.appending(path: "db.php"))
                }
            }
            try advance(.credentials) {
                guard try ownsLocal(), entryIsMissing(connection), !entryIsMissing(layout.account) else { return }
                let credential = try decode(Accounts.self, from: layout.account).sites[id]
                try db.forgetCredentials(for: id)
                if initial, let credential {
                    undo.append {
                        guard try ownsLocal() else { return }
                        var latest = try decode(Accounts.self, from: layout.account)
                        if latest.sites[id] == nil {
                            latest.sites[id] = credential
                            try encode(latest, to: layout.account)
                            try db.privateMode(layout.account)
                        }
                    }
                }
            }
            try advance(.publication) {
                // Reaching this step on an old journal proves the registration write
                // has not begun. Old rollbacks reset the step to .backup instead.
                if record.registrationNotStarted == nil { record.registrationNotStarted = true }
                guard try !replacement() else { return }
                let old = try publicationState()
                var updated = old
                updated.sites.remove(id)
                updated.setError(nil, for: id)
                if old.sites != updated.sites || old.errors != updated.errors {
                    try encode(updated, to: publicationFile)
                    if initial {
                        undo.append {
                            guard try !replacement() else { return }
                            var latest = try publicationState()
                            if old.sites.contains(id) {
                                latest.sites.insert(id)
                                if let saved = old.registrations?[id] {
                                    if latest.registrations == nil { latest.registrations = [:] }
                                    latest.registrations?[id] = saved
                                }
                            }
                            if latest.recordedError(for: id) == nil { latest.setError(old.recordedError(for: id), for: id, kind: old.errorKinds?[id]) }
                            try encode(latest, to: publicationFile)
                        }
                    }
                }
            }
            // An unfinished registry write can only be replayed by observing absence.
            // Never infer permission to remove a row from the journal in this state.
            let replayingWrite = record.registrationWriteUncertain
            if record.step == .registrationRemoving {
                record.step = .registration
            }
            try advance(.registration, next: .trash) {
                let current = try registry()
                if replayingWrite {
                    let blockers = try blockingDeletionRegistrations(record, current: current, settings: settings)
                    if !blockers.isEmpty {
                        throw DeletionFolderConflict(message: ResumeDeletionPlan.blockedMessage(id, registrations: blockers))
                    }
                    return
                }
                try requireUnsharedFolder(current)
                guard let registered = current.sites.first(where: { $0.id == id }) else { return }
                guard registered.creationId == record.creationId else { throw CreationMismatch() }
                guard record.matchesDeletionTarget(folder) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.site-folder-changed"))
                }
                try checkPin()
                record.registrationNotStarted = false
                record.step = .registrationRemoving
                try encode(record, to: journal)
                var writer = SiteRegistry.Writer()
                writer.checkRemoval = { snapshot in
                    try checkRegistrations(snapshot)
                    guard snapshot.digest == current.digest else { throw CreationMismatch() }
                }
                #if DEBUG
                writer.beforeSwap = { try deletionCheckpoint?("before-registration-swap") }
                #endif
                writer.checkRemovalPin = { revision in
                    do { try checkPin() }
                    catch {
                        // This callback precedes the swap. Never infer the outcome of a failed swap.
                        if !initial, (try? registry().digest) == current.digest,
                           (try? SiteRegistry.revision(of: settings.sites)) == revision {
                            record.step = .registration
                            record.registrationNotStarted = true
                            try encode(record, to: journal)
                        }
                        throw error
                    }
                }
                try writer.apply(.remove(record.registration), id: id, in: settings, allowSharedDatabase: true)
                if initial { undo.append {
                    do {
                        guard try !registeredFolderOverlaps(registry(), excludingTarget: true) else { throw LocalWebError(StoredMessage("deletionRecovery.registered-path-conflicts-another-registration")) }
                        #if DEBUG
                        let writer = SiteRegistry.Writer(beforeWrite: { try deletionCheckpoint?("before-rollback-write") })
                        try writer.apply(.restore(deletionRow, at: saved.index, undoing: record), id: id, in: settings, layout: layout, allowSharedDatabase: true)
                        #else
                        try SiteRegistry.apply(.restore(deletionRow, at: saved.index, undoing: record), id: id, in: settings, layout: layout, allowSharedDatabase: true)
                        #endif
                    } catch {
                        let savedRow = layout.backups.appending(path: "deleted-registration-\(record.suffix)/deleted-registration.json")
                        try directory(savedRow.deletingLastPathComponent(), privateAccess: true)
                        try deletionRow.write(to: savedRow, options: .atomic)
                        throw LocalWebError(StoredMessage("deletionRecovery.archived-registration", String(describing: error.localizedDescription), String(describing: savedRow.path)))
                    }
                } }
            }
            try advance(.trash) {
                let current = try registry()
                try requireUnsharedFolder(current)
                guard record.trash else { return }
                if site.kind == .wordpress {
                    guard record.wordpressTrashReviewed == true || site.ownsFolder(identity: record.folderIdentity) else { return }
                    guard try !replacement(in: current) else { throw CreationMismatch() }
                    let check = try checkWordPressTrash(site, in: settings, sites: current.sites, expectedIdentity: record.folderIdentity)
                    // A replay may reach this step after the move already succeeded.
                    if !initial, check == .missing { return }
                    if let reason = check.reason { throw LocalWebError(reason) }
                } else {
                    guard try !replacement(in: current), site.ownsFolder(identity: record.folderIdentity),
                          (try? FolderIdentity(folder)) == record.folderIdentity else { return }
                }
                if let saved = record.fullBackup {
                    try checkDeletionInventory(saved, folder: folder, resuming: !initial)
                    let latest = try registry()
                    try requireUnsharedFolder(latest)
                    guard !latest.sites.contains(where: { $0.id == id }),
                          record.matchesDeletionTarget(folder) else { throw CreationMismatch() }
                }
                try checkPin()
                let trashedFolder: URL?
                do { trashedFolder = try trash(folder) }
                catch {
                    trashFailed = true
                    throw error
                }
                if let target = trashedFolder, initial { undo.append {
                    do {
                        let current = try registry()
                        if current.sites.contains(where: { $0.id == id }) {
                            _ = try current.requireRegistration(id, matching: deletionRow)
                        }
                        guard try !registeredFolderOverlaps(current, excludingTarget: true), entryIsMissing(folder), try FolderIdentity(target) == record.folderIdentity,
                           renamex_np(target.path, folder.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
                    } catch { throw LocalWebError(StoredMessage("deletionRecovery.folder-rollback-stopped-archive-location", String(describing: target.path), String(describing: error.localizedDescription))) }
                } }
            }
            if initial, record.step == .database, record.backupHash != nil, try canDrop() {
                try verifiedBackup()
                try startDatabase(db, started: &started)
                try db.deleteWithRecovery(site, backup: backup) { step, drop in
                    try advance(step) {
                        guard try canDrop(), record.backupHash != nil, let schema = record.database else { return }
                        if step == .account {
                            guard try verifyAccount(schema), try canDrop() else { return }
                        } else {
                            do { try compareDatabase(schema) }
                            catch {
                                // No DROP was attempted. Suppress SQL compensation even if the schema vanished.
                                comparisonFailed = true
                                throw DeletionFolderConflict(message: StoredMessage(error))
                            }
                            guard try canDrop() else { throw CreationMismatch() }
                            try checkPin()
                        }
                        try drop()
                    }
                }
            } else {
                try advance(.database) {
                    guard try canDrop(), let schema = record.database else { return }
                    try verifiedBackup()
                    try startDatabase(db, started: &started)
                    guard try db.contains(site) else { return }
                    try compareDatabase(schema)
                    if try canDrop() {
                        try checkPin()
                        try db.dropDatabase(schema)
                    }
                }
                try advance(.account) {
                    guard try canDrop(), let schema = record.account else { return }
                    try verifiedBackup()
                    try startDatabase(db, started: &started)
                    if record.backupHash == nil {
                        guard try !db.contains(site) else { throw CreationMismatch() }
                        do {
                            guard let sql = try db.deletionAccountSQL(schema) else { return }
                            guard SiteBackupArchive.digest(Data(sql.utf8)) == record.accountDigest else { throw CreationMismatch() }
                        } catch {
                            record.accountRetained = true
                            return
                        }
                    } else if try !verifyAccount(schema) { return }
                    if try canDrop() { try db.dropAccount(schema) }
                }
            }
        } catch {
            #if DEBUG
            if error is DeletionInterruption { throw error }
            #endif
            if error is DeletionFolderConflict && !comparisonFailed { throw error }
            // Preserve the existing synchronous failure recovery. A fresh process only resumes forward.
            guard initial else {
                guard site.kind == .wordpress, trashFailed else { throw error }
                var detail = ""
                if let current = try? registry(), !current.sites.contains(where: { $0.id == id }) {
                    detail += coreText("deletionRecovery.trash-retry-registration-removed")
                }
                if let identity = record.folderIdentity, (try? FolderIdentity(folder)) == identity {
                    detail += coreText("deletionRecovery.trash-retry-folder-remains")
                }
                guard !detail.isEmpty else { throw error }
                detail += coreText("deletionRecovery.trash-retry-options")
                throw deletionError(error, detail: detail)
            }
            record.step = .backup
            try encode(record, to: journal)
            var problems: [String] = []
            for action in undo.reversed() {
                do { try action() } catch { problems.append(error.localizedDescription) }
            }
            if comparisonFailed, problems.isEmpty,
               (try? registry().requireRegistration(id, matching: deletionRow)) == nil || !record.matchesDeletionTarget(folder) {
                problems.append(coreText("deletionRecovery.site-folder-changed"))
            }
            record.mayReviewAgain = problems.isEmpty && record.fullBackup == nil
            if problems.isEmpty { record.registrationNotStarted = true }
            try encode(record, to: journal)
            if comparisonFailed {
                let reason = BackupFailure.safeMessage(error) ?? StoredMessage("deletionRecovery.comparison-failed")
                let outcome: StoredMessage
                if !problems.isEmpty {
                    let registered = (try? registry().requireRegistration(id, matching: deletionRow)) != nil
                    let inPlace = record.matchesDeletionTarget(folder)
                    outcome = .localized("deletionRecovery.undo-incomplete", [
                        reason, StoredMessage(registered ? "deletionRecovery.registered" : "deletionRecovery.check-registration"),
                        StoredMessage(inPlace ? "deletionRecovery.in-place" : "deletionRecovery.check-trash")
                    ])
                    throw LocalWebError(.joined([outcome, .text(problems.joined(separator: Localization.listSeparator))], separator: "\n"))
                }
                throw LocalWebError(.localized(record.fullBackup == nil ? "deletionRecovery.review-again" :
                    "deletionRecovery.review-protected", [reason]))
            }
            let detail: String
            if !problems.isEmpty {
                detail = coreText("deletionRecovery.restore-incomplete-choose-finish-deletion-resume", problems.joined(separator: Localization.listSeparator))
            } else if site.kind == .wordpress, trashFailed, (try? registry().requireRegistration(id, matching: deletionRow)) != nil,
                      (try? FolderIdentity(folder)) == record.folderIdentity {
                detail = coreText("deletionRecovery.trash-failed-registration-and-folder-restored")
            } else {
                detail = coreText("deletionRecovery.resume-from-interrupted-deletion")
            }
            throw deletionError(error, detail: detail)
        }
        try advance(.state) {
            if record.pendingName != nil { try verifiedBackup() }
            if try ownsLocal() { try move(store.stateFile, to: work.appending(path: "state.json")) }
        }
        try advance(.pending) {
            guard let name = record.pendingName else { return }
            try verifiedBackup()
            let source = layout.staging.appending(path: name)
            if !entryIsMissing(source), try DeletionRecord.hash(source) == record.pendingHash,
               try !store.pendingIsReferenced(String(name.dropLast(7)), excludingOwnState: false) {
                try move(source, to: work.appending(path: name))
            }
        }
        try advance(.cleanup) {
            try archiveGenerations()
            if let schema = site.database, site.creationId == record.creationId,
               try databaseSaveRegistrations()[schema] == site.id + ":" + record.creationId.uuidString {
                _ = try acknowledgeDatabaseSaves([site])
            }
            try preservePendingDump()
            try removeIfPresent(work)
        }
        try removeIfPresent(journal)
        if let backup = record.fullBackup { finishPreDelete(backup.receipt) }
        guard record.accountRetained == true, let schema = record.account else { return nil }
        return coreText("deletionRecovery.account-retained", schema)
    }
}

func deletionPathsOverlap(_ first: String, _ second: String, caseSensitive: Bool) -> Bool {
    zip(first.components(separatedBy: "/"), second.components(separatedBy: "/")).allSatisfy {
        caseSensitive ? $0 == $1 : $0.caseInsensitiveCompare($1) == .orderedSame
    }
}
