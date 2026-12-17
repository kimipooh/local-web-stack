import Darwin
import Foundation

// Observe recovery records once per refresh, including records from another
// site using the same schema. An unreadable owner cannot safely be excluded.
struct StartJournals {
    let restores: RecoveryFiles<RestoreTransaction>
    let deletions: RecoveryFiles<DeletionRecord>
    private let full: [Site?]
    private let resolutions: [ResolutionJournal]?

    init(_ stack: LocalStack, allowing owner: ResolutionJournal? = nil) throws {
        restores = try stack.restoreFiles()
        deletions = try stack.deletionFiles()
        let names = try fs.contentsOfDirectory(atPath: stack.layout.state.path)
        full = names.filter { $0.hasPrefix(".full-restore-") }.map { name in
            let file = stack.layout.state.appending(path: name)
            guard let record = try? decodeUniqueRecord(BackupRestoreJournal.self, from: file),
                  (try? stack.backupJournal(record.site.id).lastPathComponent) == name else { return nil }
            return record.site
        }
        resolutions = try? stack.resolutionRecords().filter { $0 != owner }
    }

    func blockers(for site: Site, local: String?, reviewing: Bool = false) -> [StartBlocker] {
        let schemas = Set([site.database, local].compactMap { $0 })
        func conflicts(_ id: String?, _ database: String?) -> Bool {
            reviewing || id == nil || site.id == id || database.map(schemas.contains) == true
        }
        var result: [StartBlocker] = []
        if resolutions?.contains(where: { conflicts($0.siteID, $0.oldSchema) || conflicts($0.siteID, $0.newSchema) }) != false { result.append(.interruptedResolution) }
        if full.contains(where: { conflicts($0?.id, $0?.database) }) { result.append(.interruptedFullRestore) }
        if !restores.problemMessages.isEmpty || restores.entries.contains(where: { conflicts($0.record.site, $0.record.state.database) }) {
            result.append(.interruptedRestore)
        }
        if !deletions.problemMessages.isEmpty || deletions.entries.contains(where: { conflicts($0.record.siteID, $0.record.database) }) {
            result.append(.interruptedDeletion)
        }
        return result
    }
}

extension GenerationHistory {
    // Never apply the earlier site's local generation or branch selection to the new history.
    var recreationBlockers: [StartBlocker] {
        var reasons = scanIssues.map(\.kind)
        if !staleUploads.isEmpty { reasons.append(.syncIncomplete) }
        if unexpectedFiles.count != staleUploads.count || !awaitingRemoval.isEmpty { reasons.append(.invalidHistory) }
        if heads.count > 1 { reasons.append(.multipleHeads) }
        if heads.isEmpty && reasons.isEmpty { reasons.append(.noHead) }
        return StartBlocker.ordered(reasons)
    }
}

extension GenerationStore {
    func startBlockers(state: GenerationState?, history: GenerationHistory?, ownershipError: Error?,
                       observed: Bool?, journals: StartJournals, sites: [Site]) -> [StartBlocker] {
        var reasons = journals.blockers(for: site, local: state?.database)
        let interrupted = !reasons.isEmpty
        let schemas = [site.database, state?.database].compactMap { $0 }
        if sites.contains(where: { $0.id != site.id && $0.database.map(schemas.contains) == true }) {
            reasons.append(.sharedDatabase)
        }

        if let mismatch = ownershipError as? CreationMismatch {
            if case .differentCreations(let local, let shared) = mismatch.cause {
                // Preserve readable facts even when an interruption takes precedence.
                if !interrupted, state?.creationId == local, site.creationId == shared {
                    reasons.append(mismatch.cause)
                }
                if let history { reasons += history.recreationBlockers }
                if let state {
                    if state.unsaved { reasons.append(.unsaved) }
                    if state.database.map(validDatabase) != true { reasons.append(.unknownOrigin) }
                    if !pendingIsVerified(state) { reasons.append(.invalidPending) }
                }
            } else {
                reasons.append(mismatch.cause)
            }
        } else if ownershipError != nil { reasons.append(.unknownOrigin) }
        if site.database != nil {
            if state == nil { reasons.append(.unreadableState) }
            if history == nil { reasons.append(.syncIncomplete) }
            if state?.pending != nil { reasons.append(.pendingDump) }
            if let history {
                if let state, ownershipError == nil {
                    reasons += history.assessment(state, databaseExists: observed ?? (state.generation != nil || state.unsaved)).blockers
                    if history.hasForeignGenerations { reasons.append(.foreignGeneration) }
                } else { reasons += history.blockingIssues.map(\.kind) }
            }
        }
        return reasons
    }
}

