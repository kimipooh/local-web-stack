import Darwin
import Foundation

package enum ResolutionProgress: String, CaseIterable, Sendable {
    case checking, archiving, verifying, detaching, restoring, configuring, starting
    package var label: String { coreText("resolution.progress." + rawValue) }
}

package struct ResolutionContext: Sendable {
    let progress: @Sendable (ResolutionProgress) -> Void
    package init(progress: @escaping @Sendable (ResolutionProgress) -> Void = { _ in }) {
        self.progress = progress
    }
}

package struct ResolutionResult: Sendable {
    package let operationID: UUID
    package let siteID: String
    package let archiveSQL: URL?
    package let newDBRestored: Bool
    package let started: Bool
    package var sqlVerified: Bool?
}

package struct ResolutionFailure: LocalizedError, Sendable {
    package let kind: ResolutionFailureKind
    package var phase: ResolutionPhase = .reviewed
    package var oldDBPresent: Bool?
    package var archiveSQL: URL?
    package var newDBRestored = false
    package var started = false
    package var nextAction: ResolutionAction = .review
    package var blocker: StartBlocker?
    package var sqlVerified: Bool?
    package var peersRepublished: Bool?
    package var errorDescription: String? {
        if kind == .removeCopy, let archiveSQL { return coreText("resolution.copyKept", archiveSQL.path) }
        return kind.message
    }
}

enum ResolutionFault { case dump, credentialIntent, accountFile, sqlAccount, connectionFile, prepared, beforeExchange, apache }
#if DEBUG
enum ResolutionBoundary: CaseIterable { case before, after }
struct ResolutionInterruption: Error {}
#endif

extension LocalStack {
    private func withResolutionLocks(_ body: () throws -> ResolutionResult) throws(ResolutionFailure) -> ResolutionResult {
        do {
            return try withDatabaseAdminLock(deadline: .now) { try locked(deadline: .now, body) }
        } catch let failure as ResolutionFailure { throw failure }
        catch is LocalLockTimeout { throw ResolutionFailure(kind: .busy, nextAction: .retry) }
        catch let failure as ResolutionFailureKind { throw ResolutionFailure(kind: failure) }
        catch { throw ResolutionFailure(kind: .reviewChanged) }
    }

    package func resolveRecreation(review: RecreationReview, choice: ResolutionChoice,
                                   context: ResolutionContext = .init()) throws(ResolutionFailure) -> ResolutionResult {
        try withResolutionLocks {
            let eligibility = choice == .archiveAndUseNew ? review.optionA : review.optionB
            guard eligibility.eligible, let token = review.token else {
                review.token?.discard()
                throw ResolutionFailure(kind: .ineligible, blocker: eligibility.reasons.first)
            }
            let facts = try token.consume()
            let record = try ResolutionJournal(facts, choice: choice, layout: layout)
            let run = ResolutionRun(self, record, context, facts: facts)
            return try run.perform { try run.resolve(facts) }
        }
    }

    // The displayed action and head are a confirmation, never a reservation.
    // A second change while the sheet is open invalidates that confirmation.
    package func continueResolution(_ review: UnresolvedResolution, action: ResolutionAction,
                                    context: ResolutionContext = .init()) throws(ResolutionFailure) -> ResolutionResult {
        try withResolutionLocks {
            guard let record = try resolutionRecords().first(where: { $0 == review.record }) else {
                throw ResolutionFailureKind.reviewChanged
            }
            let current = resolutionStatus(record)
            guard current.nextAction == action, review.nextAction == action, current.currentHead == review.currentHead,
                  current.reviewedRegistry == review.reviewedRegistry, action != .inspect else {
                throw ResolutionFailure(kind: .reviewChanged, phase: record.phase,
                                        archiveSQL: current.archiveSQL, newDBRestored: record.newDBRestored,
                                        started: record.started, nextAction: current.nextAction, sqlVerified: current.sqlVerified)
            }
            let run = ResolutionRun(self, record, context)
            return try run.perform { try run.resume(current) }
        }
    }
}

// Synchronous, confined to one DB-admin -> local lock acquisition. Nothing
// below calls a public mutation wrapper or hands the locks to another worker.
final class ResolutionRun {
    private let stack: LocalStack
    private let context: ResolutionContext
    private let facts: RecreationToken.Facts?
    private var persisted: ResolutionJournal?
    private var fallback: ResolutionFailureKind = .reviewChanged
    private var detachBlocker: StartBlocker?
    private var archive: LocalArchiveEntry?
    private var peersRepublished: Bool?
    private var drained = false

