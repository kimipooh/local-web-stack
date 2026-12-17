import Darwin
import Foundation

public struct LocalArchivePlan: OperationPlan, Sendable, Identifiable {
    public let id: String
    public let database: String?
    public var token: UUID?
    public var retainedReason: String? { retention?.message?.display }
    let retention: Retention?
    let sharedRoot: URL?

    enum Retention: Codable, Equatable, Sendable {
        case none, rollbackCopyRemoved, legacyRestore, invalidConnection(StoredMessage), sharedDatabase(String), ambiguousDatabase

        var message: StoredMessage? {
            switch self {
            case .none: nil
            case .rollbackCopyRemoved: StoredMessage("localArchive.rollback-has-already-removed-copy-standard-database")
            case .legacyRestore: StoredMessage("localArchive.restore-record-from-previous-version-will-be")
            case .invalidConnection(let error): .localized("localArchive.database-account-will-be-kept", [error])
            case .sharedDatabase(let schema): StoredMessage("localArchive.database-its-account-will-be-kept-because", schema)
            case .ambiguousDatabase: StoredMessage("localArchive.database-account-will-be-kept-because-this")
            }
        }

        func matches(_ expected: Self?) -> Bool {
            // The connection file hash is compared separately from its diagnostic.
            if case .invalidConnection = self, case .invalidConnection? = expected { return true }
            return self == expected
        }
    }

    func matches(_ expected: Self) -> Bool {
        guard let retention else { return false }
        return id == expected.id && sharedRoot == expected.sharedRoot && database == expected.database &&
            retention.matches(expected.retention) && journalOnly == expected.journalOnly &&
            swapped == expected.swapped && registration == expected.registration && restoreName == expected.restoreName &&
            restoreHash == expected.restoreHash && stateHash == expected.stateHash &&
            connectionHash == expected.connectionHash && pendingHash == expected.pendingHash
    }
    public var preservesLocalData: Bool { journalOnly == true }
    let journalOnly: Bool?
    let swapped: Bool?
    var registration: Data?
    let restoreName: String?
    let restoreHash: String?
    let stateHash: String?
    let connectionHash: String?
    let pendingHash: String?
}