extension Generation {
    func belongs(to id: String, state: GenerationState) -> Bool {
        site == id && database == state.database && creationId != nil && creationId == state.creationId &&
            UUID(uuidString: self.id) != nil && parent == state.generation && parent != self.id &&
            complete && size > 0 && matches(sha256, #"^[0-9a-f]{64}\z"#)
    }
}

extension LocalStack {
    private func withReviewAdminLock<T>(_ body: () throws -> T) throws -> T {
        let file = layout.root.appending(path: ".db-admin.lock")
        if entryIsMissing(file) {
            do { return try observingDatabaseLocks([file]) { _ in try body() } }
            catch is DatabaseObservationBusy { throw LocalLockTimeout() }
        }
        return try withLocalLock(at: file, deadline: .now, existingOnly: true, body)
    }
}

package struct RecreationEligibility: Sendable {
    package let reasons: [StartBlocker]
    package var eligible: Bool { reasons.isEmpty }
}

// Copies of a review share the same single-use token. No confirmation file,
// credentials or journal is created. Execution must re-check the returned facts.
package final class RecreationToken: @unchecked Sendable {
    struct Facts: Sendable {
        let target: BackupSiteReview
        let registrySHA256: String
        let rowSHA256: String
        let localCreationID: UUID
        let sharedCreationID: UUID
        let plan: LocalArchivePlan
        let headID: String
        let manifestSHA256: String
        let manifestSize: UInt64
        let dumpSHA256: String
        let dumpSize: UInt64
    }

    private let lock = NSLock()
    private var value: Facts?

    fileprivate init(_ facts: Facts) { value = facts }

    func consume() throws -> Facts {
        try lock.withLock {
            guard let value else { throw StartBlocker.planChanged }
            self.value = nil
            return value
        }
    }

    package func discard() { lock.withLock { value = nil } }
}

package struct RecreationReview: Sendable {
    package let comparison: RecreationComparison
    package let optionA: RecreationEligibility
    package let optionB: RecreationEligibility
    package let token: RecreationToken?
    package var confirmed: Bool { token != nil }

    fileprivate init(_ comparison: RecreationComparison, problems: [StartBlocker], risks: [StartBlocker],
                     facts: RecreationToken.Facts? = nil) {
        self.comparison = comparison
        let common = facts == nil && problems.isEmpty ? [.unverifiedIdentity] : problems
        optionA = RecreationEligibility(reasons: StartBlocker.ordered(common))
        optionB = RecreationEligibility(reasons: StartBlocker.ordered(common + risks))
        token = common.isEmpty ? facts.map(RecreationToken.init) : nil
    }
}

extension GenerationStore {
    // A deletion UUID is not stored locally. Never select by date, prefix, or
    // by the first directory found. Even a partial second candidate is ambiguous.
    func appliedManifest(_ state: GenerationState) throws -> Generation? {
        guard let id = state.generation, matches(id, #"^[A-Za-z0-9][A-Za-z0-9_-]{0,79}\z"#),
              let creation = state.creationId, let database = state.database, validDatabase(database) else { return nil }
        let old = Site(id: site.id, name: site.name, path: site.path, kind: site.kind,
                       database: database, php: site.php, creationId: creation)
        let store = GenerationStore(site: old, settings: settings, layout: layout)
        let deleted = settings.sharedRoot.appending(path: "deleted-site-generations")
        try requireRealDirectory(settings.dumps)
        try requireRealDirectory(folder, mayBeMissing: true)
        try requireRealDirectory(deleted, mayBeMissing: true)
        var folders = entryIsMissing(folder) ? [] : [folder]
        if !entryIsMissing(deleted) {
            let uuid = #"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"#
            for name in try fs.contentsOfDirectory(atPath: deleted.path)
                where matches(name, "^\(site.id)-\(uuid)(?:-\(uuid))?\\z") {
                let candidate = deleted.appending(path: name)
                try requireRealDirectory(candidate)
                folders.append(candidate)
            }
        }
        var matched: Generation?
        for directory in folders {
            let names = try fs.contentsOfDirectory(atPath: directory.path)
            let manifest = "\(id).json", dump = "\(id).sql.gz"
            let files = names.filter { $0.hasPrefix(id + ".") || $0.hasPrefix("." + id + ".") }
            guard !files.isEmpty else { continue }
            guard matched == nil, Set(files) == [manifest, dump] else { return nil }
            let file = directory.appending(path: manifest)
            let bytes = try SiteBackupArchive.input(file).readToEnd() ?? Data()
            try requireUniqueJSONKeys(bytes)
            let record = try store.verified(id, in: directory)
            guard record.creationId == creation, record.database == database,
                  try fileDigest(file).sha256 == SiteBackupArchive.digest(bytes) else { return nil }
            matched = record
        }
        return matched
    }

    // The only missing manifest must be for the already moved, byte-identical pending dump.
    func canRetryPending(_ state: GenerationState) -> Bool {
        guard let pending = state.pending, state.creationId == site.creationId, state.database == site.database,
              pending.belongs(to: site.id, state: state), pending.product == "MariaDB",
              matches(pending.id, #"^[a-f0-9-]{36}\z"#),
              (try? pendingIsReferenced(pending.id, excludingOwnState: true)) == false,
              entryIsMissing(staged(pending.id)) || pendingIsVerified(state),
              !entryIsMissing(archive(pending.id)),
              let history = try? scan(resuming: pending), history.scanIssues.isEmpty,
              history.unexpectedFiles.allSatisfy({ history.staleUploads.contains($0) && $0.hasSuffix(".upload.manifest") }),
              history.awaitingRemoval.isEmpty,
              history.records[pending.id] == nil else { return false }
        return (try? history.checkSnapshot(state: state, supersedes: pending.supersedes ?? [])) != nil
    }

    func pendingIsVerified(_ state: GenerationState, full: Bool = false) -> Bool {
        guard let pending = state.pending else { return true }
        guard pending.belongs(to: site.id, state: state), pending.product == "MariaDB",
              (try? pendingIsReferenced(pending.id, excludingOwnState: true)) == false,
              let digest = try? fileDigest(staged(pending.id)) else { return false }
        guard digest.size == pending.size, digest.sha256 == pending.sha256 else { return false }
        if !full { return true }
        return (try? verifyPendingPayload(staged(pending.id), sha256: pending.sha256)) != nil
    }

    // Active review and final retirement only. Never expand data during a dashboard refresh.
    func verifyPendingPayload(_ file: URL, sha256: String) throws {
        try requirePrivateFile(layout.staging, mode: 0o700, type: S_IFDIR)
        let work = layout.staging.appending(path: UUID().uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw StartBlocker.invalidPending }
        defer { try? removeIfPresent(work) }
        let packed = work.appending(path: "pending.sql.gz")
        let sql = work.appending(path: "pending.sql")
        guard try fs.contentsOfDirectory(atPath: layout.staging.path).contains(file.lastPathComponent) else {
            throw StartBlocker.invalidPending
        }
        try fs.copyItem(at: file, to: packed)
        guard try fileDigest(packed).sha256 == sha256,
              command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", packed.path],
                      timeout: 180, outputFile: sql).ok else { throw StartBlocker.invalidPending }
        try checkDumpTrailer(sql)
    }
}

extension GenerationState {
    // If only save flags are unreadable, an archive can still preserve the
    // entire database and the original state. Never infer a clean state.
    static func forReview(_ data: Data) throws -> (value: Self, saveStateKnown: Bool) {
        try requireUniqueJSONKeys(data)
        let decoder = JSONDecoder()
        if let value = try? decoder.decode(Self.self, from: data) { return (value, true) }
        struct OwnershipAndDump: Decodable {
            let creationId: UUID?
            let database: String?
            let generation: String?
            let pending: Generation?
        }
        let owner = try decoder.decode(OwnershipAndDump.self, from: data)
        return (Self(generation: owner.generation, unsaved: true, pending: owner.pending,
                     creationId: owner.creationId, database: owner.database), false)
    }