    func didDrainApache() { drained = true }
    private(set) var record: ResolutionJournal
    private(set) var oldPassword: String?
    private var layout: Layout { stack.layout }

    init(_ stack: LocalStack, _ record: ResolutionJournal, _ context: ResolutionContext, facts: RecreationToken.Facts? = nil) {
        self.stack = stack
        self.record = record
        self.context = context
        self.facts = facts
        persisted = facts == nil ? record : nil
    }

    func fault(_ point: ResolutionFault) throws {
        #if DEBUG
        try stack.resolutionFault?(point)
        #endif
    }

    func progress(_ phase: ResolutionProgress) {
        context.progress(phase)
        switch phase {
        case .checking: fallback = .reviewChanged
        case .archiving: fallback = .archive
        case .verifying: fallback = .verification
        case .detaching: fallback = .detach
        case .restoring: fallback = .restore
        case .configuring, .starting: fallback = .start
        }
    }

    private func persist() throws {
        do {
            try record.save(layout, replacing: persisted)
            persisted = record
        } catch { throw ResolutionFailureKind.journal }
    }

    private func move(_ phase: ResolutionPhase) throws {
        #if DEBUG
        try stack.resolutionCheckpoint?(phase, .before)
        #endif
        // Keep the exact failed record as our authority until the next
        // transition. Closing a record performs no intervening write.
        record.phase = phase
        record.failure = nil
        record.failedPhase = nil
        try persist()
        #if DEBUG
        try stack.resolutionCheckpoint?(phase, .after)
        #endif
    }

    func perform(_ body: () throws -> Void) throws -> ResolutionResult {
        do {
            try body()
            fallback = .journal
            try record.remove(layout)
            let sql = record.sqlLocation(layout)
            return ResolutionResult(operationID: record.operationID, siteID: record.siteID, archiveSQL: sql,
                                    newDBRestored: record.newDBRestored, started: record.started, sqlVerified: record.verifySQL(sql))
        } catch {
            var kind = (error as? ResolutionFailureKind) ?? fallback
            #if DEBUG
            if error is ResolutionInterruption || error is DeletionInterruption { kind = .interrupted }
            #endif
            var action: ResolutionAction = .review
            if let persisted {
                record.phase = persisted.phase
                record.failedPhase = record.phase
                record.failure = kind
                if record.choice == .deleteAndUseNew, record.archiveFolder != nil {
                    _ = try? stack.resolutionArchive(record, keeping: true)
                }
                do { try persist() } catch { kind = .journal }
                action = stack.resolutionStatus(record).nextAction
            }
            let sql = record.sqlLocation(layout)
            throw ResolutionFailure(kind: kind, phase: record.phase, oldDBPresent: observedOldDB(),
                                    archiveSQL: sql, newDBRestored: record.newDBRestored,
                                    started: record.started, nextAction: action, blocker: error as? StartBlocker ?? detachBlocker,
                                    sqlVerified: record.verifySQL(sql), peersRepublished: peersRepublished)
        }
    }

    private func observedOldDB() -> Bool? {
        guard record.oldDBPresent == true else { return record.oldDBPresent }
        guard let settings = try? stack.settings(),
              (try? stack.requireRegisteredDatabase(settings)) != nil,
              (try? fileDigest(layout.state.appending(path: "\(record.siteID).json")).sha256) == record.stateHash,
              (try? fileDigest(siteConfig(record.siteID, layout: layout)).sha256) == record.connectionHash else { return nil }
        let old = Site(id: record.siteID, name: record.siteID, path: record.siteID, kind: .php,
                       database: record.oldSchema, creationId: record.oldCreationID)
        return try? stack.localDatabaseExists(old, in: settings)
    }

    private func recheck(_ facts: RecreationToken.Facts) throws {
        let review = try stack.reviewRecreationLocked(id: record.siteID, retryingSave: false, hadLock: true,
                                                      allowing: persisted)
        let eligibility = record.choice == .deleteAndUseNew ? review.optionB : review.optionA
        if let reason = eligibility.reasons.first { throw reason }
        guard let current = try review.token?.consume(), current.target == facts.target,
              current.registrySHA256 == record.registrySHA256, current.rowSHA256 == record.rowSHA256,
              current.localCreationID == record.oldCreationID, current.sharedCreationID == record.newCreationID,
              current.plan.matches(facts.plan), ResolutionHead(current) == record.head else {
            throw ResolutionFailureKind.reviewChanged
        }
    }