extension LocalStack {
    func archiveTarget(id: String, reviewingRecreation: Bool = false,
                       allowing owner: ResolutionJournal? = nil) throws -> (LocalArchivePlan, GenerationStore, URL?) {
        let settings = try settings()
        let registry = try SiteRegistry(settings, allowSharedDatabase: true)
        try registry.requireSupportedID(id)
        let index = registry.sites.firstIndex { $0.id == id }
        let row = index.map { registry.sites[$0] }
        let entry = try restoreEntry(id: id)
        let restore = entry?.record.state
        var committedRestore = false
        let site: Site
        if let entry {
            let tx = entry.record
            committedRestore = try restoreWasSwapped(tx, allowDiscardedCopy: tx.allowsDiscardedCopy)
            if let identity = tx.state.creationId {
                guard tx.state.database != nil, row?.creationId != identity else { throw CreationMismatch(cause: .interruptedRestore) }
            } else if tx.state.database != nil {
                throw CreationMismatch(cause: .interruptedRestore)
            }
            site = row ?? Site(id: id, name: id, path: id, kind: .php, database: tx.state.database, creationId: tx.state.creationId)
        } else if let row { site = row }
        else { throw LocalWebError(StoredMessage("localArchive.cannot-find-site-registration-or-restore-record")) }
        try requireNoDeletion(site, allowing: owner)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        if restore == nil {
            try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: true)
            do {
                try store.checkOwnership {
                    // A recreation must be proven by the two IDs before any SQL probe.
                    guard !reviewingRecreation else { throw StartBlocker.planChanged }
                    return try localDatabaseExists(site, in: settings)
                }
                throw LocalWebError(StoredMessage("localArchive.no-local-data-an-unknown-origin-or"))
            } catch let mismatch as CreationMismatch {
                if reviewingRecreation {
                    guard case .differentCreations = mismatch.cause else { throw mismatch }
                }
                // The explicit detach operation is available for data refused by the normal paths.
            }
        }
        if owned(readRecord("apache", layout)) != nil, try publicationState().sites.contains(id) {
            throw LocalWebError(StoredMessage("localArchive.stop-publishing-before-archiving-local-data"))
        }
        let discardedCopy = entry.map { entryIsMissing(layout.backups.appending(path: $0.record.candidate)) } ?? false
        if let entry, discardedCopy || entry.record.state.creationId == nil {
            if discardedCopy {
                let db = Database(settings: settings, layout: layout, target: .recovery(entry.record))
                try db.verifiedDatadir(allowStopped: true)
            }
            let plan = try LocalArchivePlan(id: id, database: nil,
                retention: discardedCopy ? .rollbackCopyRemoved : .legacyRestore, sharedRoot: settings.sharedRoot,
                journalOnly: true, swapped: committedRestore, registration: index.map { try registry.registration(at: $0) },
                restoreName: entry.file.lastPathComponent, restoreHash: fileDigest(entry.file).sha256,
                stateHash: nil, connectionHash: nil, pendingHash: nil)
            return (plan, store, nil)
        }
        let metadata = entryIsMissing(store.stateFile) ? nil : try decode(GenerationStore.Ownership.self, from: store.stateFile)
        let connection = siteConfig(id, layout: layout)
        if restore != nil, let identity = metadata?.creationId, identity != restore?.creationId { throw CreationMismatch(cause: .interruptedRestore) }
        var connectionProblem: StoredMessage?
        var schemas = Set([committedRestore ? restore?.database : nil, metadata?.database, metadata?.pending?.database].compactMap { $0 })
        if !entryIsMissing(connection) {
            do { schemas.insert(try GenerationStore.connectionDatabase(connection)) }
            catch { connectionProblem = StoredMessage(error) }
        }
        if let restore, connectionProblem != nil || schemas.contains(where: { $0 != restore.database }) || metadata?.pending?.creationId.map({ $0 != restore.creationId }) == true {
            throw CreationMismatch(cause: .interruptedRestore)
        }
        let schema = schemas.count == 1 ? schemas.first : nil
        var retention = LocalArchivePlan.Retention.none
        if let connectionProblem { retention = .invalidConnection(connectionProblem) }
        else if let schema {
            guard validDatabase(schema) else { throw CreationMismatch(cause: .unknownOrigin) }
            if let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: [schema]) {
                retention = blocker == .sharedDatabase ? .sharedDatabase(schema) : .ambiguousDatabase
            } else if try registry.sites.contains(where: { $0.id != id && $0.database == schema })
                || (try? store.otherLocalSiteUses(schema)) != false
                || (try restoreFiles()).entries.contains(where: { $0.record.site != id && $0.record.state.database == schema }) {
                retention = .sharedDatabase(schema)
            }
        } else {
            retention = .ambiguousDatabase
        }
        let local = Site(id: id, name: site.name, path: site.path, kind: site.kind,
                         database: metadata?.pending?.database ?? schema, php: site.php, creationId: metadata?.creationId)
        let localStore = GenerationStore(site: local, settings: settings, layout: layout)
        let pending = try localStore.pendingDumpForDeletion()
        return (try LocalArchivePlan(id: id, database: retention == .none ? schema : nil, retention: retention, sharedRoot: settings.sharedRoot,
                                     journalOnly: nil, swapped: entry == nil ? nil : committedRestore,
                                     registration: index.map { try registry.registration(at: $0) },
                                     restoreName: entry?.file.lastPathComponent,
                                     restoreHash: entry.flatMap { try DeletionRecord.hash($0.file) },
                                     stateHash: DeletionRecord.hash(store.stateFile),
                                     connectionHash: DeletionRecord.hash(connection),
                                     pendingHash: pending.map { try fileDigest($0).sha256 }), localStore, pending)
    }

    public func localArchivePlan(id: String, remember: Bool = false) throws -> LocalArchivePlan {
        try locked {
            let plan = try archiveTarget(id: id).0
            if remember { return try self.remember(plan, at: layout.state.appending(path: ".archive-plan-\(id).json")) }
            return plan
        }
    }

    public func archiveLocalData(id: String, confirmedPlan: LocalArchivePlan? = nil, planToken: UUID? = nil) throws -> URL {
        try locked { try archiveLocalDataLocked(id: id, confirmedPlan: confirmedPlan, planToken: planToken) }
    }

    func archiveLocalDataLocked(id: String, confirmedPlan: LocalArchivePlan? = nil, planToken: UUID? = nil,
                                purpose: LocalArchivePurpose = .archiveLocal, operationID: UUID? = nil,
                                archiveID: UUID = UUID(), resolution: ResolutionRun? = nil) throws -> URL {
        try requireDatabaseAdminReleased()
        func target() throws -> (LocalArchivePlan, GenerationStore, URL?) {
            try archiveTarget(id: id, reviewingRecreation: resolution != nil, allowing: resolution?.record)
        }
        let (review, store, pending) = try target()
        var plan = review
        let confirmation = layout.state.appending(path: ".archive-plan-\(id).json")
        if let token = planToken ?? confirmedPlan?.token { try consume(plan, token: token, at: confirmation) }
        else if let confirmedPlan, !plan.matches(confirmedPlan) { throw LocalWebError(StoredMessage("localArchive.archive-plan-changed-reopen-plan")) }
        if let resolution {
            guard plan.recreationProblem(database: resolution.record.oldSchema) == nil,
                  resolution.record.siteID == id, plan.stateHash == resolution.record.stateHash,
                  plan.connectionHash == resolution.record.connectionHash else { throw ResolutionFailureKind.reviewChanged }
        }
        if !plan.preservesLocalData, let row = plan.registration,
           try JSONDecoder().decode(Site.self, from: row).creationId == nil {
            guard resolution == nil else { throw ResolutionFailureKind.reviewChanged }
            plan.registration = try SiteRegistry.identify(row, id: id, proposed: UUID(), in: store.settings, sharedDB: true)
            guard try archiveTarget(id: id).0 == plan else { throw CreationMismatch(cause: .planChanged) }
        }
        let archive = try LocalArchiveWriter(layout: layout, site: id, id: archiveID)
        try resolution?.createdArchive(at: archive.url)
        let db = Database(settings: store.settings, layout: layout)
        let initialized = !entryIsMissing(layout.data.appending(path: "mysql"))
        var started: [String] = []
        defer { if started.contains("mariadb") { try? stop("mariadb") } }
        let restore = try restoreEntry(id: id)
        if let entry = restore {
            guard plan.restoreHash == (try fileDigest(entry.file).sha256),
                  plan.swapped == (try restoreWasSwapped(entry.record, allowDiscardedCopy: entry.record.allowsDiscardedCopy)) else { throw CreationMismatch(cause: .interruptedRestore) }
            try restoreNormalDatadir(entry.record, db: db, allowDiscardedCopy: entry.record.allowsDiscardedCopy)
            if plan.swapped == true { try rebindInherited(entry.record) }
        }
        var verifiedDump: URL?
        var savedAccount: String?
        if initialized, let schema = plan.database {
            try startDatabase(db, started: &started, purpose: resolution == nil ? .allowInstallation : .saveExisting)
            savedAccount = try db.deletionAccountSQL(schema)
            if try db.contains(store.site) {
                if let resolution {
                    try db.requireBackupDatabaseQuiet(resolution.record.oldSchema)
                    try resolution.fault(.dump)
                }
                verifiedDump = try archive.dump(store.site, with: db)
            }
        }
        if let resolution {
            guard verifiedDump != nil else { throw ResolutionFailureKind.archive }
            resolution.progress(.verifying)
        }
        let connection = siteConfig(id, layout: layout)
        var files: [(URL, String)] = []
        if !plan.preservesLocalData {
            if let hash = plan.stateHash { files.append((store.stateFile, hash)) }
            if let hash = plan.connectionHash { files.append((connection, hash)) }
            if let pending, let hash = plan.pendingHash { files.append((pending, hash)) }
        }
        if let restore, let hash = plan.restoreHash { files.append((restore.file, hash)) }
        for (source, hash) in files { try archive.copy(source, expectedHash: hash) }
        #if DEBUG
        backupCheckpoint?("archiveBeforeSeal")
        #endif

        // Never infer old ownership from the current shared registration. A
        // committed restore can be newer than the state it was replacing.
        struct SaveFlag: Decodable { let unsaved: Bool? }
        let state = plan.stateHash == nil ? nil : try decode(GenerationStore.Ownership.self, from: store.stateFile)
        let flag = state == nil ? nil : try? decode(SaveFlag.self, from: store.stateFile).unsaved
        let restored = plan.preservesLocalData || plan.swapped == true ? restore?.record.state : nil
        try archive.seal(purpose: purpose, operationID: operationID,
                         creationId: restored?.creationId ?? state?.creationId ?? state?.pending?.creationId,
                         schema: plan.database ?? restored?.database ?? state?.database ?? (plan.preservesLocalData ? nil : store.site.database),
                         generation: restored == nil ? state?.generation : restored?.generation,
                         unsaved: restored?.unsaved ?? flag,
                         pending: plan.preservesLocalData ? restored.map { $0.pending != nil } : pending != nil)
        guard try target().0 == plan else { throw CreationMismatch(cause: .planChanged) }
        try resolution?.sealedArchive(accountDigest: savedAccount.map { SiteBackupArchive.digest(Data($0.utf8)) })
        do {
            if initialized, let schema = plan.database {
                func verifyBeforeDrop(_ step: DeletionStep) throws {
                    do {
                        if step == .database, let verifiedDump {
                            guard try db.matchesDeletionDump(store.site, backup: verifiedDump, in: layout.staging,
                                                         verify: archive.recheck)
                            else { throw CreationMismatch(cause: .planChanged) }
                        } else if try db.contains(store.site) { throw CreationMismatch(cause: .planChanged) }
                        guard try db.deletionAccountSQL(schema) == savedAccount else { throw CreationMismatch(cause: .planChanged) }
                    } catch {
                        // Never compensate a failed comparison by restoring into an unverified DB.
                        throw CreationMismatch(cause: .planChanged)
                    }
                }
                try db.deleteWithRecovery(store.site, backup: verifiedDump, beforeRecovery: {
                    if let resolution {
                        try resolution.checkCompensation()
                        guard try target().0 == plan else { throw CreationMismatch(cause: .planChanged) }
                        try archive.recheck()
                    }
                }) { step, drop in
                    // Never let compensation import a dump whose identity changed.
                    if let resolution {
                        try resolution.beforeDrop(step, database: db) { try verifyBeforeDrop(step) }
                    } else { try verifyBeforeDrop(step) }
                    guard (try? target().0) == plan, (try? archive.recheck()) != nil else {
                        throw CreationMismatch(cause: .planChanged)
                    }
                    try drop()
                    try resolution?.afterDrop(step, database: db, site: store.site)
                }
            }
            try archive.recheck()
            if plan.database != nil {
                try db.forgetCredentials(for: id, matching: resolution?.oldPassword)
            }
            for (source, hash) in files {
                if let resolution, source == pending {
                    guard resolution.record.pendingName == source.lastPathComponent,
                          resolution.record.pendingHash == hash else { throw ResolutionFailureKind.verification }
                    try store.verifyPendingPayload(source, sha256: hash)
                }
                guard try DeletionRecord.hash(source) == hash, unlink(source.path) == 0 else { throw LocalArchiveError.changed }
            }
            if !entryIsMissing(confirmation), unlink(confirmation.path) != 0 { throw LocalArchiveError.io }
        } catch {
            if resolution != nil { throw error }
            throw LocalWebError(StoredMessage("localArchive.archived-data", String(describing: redacted(error.localizedDescription)), String(describing: archive.url.path)))
        }
        return archive.url
    }
}