    func deletionRisks(saveFailed: Bool) -> [StartBlocker] {
        var reasons: [StartBlocker] = []
        if unsaved { reasons.append(.unsaved) }
        if pending != nil { reasons.append(.pendingDump) }
        if pendingWhilePublished == true { reasons.append(.pendingWhilePublished) }
        if selectedHistory != nil { reasons.append(.branchChoice) }
        if saveFailed { reasons.append(.saveFailure) }
        return reasons
    }
}

extension LocalArchivePlan {
    func recreationProblem(database expected: String) -> StartBlocker? {
        guard journalOnly != true else { return .interruptedRestore }
        switch retention {
        case .sharedDatabase?: return .sharedDatabase
        case .invalidConnection?: return .invalidConnection
        case .none?: return database == expected ? nil : .databaseMismatch
        case .legacyRestore?, .rollbackCopyRemoved?: return .interruptedRestore
        case .ambiguousDatabase?, nil: return .unknownOrigin
        }
    }
}

extension LocalStack {
    // Active, user-requested review. Never call ownedState, recover, identify,
    // remember a plan, or prepare a database here.
    package func reviewRecreation(id: String, retryingSave: Bool = false) throws -> RecreationReview {
        do {
            return try withReviewAdminLock {
                let file = layout.root.appending(path: ".lock")
                let hadLock = !entryIsMissing(file)
                return try withLocalLock(at: file, deadline: .now, existingOnly: true) {
                    try reviewRecreationLocked(id: id, retryingSave: retryingSave, hadLock: hadLock)
                }
            }
        } catch is LocalLockTimeout { throw StartBlocker.busy }
    }