    private func shared() throws -> GenerationStore {
        let store = try record.store(stack)
        guard try ResolutionHead(store) == record.head,
              try !store.otherLocalSiteUses(record.newSchema), try !store.otherLocalSiteUses(record.oldSchema),
              let target = try? BackupSiteReview(site: store.site, settings: store.settings),
              facts == nil || target == facts?.target else { throw ResolutionFailureKind.reviewChanged }
        return store
    }

    private func preflight(_ store: GenerationStore) throws {
        let settings = store.settings
        fallback = .services
        try stack.requireDatabaseAdminReleased()
        try stack.requireRegisteredDatabase(settings)
        let tools = [settings.httpd, settings.client, settings.maria.appending(path: "bin/mariadbd"),
                     settings.maria.appending(path: "bin/mariadb-dump"), URL(fileURLWithPath: "/usr/bin/gzip")]
        guard tools.allSatisfy({ fs.isExecutableFile(atPath: $0.path) }) else { throw ResolutionFailureKind.services }
        if owned(try stack.verifiedStopRecord("apache")) == nil {
            try Endpoint.tcp(settings.sitePort).checkUnused()
            try Endpoint.tcp(settings.healthPort).checkUnused()
        }
        let available = stack.installations(settings)
        let active = try stack.publicationState()
        let candidates = try SiteRegistry(settings).sites.filter { active.sites.contains($0.id) || $0.id == record.siteID }
        let publication = Publication(candidates, settings: settings, available: Set(available.keys))
        guard publication.sites.contains(store.site) else { throw ResolutionFailureKind.services }
        try requireRealDirectory(settings.sharedRoot.appending(path: "config"))
        _ = try stack.validateStart(settings, publication: publication, available: available, initialize: false)
        fallback = .invalidHead
        try stack.withVerifiedRestore(record.head.id, store: store) { generation, _ in try checkInput(generation) }
    }

    func resolve(_ facts: RecreationToken.Facts) throws {
        progress(.checking)
        try recheck(facts)
        record.oldDBPresent = true
        let store = try shared()
        try checkSpace()
        try preflight(store)
        try move(.reviewed)
        progress(.archiving)
        try move(.archiving)
        _ = try stack.archiveLocalDataLocked(id: record.siteID, confirmedPlan: facts.plan,
            purpose: record.choice == .archiveAndUseNew ? .recreationResolution : .temporaryRecovery,
            operationID: record.operationID, archiveID: record.archiveID, resolution: self)
        oldPassword = nil
        try move(.detached)
        try restoreAndStart()
        if record.choice == .deleteAndUseNew {
            fallback = .removeCopy
            try move(.removingCopy)
            guard let archive, case .deleted = stack.deleteLocalArchiveLocked(archive, removing: record)
            else { throw ResolutionFailureKind.removeCopy }
        }
        try move(.complete)
    }

    func createdArchive(at url: URL) throws {
        guard url.lastPathComponent == record.archiveName else { throw ResolutionFailureKind.archive }
        record.archiveFolder = try FolderIdentity(url)
        try persist()
    }

    func sealedArchive(accountDigest: String?) throws {
        guard let accountDigest else { throw ResolutionFailureKind.reviewChanged }
        record.accountDigest = accountDigest
        let entry = try stack.resolutionArchive(record)
        guard let sql = record.sqlLocation(layout) else { throw ResolutionFailureKind.verification }
        archive = entry
        record.archiveSQLHash = try fileDigest(sql).sha256
        record.archiveMembers = entry.manifest?.members
        guard record.verifySQL(sql) == true else { throw ResolutionFailureKind.verification }
        try move(.archived)
        progress(.detaching)
    }