    func reviewRecreationLocked(id: String, retryingSave: Bool, hadLock: Bool,
                                allowing owner: ResolutionJournal? = nil) throws -> RecreationReview {
        guard let settings = try? settings(), !inside(settings.sharedRoot, layout.root),
              !inside(layout.root, settings.sharedRoot) else { throw StartBlocker.serviceUnavailable }
        guard let registryBytes = try? SiteBackupArchive.input(settings.sites).readToEnd(),
              (try? requireUniqueJSONKeys(registryBytes)) != nil,
              let registry = try? SiteRegistry(settings, snapshot: registryBytes, allowSharedDatabase: true),
              let index = registry.sites.firstIndex(where: { $0.id == id }),
              let row = try? registry.registration(at: index) else { throw StartBlocker.registrationChanged }
        let site = registry.sites[index]
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let history = try? store.scan()
        let local = try? SiteBackupArchive.input(store.stateFile).readToEnd()
        let saved = local.flatMap { try? GenerationState.forReview($0) }
        let state = saved?.value
        var comparison = RecreationComparison(site, state: state, history: history, saveStateKnown: saved?.saveStateKnown == true)
        if let state, let applied = try? store.appliedManifest(state) { comparison.applied = GenerationSummary(applied) }

        var problems = try StartJournals(self, allowing: owner).blockers(for: site, local: state?.database, reviewing: true)
        var risks: [StartBlocker] = []
        func refused(_ reason: StartBlocker) -> RecreationReview {
            RecreationReview(comparison, problems: problems + [reason], risks: risks)
        }
        if site.creationId == nil { problems.append(.missingSharedID) }
        if site.isLegacyCreation { problems.append(.legacyRegistration) }
        if state?.creationId == nil {
            problems.append(state == nil && !entryIsMissing(store.stateFile) ? .unreadableState : .missingLocalID)
            if let local, (try? JSONDecoder().decode(GenerationStore.Ownership.self, from: local))?.pending != nil {
                problems.append(.invalidPending)
            }
        }
        guard let local, let state, let old = state.creationId, let new = site.creationId else {
            return RecreationReview(comparison, problems: problems, risks: [.unknownSaveState])
        }
        if old == new { problems.append(.sameCreation) }
        guard let schema = state.database, validDatabase(schema), let destination = site.database else {
            return refused(.unknownOrigin)
        }
        guard let active = try? publicationState() else { return refused(.serviceUnavailable) }
        risks = state.deletionRisks(saveFailed: retryingSave || active.saveFailed(id) == true)
        if active.saveFailed(id) == nil { risks.append(.unknownSaveState) }
        if saved?.saveStateKnown != true {
            risks.removeAll { $0 == .unsaved }
            risks.append(.unknownSaveState)
        }
        if active.sites.contains(id) || (active.currentMode != .site && owned(readRecord("apache", layout)) != nil) {
            problems.append(.published)
        }
        if !store.pendingIsVerified(state, full: true) { problems.append(.invalidPending) }
        let schemas = Set([schema, destination])
        if registry.sites.contains(where: { $0.id != id && $0.database.map(schemas.contains) == true }) ||
            schemas.contains(where: { (try? store.otherLocalSiteUses($0)) != false }) {
            problems.append(.sharedDatabase)
        }
        if let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: schemas) {
            problems.append(blocker)
        }
        // Observe holds without retiring them or acknowledging writes.
        let marks = try? databaseSaveRegistrations()
        if marks?.contains(where: { schemas.contains($0.key) || $0.value.hasPrefix(id + ":") }) != false ||
            !entryIsMissing(databaseHoldFile) || (try? databaseAdminWebUses("stack")) != false {
            problems.append(.adminWrites)
        }
        if entryIsMissing(databaseRegistrationFile) { problems.append(.unregisteredDatadir) }
        else if (try? requireRegisteredDatabase(settings)) == nil { problems.append(.serviceUnavailable) }
        do { try requireSnapshotStopped() }
        catch let error as LocalWebError {
            if case .localized("health.unix-socket-path-too-long", _) = error.message {
                problems.append(.socketPathTooLong)
            } else { problems.append(.busy) }
        } catch { problems.append(.busy) }
        if let history { problems += history.recreationBlockers }
        else { problems.append(.syncIncomplete) }
        guard problems.isEmpty, let history, let head = history.heads.first.flatMap({ history.records[$0] }) else {
            return RecreationReview(comparison, problems: problems, risks: risks)
        }
        guard head.creationId == new else { return refused(.foreignGeneration) }
        guard head.product == "MariaDB" else { return refused(.invalidManifest) }
        guard hadLock else { return refused(.serviceUnavailable) }
        guard let target = try? BackupSiteReview(site: site, settings: settings),
              Publication([site], settings: settings, available: Set(installations(settings).keys)).problems.isEmpty,
              [settings.httpd, settings.client, settings.maria.appending(path: "bin/mariadb-dump")].allSatisfy({
                  fs.isExecutableFile(atPath: $0.path)
              }) else { return refused(.serviceUnavailable) }

        do {
            let plan = try archiveTarget(id: id, reviewingRecreation: true, allowing: owner).0
            if let problem = plan.recreationProblem(database: schema) { return refused(problem) }
            guard plan.registration == row, plan.stateHash == SiteBackupArchive.digest(local),
                  plan.pendingHash == state.pending?.sha256 else { return refused(.planChanged) }
            guard let connection = plan.connectionHash,
                  let hash = try? reviewedAccountHash(id, schema: schema, digest: connection) else {
                return refused(.invalidConnection)
            }
            let manifest = store.folder.appending(path: "\(head.id).json")
            let data = try SiteBackupArchive.input(manifest).readToEnd() ?? Data()
            guard (try? requireUniqueJSONKeys(data)) != nil,
                  try JSONDecoder().decode(Generation.self, from: data) == head else { return refused(.planChanged) }
            let facts = RecreationToken.Facts(target: target, registrySHA256: SiteBackupArchive.digest(registryBytes),
                rowSHA256: SiteBackupArchive.digest(row), localCreationID: old, sharedCreationID: new,
                plan: plan, headID: head.id, manifestSHA256: SiteBackupArchive.digest(data),
                manifestSize: UInt64(data.count), dumpSHA256: head.sha256, dumpSize: head.size)
            try reviewSchemas(settings, local: schema, destination: destination, hash: hash)
            guard try fileDigest(settings.sites).sha256 == facts.registrySHA256,
                  try fileDigest(manifest).sha256 == facts.manifestSHA256,
                  try fileDigest(store.stateFile).sha256 == plan.stateHash else { return refused(.planChanged) }
            return RecreationReview(comparison, problems: [], risks: risks, facts: facts)
        } catch let reason as StartBlocker { return refused(reason) }
        catch let mismatch as CreationMismatch { return refused(mismatch.cause) }
        catch { return refused(.serviceUnavailable) }
    }