    func beforeDrop(_ step: DeletionStep, database: Database, verify: () throws -> Void) throws {
        // A failed ownership/SQL recheck must also suppress compensation into
        // what may now be another owner's schema.
        do {
            #if DEBUG
            try stack.deletionCheckpoint?("before-\(step.rawValue)")
            #endif
            if step == .database {
                guard let facts else { throw ResolutionFailureKind.reviewChanged }
                try checkSpace()
                try database.requireBackupDatabaseQuiet(record.oldSchema)
                try recheck(facts)
                oldPassword = try decodeUniqueRecord(Accounts.self, from: layout.account).sites[record.siteID]
                guard oldPassword != nil else { throw ResolutionFailureKind.reviewChanged }
                try verify()
                try move(.detaching)
                record.oldDBPresent = nil
                try persist()
            }
            let store = try shared()
            try stack.requireNoResolution(store.site, allowing: record)
            if record.oldSchema != record.newSchema { try database.requireResolutionDestination(record.newSchema) }
            let hash = try stack.reviewedAccountHash(record.siteID, schema: record.oldSchema, digest: record.connectionHash)
            if step == .account {
                try verify()
                let result = try database.databaseAdminQuery("""
                    SELECT COUNT(*) FROM mysql.user WHERE User = '\(record.oldSchema)' AND Host = 'localhost'
                        AND plugin = 'mysql_native_password' AND authentication_string = '\(hash)';
                    """)
                guard result.ok, result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1",
                      try database.serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(record.oldSchema)'") == "0"
                else { throw ResolutionFailureKind.reviewChanged }
            }
            guard let archive, record.archiveFolder == (try FolderIdentity(archive.location)),
                  try decodeUniqueRecord(Accounts.self, from: layout.account).sites[record.siteID] == oldPassword
            else { throw ResolutionFailureKind.reviewChanged }
            fallback = .detach
        } catch {
            #if DEBUG
            if error is DeletionInterruption || error is ResolutionInterruption { throw DeletionInterruption() }
            #endif
            detachBlocker = error as? StartBlocker
            fallback = error as? ResolutionFailureKind ?? .reviewChanged
            throw CreationMismatch(cause: .planChanged)
        }
    }

    func checkCompensation() throws {
        record.oldDBPresent = nil
        _ = try shared()
        _ = try stack.resolutionArchive(record)
        _ = try stack.reviewedAccountHash(record.siteID, schema: record.oldSchema, digest: record.connectionHash)
    }

    func afterDrop(_ step: DeletionStep, database: Database, site: Site) throws {
        do {
            if step == .database {
                guard try !database.contains(site) else { throw CreationMismatch(cause: .planChanged) }
                record.oldDBPresent = false
                try persist()
            } else {
                if record.newSchema != record.oldSchema { try database.requireUnusedSchema(record.oldSchema) }
                try database.requireResolutionDestination(record.newSchema)
            }
            #if DEBUG
            try stack.deletionCheckpoint?("after-\(step.rawValue)")
            #endif
        } catch {
            #if DEBUG
            if error is DeletionInterruption { throw error }
            #endif
            detachBlocker = error as? StartBlocker
            throw CreationMismatch(cause: .planChanged)
        }
    }

    private func restoreAndStart() throws {
        if !record.newDBRestored {
            progress(.restoring)
            try move(.restoring)
        } else { progress(.configuring) }
        let store = try shared()
        try stack.checkResolutionJournals(record, store: store)
        try stack.requireRegisteredDatabase(store.settings)
        var previous = try stack.publicationState()
        let running = owned(try stack.verifiedStopRecord("apache")) != nil
        guard !running || previous.currentMode == .site else { throw StartBlocker.published }
        let published = previous.sites.contains(record.siteID)
        if published {
            // Publication can commit before the .started checkpoint. Only our
            // restored .starting record may claim this publication.
            guard record.phase == .starting, record.newDBRestored, previous.currentMode == .site else {
                throw StartBlocker.published
            }
            try checkState(store)
            previous.sites.remove(record.siteID)
        }
        let peers = try SiteRegistry(store.settings).sites.filter { previous.sites.contains($0.id) }
        do {
            let healthy = try published && publicationHealthy(store)
            if !healthy {
                try stack.startLocked(site: record.siteID, expected: store.site, resolution: self)
                if published, try !publicationHealthy(store) { throw ResolutionFailureKind.start }
            }
        } catch {
            if drained, running, !previous.sites.isEmpty {
                do {
                    try stack.republishResolutionPeers(previous, reviewed: peers, settings: store.settings)
                    peersRepublished = true
                } catch { peersRepublished = false }
            }
            throw error
        }
        guard try stack.publicationState().sites.contains(record.siteID) else { throw ResolutionFailureKind.start }
        try checkState(store)
        record.started = true
        try move(.started)
    }

    private func publicationHealthy(_ store: GenerationStore) throws -> Bool {
        let settings = store.settings
        let database = Database(settings: settings, layout: layout)
        guard owned(try stack.verifiedStopRecord("apache")) != nil, stack.healthy("apache", settings),
              try database.verifiedDatadir(allowStopped: true) != nil, try database.checkedPing() else { return false }
        if let php = store.site.php {
            guard stack.healthy("php-fpm-\(php)", settings),
                  stack.siteVersion(store.site, settings)?.hasPrefix(php + ".") == true else { return false }
        }
        try checkStart(store, database: database)
        try store.checkOwnership { try database.contains(store.site) }
        let active = try stack.publicationState()
        let publication = Publication([store.site], settings: settings, available: Set(stack.installations(settings).keys))
        return active.currentMode == .site && active.sites.contains(record.siteID) &&
            active.recordedError(for: record.siteID) == nil && publication.sites.contains(store.site)
    }

    private func checkState(_ store: GenerationStore) throws {
        let state = try store.state()
        let connection = siteConfig(record.siteID, layout: layout)
        guard let hash = record.preparedConnectionHash, try fileDigest(connection).sha256 == hash,
              state.creationId == record.newCreationID, state.database == record.newSchema,
              state.generation == record.head.id, state.pending == nil else { throw ResolutionFailureKind.start }
        _ = try stack.reviewedAccountHash(record.siteID, schema: record.newSchema, digest: hash)
    }

    func checkStart(_ store: GenerationStore, database: Database) throws {
        guard try shared().site == store.site, try !stack.hasManagedSaveCandidate(store.site) else {
            throw ResolutionFailureKind.reviewChanged
        }
        if record.newDBRestored {
            try checkState(store)
            guard try database.contains(store.site) else { throw ResolutionFailureKind.start }
            try database.requireRestoredConnection(store.site)
        } else {
            try database.requireResolutionDestination(record.newSchema)
            if record.oldSchema != record.newSchema { try database.requireUnusedSchema(record.oldSchema) }
            guard entryIsMissing(store.stateFile) else { throw ResolutionFailureKind.restore }
            let connection = siteConfig(record.siteID, layout: layout)
            let password = try decodeUniqueRecord(Accounts.self, from: layout.account).sites[record.siteID]
            if let password {
                let text = database.connectionSettings(schema: record.newSchema, password: password)
                guard record.preparedConnectionHash == SiteBackupArchive.digest(Data(text.utf8))
                else { throw ResolutionFailureKind.restore }
            }
            if !entryIsMissing(connection) {
                try requirePrivateFile(connection, mode: 0o600, type: S_IFREG)
                guard let hash = record.preparedConnectionHash, try fileDigest(connection).sha256 == hash
                else { throw ResolutionFailureKind.restore }
                // Retire only the exact generated PHP so the normal ownership check
                // still sees an empty destination. The matching account can be reused.
                guard unlink(connection.path) == 0 else { throw ResolutionFailureKind.restore }
            }
            if password == nil, record.preparedConnectionHash != nil {
                record.preparedConnectionHash = nil
                try persist()
            }
        }
    }

    func requireDecision(_ decision: GenerationHistory.Decision) throws {
        guard decision == (record.newDBRestored ? .local : .restore(record.head.id)) else {
            throw ResolutionFailureKind.reviewChanged
        }
    }

    func checkInput(_ generation: Generation) throws {
        guard record.head.matches(generation), generation.creationId == record.newCreationID,
              generation.site == record.siteID, generation.database == record.newSchema,
              try shared().verified(record.head.id) == generation else { throw ResolutionFailureKind.invalidHead }
    }

    // Commit the digest of the exact generated PHP (including the random
    // credential) before either file or the candidate SQL account can change.
    func planCredentials(_ text: String) throws {
        let hash = SiteBackupArchive.digest(Data(text.utf8))
        if let expected = record.preparedConnectionHash {
            guard expected == hash else { throw ResolutionFailureKind.restore }
        } else {
            record.preparedConnectionHash = hash
            try persist()
        }
        try fault(.credentialIntent)
    }

    func writeConnection(_ text: String, to file: URL) throws {
        let data = Data(text.utf8)
        guard let hash = record.preparedConnectionHash, SiteBackupArchive.digest(data) == hash else {
            throw ResolutionFailureKind.restore
        }
        if entryIsMissing(file) {
            let temp = layout.config.appending(path: ".connection-\(UUID())")
            try writePrivateFile(data, to: temp)
            defer { unlink(temp.path) }
            guard renamex_np(temp.path, file.path, UInt32(RENAME_EXCL)) == 0 else { throw ResolutionFailureKind.restore }
        }
        try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
        guard try fileDigest(file).sha256 == hash else { throw ResolutionFailureKind.restore }
        _ = try stack.reviewedAccountHash(record.siteID, schema: record.newSchema, digest: hash)
        try fault(.connectionFile)
    }

    func beforeExchange(_ store: GenerationStore) throws {
        try fault(.beforeExchange)
        guard try shared().site == store.site, entryIsMissing(store.stateFile),
              let hash = record.preparedConnectionHash,
              try fileDigest(siteConfig(record.siteID, layout: layout)).sha256 == hash,
              try ResolutionJournal.read(record.file(layout), layout: layout) == record,
              record.oldDBPresent == false else { throw ResolutionFailureKind.reviewChanged }
        try checkDetachedArchive()
        _ = try stack.reviewedAccountHash(record.siteID, schema: record.newSchema, digest: hash)
    }