    func reviewedAccountHash(_ id: String, schema: String, digest: String) throws -> String {
        let file = siteConfig(id, layout: layout)
        let accounts = try decodeUniqueRecord(Accounts.self, from: layout.account)
        guard let password = accounts.sites[id], matches(password, #"^[0-9a-f]{64}\z"#),
              try GenerationStore.connectionDatabase(file) == schema else { throw StartBlocker.invalidConnection }
        // Validate the generated connection without executing PHP or exposing its contents.
        let socket = layout.socket("mariadb").path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let expected = """
            <?php
            return [
                'socket' => '\(socket)',
                'database' => '\(schema)',
                'user' => '\(schema)',
                'password' => '\(password)',
            ];
            """
        guard SiteBackupArchive.digest(Data(expected.utf8)) == digest else { throw StartBlocker.invalidConnection }
        return try DatabaseAdminAccount.hash(password)
    }

    func reviewSchemas(_ settings: Settings, local: String, destination: String, hash: String,
                       using current: Database? = nil, databasePresent: Bool = true) throws {
        func inspect(_ database: Database) throws {
            let pattern = local.replacingOccurrences(of: "_", with: "\\_")
            let hex = pattern.utf8.map { String(format: "%02x", $0) }.joined()
            let owner = "BINARY User = '\(local)' AND BINARY Host = 'localhost'"
            let objects = local == destination ? Database.resolutionObjectGrantCount(local, excludingOwner: true) : "0"
            let result = try database.databaseAdminQuery("""
                SELECT (SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(local)'),
                       (SELECT COUNT(*) FROM mysql.user WHERE \(owner)
                           AND plugin = 'mysql_native_password' AND authentication_string = '\(hash)'),
                       (SELECT COUNT(*) FROM mysql.db WHERE \(owner) AND BINARY Db = UNHEX('\(hex)')),
                       (SELECT COUNT(*) FROM mysql.db WHERE ('\(local)' LIKE Db OR (\(owner)))
                           AND NOT (\(owner) AND BINARY Db = UNHEX('\(hex)'))) + \(objects);
                """)
            guard result.ok else { throw StartBlocker.serviceUnavailable }
            let values = result.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
            guard values.count == 4, values[0] == (databasePresent ? "1" : "0") else { throw StartBlocker.unknownOrigin }
            guard values[1] == "1", values[2] == "1" else { throw StartBlocker.invalidConnection }
            guard values[3] == "0" else { throw StartBlocker.sharedDatabase }
            if local != destination { try database.requireResolutionDestination(destination) }
        }

        try requireRegisteredDatabase(settings)
        if let current { return try inspect(current) }
        let database = Database(settings: settings, layout: layout)
        if try database.verifiedDatadir(allowStopped: true) != nil {
            try inspect(database)
        } else {
            try withStoppedDatabase(settings, inspect)
        }
    }
}