    private func checkDetachedArchive() throws {
        guard record.archiveMembers != nil, record.archiveSQLHash != nil,
              record.pendingName.map({ entryIsMissing(layout.staging.appending(path: $0)) }) ?? true
        else { throw ResolutionFailureKind.verification }
        _ = try stack.resolutionArchive(record)
    }

    func didRestore(_ store: GenerationStore) throws {
        try checkState(store)
        record.newDBRestored = true
        try move(.restored)
        progress(.configuring)
    }

    func willStart(_ store: GenerationStore) throws {
        try checkState(store)
        guard try shared().site == store.site else { throw ResolutionFailureKind.start }
        progress(.starting)
        try move(.starting)
    }

    func checkPublication(_ publication: Publication) throws {
        let store = try shared()
        guard publication.sites.contains(store.site), record.newDBRestored else { throw ResolutionFailureKind.start }
        try checkState(store)
    }

    // A crash can precede either DROP's checkpoint or any of the local unlinks.
    // A surviving database is never dropped on replay, even if the dump still matches.
    private func finishDetach(_ store: GenerationStore, head: ResolutionHead?) throws -> Bool {
        progress(.detaching)
        let old = Site(id: record.siteID, name: record.siteID, path: record.siteID, kind: .php,
                       database: record.oldSchema, creationId: record.oldCreationID)
        let connection = siteConfig(record.siteID, layout: layout)
        var files = [(store.stateFile, record.stateHash), (connection, record.connectionHash)]
        if let name = record.pendingName, let hash = record.pendingHash {
            files.append((layout.staging.appending(path: name), hash))
        }
        func recheck() throws {
            guard !record.started, !record.newDBRestored, record.preparedConnectionHash == nil,
                  try record.store(stack).site == store.site, try ResolutionHead(store) == head,
                  try ResolutionJournal.read(record.file(layout), layout: layout) == record,
                  try !store.otherLocalSiteUses(record.oldSchema), try !store.otherLocalSiteUses(record.newSchema),
                  try !stack.publicationState().sites.contains(record.siteID),
                  try !stack.hasManagedSaveCandidate(store.site) else { throw ResolutionFailureKind.reviewChanged }
            try stack.checkResolutionJournals(record, store: store)
            _ = try stack.resolutionArchive(record)
            guard record.verifySQL(record.sqlLocation(layout)) == true else { throw ResolutionFailureKind.verification }
            for (file, hash) in files where !entryIsMissing(file) {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
                      try fileDigest(file).sha256 == hash else { throw ResolutionFailureKind.reviewChanged }
            }
        }
        try stack.requireRegisteredDatabase(store.settings)
        try stack.requireSnapshotStopped()
        try recheck()
        if let name = record.pendingName, let hash = record.pendingHash {
            let pending = layout.staging.appending(path: name)
            try store.requireExclusivePending(String(name.dropLast(7)), excludingOwnState: true)
            if !entryIsMissing(pending) { try store.verifyPendingPayload(pending, sha256: hash) }
        }
        return try stack.withBackupDatabase(old, settings: store.settings) { database in
            guard let db = database else { throw ResolutionFailureKind.services }
            let exists = try db.contains(old)
            let account = try db.accountExists(record.oldSchema)
            let password = try decodeUniqueRecord(Accounts.self, from: layout.account).sites[record.siteID]
            let credential = try password.map { _ in
                guard files.allSatisfy({ !entryIsMissing($0.0) }) else { throw ResolutionFailureKind.reviewChanged }
                return try stack.reviewedAccountHash(record.siteID, schema: record.oldSchema, digest: record.connectionHash)
            }
            if exists || account {
                guard let hash = credential else { throw ResolutionFailureKind.reviewChanged }
                try db.requireBackupDatabaseQuiet(record.oldSchema)
                try recheck()
                try stack.reviewSchemas(store.settings, local: record.oldSchema, destination: record.newSchema,
                                        hash: hash, using: db, databasePresent: exists)
                guard let definition = try db.deletionAccountSQL(record.oldSchema) else {
                    throw ResolutionFailureKind.reviewChanged
                }
                if let digest = record.accountDigest {
                    guard SiteBackupArchive.digest(Data(definition.utf8)) == digest else {
                        throw ResolutionFailureKind.reviewChanged
                    }
                } else {
                    // Old journals have no evidence of the original grants. Never
                    // adopt the account observed during recovery as that evidence.
                    let lines = definition.components(separatedBy: ";\n")
                    guard lines.count == 3,
                          lines[0].hasSuffix(" IDENTIFIED BY PASSWORD '\(hash)'"),
                          lines[1].hasPrefix("GRANT USAGE ON *.* TO "),
                          lines[2].hasPrefix("GRANT ALL PRIVILEGES ON "), !lines[2].contains(" WITH ")
                    else { throw ResolutionFailureKind.reviewChanged }
                }
                if exists {
                    guard record.oldDBPresent != false, let sql = record.sqlLocation(layout),
                          try db.matchesDeletionDump(old, backup: sql, in: layout.staging, verify: recheck)
                    else { throw ResolutionFailureKind.reviewChanged }
                    return false
                }
                guard record.oldDBPresent != true, try !db.contains(old) else { throw ResolutionFailureKind.reviewChanged }
                try db.dropAccount(record.oldSchema)
            }
            guard record.oldDBPresent != true else { throw ResolutionFailureKind.reviewChanged }
            try db.requireResolutionDestination(record.oldSchema)
            if record.oldSchema != record.newSchema { try db.requireResolutionDestination(record.newSchema) }
            try recheck()
            if let password { try db.forgetCredentials(for: record.siteID, matching: password) }
            for (file, hash) in files where !entryIsMissing(file) {
                guard try fileDigest(file).sha256 == hash, unlink(file.path) == 0 else { throw ResolutionFailureKind.detach }
            }
            return true
        }
    }

    func resume(_ status: UnresolvedResolution) throws {
        progress(.checking)
        if record.phase == .detaching || (status.nextAction == .closeRecord && record.newDBRestored && !record.started) {
            guard let digest = status.reviewedRegistry else { throw ResolutionFailureKind.reviewChanged }
            try stack.requireDatabaseAdminReleased()
            var reviewed = record
            reviewed.registrySHA256 = digest
            let store = try reviewed.store(stack)
            try stack.checkResolutionJournals(record, store: store)
            guard try !store.otherLocalSiteUses(record.oldSchema), try !store.otherLocalSiteUses(record.newSchema),
                  try ResolutionHead(store) == status.currentHead else { throw ResolutionFailureKind.reviewChanged }
            if record.phase == .detaching {
                if status.registrationChanged {
                    record = reviewed
                    try persist()
                }
                let detached = try finishDetach(store, head: status.currentHead)
                _ = try stack.resolutionArchive(record, keeping: true)
                if !detached { return }
                record.oldDBPresent = false
                try move(.detached)
            } else {
                // A newer shared head cannot authorize replacing an already restored database.
                guard record.oldDBPresent == false, !record.started, status.currentHead != record.head,
                      try !stack.publicationState().sites.contains(record.siteID) else { throw ResolutionFailureKind.reviewChanged }
                try checkDetachedArchive()
                try checkState(store)
                try stack.requireRegisteredDatabase(store.settings)
                try stack.withBackupDatabase(store.site, settings: store.settings) { database in
                    guard let database, try database.contains(store.site) else { throw ResolutionFailureKind.reviewChanged }
                    try database.requireRestoredConnection(store.site)
                    if record.oldSchema != record.newSchema { try database.requireResolutionDestination(record.oldSchema) }
                }
                try checkState(store)
                guard try reviewed.store(stack).site == store.site, try ResolutionHead(store) == status.currentHead
                else { throw ResolutionFailureKind.reviewChanged }
                _ = try stack.resolutionArchive(record, keeping: true)
                return
            }
        }
        if record.choice == .deleteAndUseNew, record.archiveSQLHash != nil, status.archiveSQL != nil,
           status.nextAction == .closeRecord || status.nextAction == .keepCopyAndClose,
           record.phase != .removingCopy, record.phase != .complete {
            _ = try stack.resolutionArchive(record, keeping: true)
        }
        switch status.nextAction {
        case .closeRecord, .keepCopyAndClose:
            try stack.retainInterruptedCopy(record)
            if !record.started {
                let state = layout.state.appending(path: "\(record.siteID).json")
                let settings = try stack.settings()
                let old = Site(id: record.siteID, name: record.siteID, path: record.siteID, kind: .php,
                               database: record.oldSchema, creationId: record.oldCreationID)
                try stack.requireRegisteredDatabase(settings)
                guard record.oldDBPresent == true, try fileDigest(state).sha256 == record.stateHash,
                      try fileDigest(siteConfig(record.siteID, layout: layout)).sha256 == record.connectionHash,
                      try stack.localDatabaseExists(old, in: settings) else { throw ResolutionFailureKind.reviewChanged }
                _ = try stack.reviewedAccountHash(record.siteID, schema: record.oldSchema, digest: record.connectionHash)
            }
            return
        case .restoreAndStart, .confirmChangedHead, .start:
            guard let digest = status.reviewedRegistry else { throw ResolutionFailureKind.reviewChanged }
            var reviewed = record
            reviewed.registrySHA256 = digest
            let store = try reviewed.store(stack)
            try stack.checkResolutionJournals(record, store: store, allowOwnRestore: true)
            try checkDetachedArchive()
            guard try !store.otherLocalSiteUses(record.oldSchema), try !store.otherLocalSiteUses(record.newSchema),
                  try ResolutionHead(store) == status.currentHead else { throw ResolutionFailureKind.reviewChanged }
            if status.registrationChanged {
                record = reviewed
                try persist()
            }
            _ = try stack.resolutionArchive(record, keeping: true)
            try stack.requireDatabaseAdminReleased()
            if let entry = try stack.restoreEntry(id: record.siteID) {
                guard record.owns(entry.record) else {
                    throw ResolutionFailureKind.restore
                }
                try stack.recover(entry.record, file: entry.file, resolution: record)
            }
            if !record.newDBRestored, !entryIsMissing(store.stateFile) {
                guard record.phase == .restoring else { throw ResolutionFailureKind.restore }
                try didRestore(store)
            }
            if status.nextAction == .confirmChangedHead {
                guard let head = status.currentHead, !record.newDBRestored else { throw ResolutionFailureKind.reviewChanged }
                record.head = head
            }
            if !record.newDBRestored {
                try checkSpace()
                try preflight(shared())
            }
            try restoreAndStart()
            // Continuations never retire a copy, even after a later successful start.
            try move(.complete)
        default: throw ResolutionFailureKind.journal
        }
    }

    // Logical file bytes, without credit for sparse files, APFS clones or
    // deletion. Refuse links, cross-volume layouts and arithmetic overflow.
    static func requiredBytes(old: UInt64, datadir: UInt64, compressed: UInt64) throws -> UInt64 {
        guard old <= UInt64.max / 2, compressed <= UInt64.max / 10 else { throw ResolutionFailureKind.spaceUnknown }
        let subtotal = try sum(try sum(old * 2, datadir), compressed * 10)
        return try sum(subtotal, max(512 * 1024 * 1024, subtotal / 10 + (subtotal % 10 == 0 ? 0 : 1)))
    }

    private static func sum(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw ResolutionFailureKind.spaceUnknown }
        return value
    }

    private func checkSpace() throws {
        fallback = .permissions
        for path in [layout.backups, layout.state, layout.data.deletingLastPathComponent()] {
            try requirePrivateFile(path, mode: 0o700, type: S_IFDIR)
            guard access(path.path, W_OK | X_OK) == 0 else { throw ResolutionFailureKind.permissions }
        }
        let probe = layout.backups.appending(path: ".space-\(record.operationID)")
        let fd = open(SiteBackupArchive.noFollowPath(probe), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw ResolutionFailureKind.permissions }
        close(fd)
        guard unlink(probe.path) == 0 else { throw ResolutionFailureKind.permissions }
        fallback = .spaceUnknown
        let device = try FolderIdentity(layout.root).device
        for folder in [layout.backups, layout.state, layout.staging, layout.data] {
            guard try FolderIdentity(folder).device == device else { throw ResolutionFailureKind.spaceUnknown }
        }
        func size(_ url: URL) throws -> UInt64 {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_dev == device else { throw ResolutionFailureKind.spaceUnknown }
            if info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 { return UInt64(info.st_size) }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw ResolutionFailureKind.spaceUnknown }
            return try fs.contentsOfDirectory(atPath: url.path).reduce(0) {
                try Self.sum($0, size(url.appending(path: $1)))
            }
        }
        var old: UInt64 = 0
        if record.oldDBPresent == true {
            let name = record.oldSchema.replacingOccurrences(of: "-", with: "@002d")
            let folder = layout.data.appending(path: name)
            try requireRealDirectory(folder)
            old = try size(folder)
        }
        let required = try Self.requiredBytes(old: old, datadir: size(layout.data), compressed: record.head.dumpSize)
        guard let free = try fs.attributesOfFileSystem(forPath: layout.root.path)[.systemFreeSize] as? NSNumber else {
            throw ResolutionFailureKind.spaceUnknown
        }
        var available = free.uint64Value
        #if DEBUG
        available = stack.resolutionFreeSpace?() ?? available
        #endif
        guard available >= required else { throw ResolutionFailureKind.insufficientSpace }
    }
}
