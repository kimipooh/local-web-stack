import Darwin
import Foundation

struct BackupVerifierReservation: Codable, Equatable {
    let path: URL
    let directory: FolderIdentity
    var purpose: String? = nil
}

extension Database {
    func requireBackupDatabaseQuiet(_ schema: String) throws {
        guard validDatabase(schema) else { throw CreationMismatch() }
        let active = try serverValue("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND (BINARY USER='\(schema)' OR BINARY DB='\(schema)')")
        let scheduled = try serverValue("SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA='\(schema)' AND STATUS='ENABLED' AND @@global.event_scheduler='ON'")
        let engines = try serverValue("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='\(schema)' AND ENGINE IS NOT NULL AND ENGINE <> 'InnoDB' ORDER BY TABLE_NAME")
        guard active == "0", scheduled == "0", engines.isEmpty else {
            throw backupError("maintenance", engines.isEmpty ? schema : schema + "." + engines)
        }
    }

    func backupMetadata(_ schema: String) throws -> BackupDatabase {
        guard validDatabase(schema) else { throw CreationMismatch() }
        let snapshot = try schemaSnapshot(schema) { sql in
            let value = try serverValue(sql)
            guard value.utf8.count < 262_143 else { throw backupError("database", schema) }
            return value.split(separator: "\n").map(String.init)
        }
        // Definitions and SQL defaults can contain secrets. Persist digests only.
        let objects = [("VIEWS", "TABLE_SCHEMA", "TABLE_NAME", "VIEW_DEFINITION"),
                       ("TRIGGERS", "TRIGGER_SCHEMA", "TRIGGER_NAME", "ACTION_STATEMENT"),
                       ("ROUTINES", "ROUTINE_SCHEMA", "ROUTINE_NAME", "ROUTINE_DEFINITION"),
                       ("EVENTS", "EVENT_SCHEMA", "EVENT_NAME", "EVENT_DEFINITION")]
        var bytes = try backupJSON(snapshot)
        for (table, owner, name, definition) in objects {
            let value = try serverValue("SELECT HEX(\(name)), IFNULL(SHA2(\(definition),256),'missing') FROM information_schema.\(table) WHERE \(owner)='\(schema)' ORDER BY BINARY \(name)")
            guard value.utf8.count < 262_143, !value.contains("\tmissing") else { throw backupError("database", schema) }
            bytes.append(try backupJSON([table, value]))
        }
        let charset = try serverValue("SELECT DEFAULT_CHARACTER_SET_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='\(schema)'")
        return BackupDatabase(schema: schema, charset: charset, collation: snapshot.collation,
                              version: try serverValue("SELECT VERSION()"), inventory: SiteBackupArchive.digest(bytes))
    }
}

// Operation-local only. A synced copy on a different volume or a later
// launch is allowed to have an entirely different device and inode.
struct MaintenanceFile: Equatable {
    let type: mode_t
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CreationMismatch() }
        type = info.st_mode & S_IFMT
        guard type == S_IFDIR || type == S_IFREG else { throw CreationMismatch() }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

private struct MaintenanceRoot: Equatable {
    let path: String
    var file: MaintenanceFile

    init(_ site: Site, settings: Settings) throws {
        let live = settings.htdocs.appending(path: site.path)
        try site.validate(in: settings)
        path = canonical(live).path
        file = try MaintenanceFile(live)
        guard file.type == S_IFDIR || site.isSingleFile(in: settings) else { throw CreationMismatch() }
    }
}

extension LocalStack {
    func backupWork() throws -> URL { try reservedBackupWork(run: nil).0 }

    private func reservedBackupWork(run: BackupRun?) throws -> (URL, BackupVault.Reservation) {
        try requirePrivateFile(layout.staging, mode: 0o700, type: S_IFDIR)
        let id = UUID()
        let work = layout.staging.appending(path: "full-" + id.uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw backupError("destination", work.path) }
        do {
            let mark = BackupVault.Reservation(vault: id, directory: try FolderIdentity(work), purpose: "site-work")
            try writePrivateFile(backupJSON(mark), to: work.appending(path: ".full-work"))
            return (work, mark)
        } catch {
            run?.cleanup.keep(work, error)
            throw error
        }
    }

    func cleanBackupVerifiers() throws {
        for name in try fs.contentsOfDirectory(atPath: layout.state.path) where name.hasPrefix(".full-verifier-") {
            guard UUID(uuidString: String(name.dropFirst(".full-verifier-".count))) != nil else { continue }
            let ledger = layout.state.appending(path: name)
            guard let reservation = try? decodeUniqueRecord(BackupVerifierReservation.self, from: ledger),
                  reservation.purpose == "site-verifier" else { continue }
            let path = reservation.path
            guard path.isFileURL, canonical(path).path == path.path,
                  [canonical(layout.staging).path, canonical(fs.temporaryDirectory).path].contains(path.deletingLastPathComponent().path),
                  matches(path.lastPathComponent, #"^lw[A-Za-z0-9]{6}\z"#),
                  (try? requirePrivateFile(path, mode: 0o700, type: S_IFDIR)) != nil,
                  (try? FolderIdentity(path)) == reservation.directory,
                  let contents = try? fs.contentsOfDirectory(atPath: path.path),
                  Set(contents).isSubset(of: [".full-verifier", "db", "shared"]),
                  (try? decodeUniqueRecord(BackupVerifierReservation.self, from: path.appending(path: ".full-verifier"))) == reservation
            else { continue }
            let home = path.appending(path: "db")
            let shared = path.appending(path: "shared")
            guard (try? requireRealDirectory(home, mayBeMissing: true)) != nil,
                  (try? requireRealDirectory(shared, mayBeMissing: true)) != nil else { continue }
            let candidate = LocalStack(home: home)
            if !entryIsMissing(home) || !entryIsMissing(shared) {
                guard let settings = try? decodeUniqueRecord(Settings.self, from: candidate.layout.settings),
                      settings.sharedRoot.path == shared.path,
                      let rows = try? JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites)) as? [Any],
                      rows.isEmpty else { continue }
            }
            let service = candidate.snapshotDatabaseService
            if !entryIsMissing(candidate.layout.record(service)) || !entryIsMissing(candidate.layout.pid(service)) {
                try candidate.stop(service)
            }
            if !entryIsMissing(candidate.layout.data.appending(path: "mysql")) {
                try candidate.requireUnusedDatabaseFiles(candidate.layout, socket: candidate.layout.socket(service))
            }
            try fs.removeItem(at: path)
            try fs.removeItem(at: ledger)
        }
    }

    func reconcileFullBackupWork(_ settings: Settings, keeping current: URL? = nil) throws {
        try cleanBackupVerifiers()
        try releaseBackupDatabase(settings)

        for name in try fs.contentsOfDirectory(atPath: layout.staging.path) where name.hasPrefix("full-") {
            guard let id = UUID(uuidString: String(name.dropFirst(5))) else { continue }
            let work = layout.staging.appending(path: name)
            if work.path == current?.path { continue }
            let file = work.appending(path: ".full-work")
            // Loose SQL and extracted trees have no independently identifiable
            // manifest. Leave them in place if an operation was interrupted.
            guard (try? requirePrivateFile(work, mode: 0o700, type: S_IFDIR)) != nil,
                  let identity = try? FolderIdentity(work),
                  let receipt = try? decodeUniqueRecord(BackupVault.Reservation.self, from: file),
                  receipt.vault == id, receipt.directory == identity, receipt.purpose == "site-work",
                  (try? fs.contentsOfDirectory(atPath: work.path)) == [".full-work"] else { continue }
            try fs.removeItem(at: work)
        }
    }

    func backupGuards(_ site: Site, settings: Settings, recovering: Bool = false, capture: BackupSiteReview? = nil) throws {
        try requireNoResolution(site)
        try requireReadableRecoveryRecords()
        guard try restoreFiles().entries.isEmpty, try deletionRecords().isEmpty else { throw backupError("maintenance", site.id) }
        if !recovering { try requireNoBackupRestore(site.id) }
        if let expected = site.folderIdentity {
            if let capture {
                guard let folder = capture.folder, expected.relation(to: folder) != .replaced else { throw CreationMismatch() }
            } else if (try? FolderIdentity(settings.htdocs.appending(path: site.path))) != expected {
                throw CreationMismatch()
            }
        }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        if let schema = site.database {
            guard try !store.otherLocalSiteUses(schema), try store.state().pending == nil,
                  try !databaseAdminWebUses("stack") else { throw backupError("maintenance", site.id) }
        }
    }

    // A completed graceful Apache reload stops new requests for this site. Children
    // still serving an old configuration can outlive the successful health probe.
    // Take the child census AFTER that probe, rotate once more, then await their exit.
    private func apacheChildren(_ parent: ProcessIdentity) throws -> [ProcessIdentity] {
        let result = command(URL(fileURLWithPath: "/bin/ps"), ["-axo", "pid=,ppid="])
        guard result.ok, result.text.utf8.count < 262_144 else { throw backupError("maintenance", "Apache") }
        var workers: [ProcessIdentity] = []
        for line in result.text.split(separator: "\n") {
            let values = line.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) }
            guard values.count == 2 else { throw backupError("maintenance", "Apache") }
            if values[1] == parent.pid {
                if let child = identity(values[0]) { workers.append(child) }
                else if kill(values[0], 0) != -1 || errno != ESRCH { throw backupError("maintenance", "Apache") }
            }
        }
        guard identity(parent.pid) == parent else { throw CreationMismatch() }
        return workers
    }

    func withBackupMaintenance<T>(_ site: Site, settings: Settings, run: BackupRun? = nil,
                                  mayAdmit: () -> Bool = { true }, installedFile: () -> MaintenanceFile? = { nil },
                                  begin: () throws -> Void, _ body: () throws -> T) throws -> T {
        func finish(_ result: Result<T, Error>, republish: () throws -> Void = {}) throws -> T {
            if case .failure(let error) = result { run?.remember(error) }
            run?.begin(.admission)
            run?.cleanup.admission = .pending
            return try result.finishing {
                do {
                    try republish()
                    guard mayAdmit() else { throw backupError("journal", site.id) }
                    try finishBackupAdmission(site.id)
                    run?.cleanup.admission = .completed
                } catch {
                    run?.cleanup.admission = .failed
                    throw error
                }
            }
        }
        func checkOwner(_ row: Site, journals: StartJournals, admission: SiteRegistry? = nil) throws {
            do {
                if row.id == site.id, !entryIsMissing(try backupJournal(row.id)) {
                    let journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: backupJournal(row.id))
                    guard journal.site == row else { throw CreationMismatch() }
                    try requireRestoreOwner(journal, settings: settings, admission: admission)
                    if admission != nil {
                        let live = settings.htdocs.appending(path: row.path)
                        guard try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                              (try? FolderIdentity(live)) == journal.folder else { throw CreationMismatch() }
                    }
                    return
                }
                if let reason = journals.blockers(for: row, local: row.database).first { throw reason }
                try requireNoDeletion(row)
                let store = GenerationStore(site: row, settings: settings, layout: layout)
                try store.requireCurrentRegistration(in: admission)
                try store.checkOwnership { try localDatabaseExists(row, in: settings) }
            } catch {
                let reason = (error as? CreationMismatch)?.cause ?? (error as? StartBlocker) ?? .unverifiedIdentity
                throw LocalWebError(.localized("siteBackup.peer", [.text(row.id), reason.guidanceMessage]))
            }
        }
        let journals = try StartJournals(self)
        try checkOwner(site, journals: journals)
        let record = try verifiedStopRecord("apache")
        let pools = try deliveryPools()
        var state = try publicationState()
        guard let apache = owned(record) else {
            try Endpoint.tcp(settings.sitePort).checkUnused()
            guard !pools.contains(where: { owned(readRecord($0, layout)) != nil }) else { throw backupError("maintenance", site.id) }
            run?.begin(.maintenance)
            try begin()
            return try finish(Result { try body() })
        }
        guard state.currentMode == .site else { throw backupError("htdocs") }
        guard state.sites.contains(site.id) else {
            run?.begin(.maintenance)
            try begin()
            return try finish(Result { try body() })
        }
        let available = installations(settings)
        let sites = try SiteRegistry(settings).sites.filter { state.sites.contains($0.id) }
        guard sites.contains(site) else { throw CreationMismatch(cause: .registrationChanged) }
        let peers = sites.filter { $0.id != site.id }
        for peer in peers { try checkOwner(peer, journals: journals) }
        let pool = site.php.map { "php-fpm-" + $0 }
        if site.php != nil, peers.contains(where: { $0.php == site.php }) {
            throw backupError("shared-pool", site.php ?? "")
        }

        var excluded = [StoredMessage]()
        func exclude(_ id: String, _ reason: StoredMessage) {
            guard state.sites.contains(id) else { return }
            state.exclude(id, reason: reason)
            excluded.append(reason)
        }
        func refusal(_ id: String, _ reason: StoredMessage) -> StoredMessage {
            .localized("siteBackup.peer", [.text(id), reason])
        }
        var roots = [String: MaintenanceRoot]()
        for id in state.sites.sorted() {
            guard let row = sites.first(where: { $0.id == id }), state.matches(row) else {
                exclude(id, refusal(id, StartBlocker.registrationChanged.guidanceMessage))
                continue
            }
            do { roots[id] = try MaintenanceRoot(row, settings: settings) }
            catch { exclude(id, refusal(id, StoredMessage("siteBackup.folder-changed"))) }
        }

        // Once excluded, a site cannot return during this operation, even if
        // sync puts the original registration back before a retry.
        func verified(_ rows: [Site]) throws -> [Site] {
            guard try self.settings() == settings else { throw CreationMismatch() }
            let registry = try SiteRegistry.forPublication(settings)
            let journals = try StartJournals(self)
            for row in rows where state.sites.contains(row.id) {
                let id = row.id
                guard var expected = roots[id] else { throw CreationMismatch() }
                if id == site.id, let installed = installedFile() { expected.file = installed }
                guard (try? MaintenanceRoot(row, settings: settings)) == expected else {
                    exclude(id, refusal(id, StoredMessage("siteBackup.folder-changed")))
                    continue
                }
                guard registry.sites.contains(row) else {
                    exclude(id, refusal(id, StartBlocker.registrationChanged.guidanceMessage))
                    continue
                }
                do { try checkOwner(row, journals: journals, admission: registry) }
                catch { exclude(id, StoredMessage(error)) }
            }
            return rows.filter { state.sites.contains($0.id) }
        }

        var started: [String] = []
        func publish(_ rows: [Site], final: Bool) throws {
            let candidates = try verified(rows)
            let publication = Publication(candidates, settings: settings, available: Set(available.keys))
            state.recordHtaccess(publication, checked: candidates)
            for row in candidates where publication.problems[row.id] != nil {
                let reason = publication.htaccessProblems[row.id]?.message ?? StartBlocker.serviceUnavailable.guidanceMessage
                exclude(row.id, refusal(row.id, reason))
            }
            if final, state.sites.contains(site.id), let php = site.php {
                try startFPM(php, settings: settings, available: available, started: &started)
            }
            try applyApache(settings, publication: publication, started: &started, admitting: site.id,
                            restorePrevious: false, verify: {
                guard owned(try verifiedStopRecord("apache")) == apache,
                      try verified(publication.sites) == publication.sites else { throw backupError("maintenance", site.id) }
            }) {
                if final {
                    state.recordPublication(publication, registered: publication.sites)
                    try encode(state, to: publicationFile)
                }
            }
        }
        run?.begin(.maintenance)
        var began = false
        let result = Result {
            try begin()
            began = true
            try publish(peers, final: false)
            let workers = try apacheChildren(apache)
            try publish(peers, final: false)
            guard eventually(seconds: 30, { workers.allSatisfy { serviceProcessState($0) == .stopped } }) else {
                throw backupError("maintenance", site.id)
            }
            // PHP can keep running after fastcgi_finish_request(). Drain its exclusive pool.
            if let pool, let child = owned(try verifiedStopRecord(pool)) {
                guard signalOwned(child, SIGQUIT), eventually(seconds: 30, { serviceProcessState(child) == .stopped })
                else { throw backupError("maintenance", pool) }
                try stop(pool)
            }
            return try body()
        }
        // A failed preflight has not changed Apache. If we already found
        // stale registrations, still commit their exclusion, keeping any journal.
        if !began && excluded.isEmpty { return try result.get() }
        return try finish(result) {
            var failure: Error?
            do {
                guard mayAdmit() else { throw backupError("journal", site.id) }
                try requireBackupReadyForAdmission(site.id)
            } catch {
                // An interrupted restore can still have verified peers.
                state.sites.remove(site.id)
                failure = error
            }
            do {
                try publish(sites, final: true)
            } catch {
                failure = error
                // The target or its pool may have failed. Rebuild from peers
                // only, including a fresh identity check, never from old bytes.
                exclude(site.id, refusal(site.id, StartBlocker.serviceUnavailable.guidanceMessage))
                do { try publish(peers, final: true) }
                catch {
                    let reasons = excluded + [StoredMessage(error)]
                    run?.reportExcludedSites(excluded)
                    try stopFailedPublication(state, after: LocalWebError(.joined(reasons, separator: "\n")), run: run)
                }
            }
            if !excluded.isEmpty {
                run?.reportExcludedSites(excluded)
                let reasons = excluded + (failure.map { [StoredMessage($0)] } ?? [])
                throw LocalWebError(.joined(reasons, separator: "\n"))
            }
            if let failure { throw failure }
        }
    }

    private struct BackupDatabaseLease: Codable {
        let service: String
        let process: ProcessIdentity
        let directory: DatabaseDirectoryRegistration
    }

    // A config can outlive its process. Never infer shutdown from its presence or absence.
    func requireSnapshotStopped() throws {
        let service = snapshotDatabaseService
        if let record = try verifiedStopRecord(service) {
            guard let process = record.process, serviceProcessState(process) == .stopped else { throw CreationMismatch() }
        }
        let file = layout.state.appending(path: ".full-db-lease")
        if !entryIsMissing(file) {
            let lease = try decodeUniqueRecord(BackupDatabaseLease.self, from: file)
            guard lease.service == "mariadb" ||
                (lease.service == service && serviceProcessState(lease.process) == .stopped) else { throw CreationMismatch() }
        }
        if !entryIsMissing(layout.config.appending(path: "my-save.cnf")) {
            try Endpoint.unix(layout.socket(service).path).checkUnused(removeStaleSocket: false)
        }
    }

    func removeStoppedSnapshotConfiguration() throws {
        try requireSnapshotStopped()
        let file = layout.config.appending(path: "my-save.cnf")
        guard !entryIsMissing(file) else { return }
        let identity = try BackupFileIdentity(file)
        try requireNoSnapshotLauncher(configuration: file)
        try requireSnapshotStopped()
        guard try BackupFileIdentity(file) == identity, unlink(file.path) == 0 else { throw CreationMismatch() }
    }

    func releaseBackupDatabase(_ settings: Settings, forShutdown: Bool = false) throws {
        let file = layout.state.appending(path: ".full-db-lease")
        let snapshot = snapshotDatabaseService
        let unverified = LocalWebError(StoredMessage("dbAdmin.snapshot-unverified"))
        guard !entryIsMissing(file) else {
            if forShutdown {
                guard entryIsMissing(layout.record(snapshot)), entryIsMissing(layout.pid(snapshot)) else { throw unverified }
                if !entryIsMissing(layout.socket(snapshot)) {
                    try Endpoint.unix(layout.socket(snapshot).path).checkUnused(removeStaleSocket: false)
                }
            }
            return
        }
        let stamp = try BackupFileStamp(file)
        guard let lease = try? decodeUniqueRecord(BackupDatabaseLease.self, from: file),
              [snapshot, "mariadb"].contains(lease.service),
              try DatabaseDirectoryRegistration(layout: layout, settings: settings) == lease.directory else { throw unverified }
        if forShutdown {
            guard lease.service == snapshot, serviceProcessState(lease.process) == .running,
                  let record = try verifiedStopRecord(snapshot), owned(record) == lease.process,
                  record.launchRoot == lease.directory.local, record.dataDirectory == lease.directory.data,
                  !entryIsMissing(layout.pid(snapshot)),
                  lease.process.executable == canonical(settings.maria.appending(path: "bin/mariadbd")).path
            else { throw unverified }
            try requireRegisteredDatabase(settings)
            try requireDatabasePeer(layout.socket(snapshot), process: lease.process)
        }
        switch serviceProcessState(lease.process) {
        case .running:
            guard owned(try verifiedStopRecord(lease.service)) == lease.process,
                  try BackupFileStamp(file) == stamp else { throw unverified }
            if try lease.service == snapshot || canReleaseBackupNormalDatabase() {
                try stop(lease.service, expecting: lease.process)
            }
        case .stopped:
            if forShutdown { throw unverified }
        case .unknown: throw unverified
        }
        if lease.service == snapshot {
            guard serviceProcessState(lease.process) == .stopped else { throw unverified }
            if forShutdown {
                guard entryIsMissing(layout.record(snapshot)), entryIsMissing(layout.pid(snapshot)) else { throw unverified }
                try Endpoint.unix(layout.socket(snapshot).path).checkUnused(removeStaleSocket: false)
            }
            try removeStoppedSnapshotConfiguration()
        }
        guard try BackupFileStamp(file) == stamp else { throw unverified }
        try fs.removeItem(at: file)
    }

    private func canReleaseBackupNormalDatabase() throws -> Bool {
        let published = try owned(verifiedStopRecord("apache")) != nil && !publicationState().sites.isEmpty
        return try !published && databaseHold() == nil && !databaseAdminWebUses("stack")
    }

    func withBackupDatabase<T>(_ site: Site, settings: Settings, creating: Bool = false, normal: Bool = false, run: BackupRun? = nil,
                               _ body: (Database?) throws -> T) throws -> T {
        guard site.database != nil else { return try body(nil) }
        run?.begin(.database)
        let db = Database(settings: settings, layout: layout)
        guard try !databaseAdminWebUses("stack") else { throw backupError("maintenance", site.id) }
        if owned(try verifiedStopRecord("mariadb")) != nil {
            try requireRegisteredDatabase(settings)
            try db.verifiedDatadir()
            return try body(db)
        }
        guard try databaseHold() == nil, owned(try verifiedStopRecord(snapshotDatabaseService)) == nil else {
            throw backupError("maintenance", site.id)
        }
        var standalone = db
        if !creating && !normal { standalone.service = snapshotDatabaseService }
        let file = layout.state.appending(path: ".full-db-lease")
        guard entryIsMissing(file) else { throw backupError("maintenance", site.id) }
        var started: [String] = []
        var startConfirmed = false
        let result = Result {
            try startDatabase(standalone, started: &started, purpose: creating && entryIsMissing(layout.data.appending(path: "mysql")) ? .allowInstallation : .saveExisting)
            guard let child = owned(try verifiedStopRecord(standalone.service)), started == [standalone.service] else { throw CreationMismatch() }
            startConfirmed = true
            let lease = BackupDatabaseLease(service: standalone.service, process: child,
                                            directory: try DatabaseDirectoryRegistration(layout: layout, settings: settings))
            try writePrivateFile(backupJSON(lease), to: file)
            return try body(standalone)
        }
        if case .failure(let error) = result { run?.remember(error) }
        run?.begin(.databaseRelease)
        return try result.finishing {
            run?.cleanup.database = .failed
            if !entryIsMissing(file) { try releaseBackupDatabase(settings) }
            else if !started.isEmpty {
                try stop(standalone.service)
                if startConfirmed, standalone.service == snapshotDatabaseService { try removeStoppedSnapshotConfiguration() }
            }
            run?.cleanup.database = .completed
        }
    }

    func captureManifest(_ site: Site, settings: Settings, members: [BackupMember], purpose: String,
                         id: UUID, metadata: BackupDatabase?, network: BackupMultisite?) -> SiteBackupManifest {
        SiteBackupManifest(formatVersion: 1, generation: id, createdAt: ISO8601DateFormatter().string(from: Date()),
            appVersion: Self.version, siteID: site.id, creationId: site.creationId, name: site.name, kind: site.kind,
            originalURL: "http://localhost:\(settings.sitePort)" + site.webPath(in: settings), path: site.path, php: site.php,
            hasDatabase: metadata != nil, database: metadata, members: members, exclusions: [:],
            acquisition: "site-quiesced", checks: ["sha256", "source-reread"] + (metadata == nil ? [] : ["sql-trailer", "private-restore", "schema-and-row-counts"]),
            secretTypes: ["site-files"] + (metadata == nil ? [] : ["database-contents"]) + (site.kind == .wordpress ? ["wordpress-keys"] : []),
            purpose: purpose, multisite: network)
    }

    func captureBackup(_ site: Site, settings: Settings, vault: BackupVault, db: Database?,
                       purpose: String, id: UUID = UUID(), run: BackupRun? = nil, capture: BackupSiteReview? = nil,
                       beforePublish: ((SiteBackupRecord, URL?) throws -> Void)? = nil,
                       networkInfo: (BackupMultisite?) -> Void = { _ in }) throws -> SiteBackupRecord {
        if purpose == "pre-restore" { try requireRestoreRegistration(site, registry: SiteRegistry(settings)) }
        let source = settings.htdocs.appending(path: site.path)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try store.checkOwnership { try db?.contains(site) ?? false }
        let (work, reservation) = try reservedBackupWork(run: run)
        let sql = work.appending(path: "database.sql")
        let candidate = work.appending(path: "materialized")
        var members: [BackupMember] = []
        var materialized: FolderIdentity?
        let result = Result {
            let wordpress = try backupWordPressConfiguration(site, folder: source, settings: settings)
            var network: BackupMultisite?
            members = try SiteBackupArchive.inventory(source, run: run)
            var metadata: BackupDatabase?
            if let db, let schema = site.database {
                run?.begin(.dump)
                guard try db.contains(site) else { throw backupError("database", schema) }
                try db.requireBackupDatabaseQuiet(schema)
                let before = try db.backupMetadata(schema)
                #if DEBUG
                try run?.context.preDeleteCheckpoint?("dump")
                #endif
                try db.dumpForSave(site, to: sql, live: false, fullBackup: true)
                try checkDumpTrailer(sql)
                network = try wordpress?.networkMetadata(in: db)
                run?.begin(.testRestore)
                try db.verifyRestoreCandidate(site, sql: sql, expected: before) { candidate in
                    guard try wordpress?.networkMetadata(in: candidate) == network else { throw backupError("network-config", site.id) }
                }
                try db.requireBackupDatabaseQuiet(schema)
                guard try db.backupMetadata(schema) == before else { throw backupError("changed", schema) }
                members += try SiteBackupArchive.inventory(sql, named: "database.sql", run: run)
                metadata = before
            }
            let registry = try SiteRegistry(settings)
            if purpose == "pre-restore" { try requireRestoreRegistration(site, registry: registry) }
            else if !registry.sites.contains(site) { throw CreationMismatch() }
            let manifest = captureManifest(site, settings: settings, members: members, purpose: purpose,
                                           id: id, metadata: metadata, network: network)
            networkInfo(network)
            guard mkdir(candidate.path, 0o700) == 0 else { throw CreationMismatch() }
            materialized = try FolderIdentity(candidate)
            let dump = db == nil ? nil : sql
            if purpose == "pre-delete" {
                try checkPreDeleteSpace(manifest, vault: vault, run: run)
            }
            return try vault.publish(manifest, source: source, sql: dump, checkingIn: candidate, run: run,
                                     beforePublish: { try beforePublish?($0, dump) }) {
                guard let capture else { return }
                guard try self.settings() == settings, try SiteRegistry(settings).sites.contains(site),
                      (try? BackupSiteReview(site: site, settings: settings)) == capture else { throw CreationMismatch() }
                try run?.duplicatePreview?.origin?.check(self, settings: settings)
            }
        }
        if case .failure(let error) = result { run?.remember(error) }
        return try result.finishing {
            do {
                try requirePrivateFile(work, mode: 0o700, type: S_IFDIR)
                guard try FolderIdentity(work) == reservation.directory,
                      try decodeUniqueRecord(BackupVault.Reservation.self, from: work.appending(path: ".full-work")) == reservation,
                      try Set(fs.contentsOfDirectory(atPath: work.path)).isSubset(of: [".full-work", "database.sql", "materialized"])
                else { throw CreationMismatch() }
                let dump = members.filter { $0.path == "database.sql" }
                if !entryIsMissing(sql) {
                    guard try SiteBackupArchive.inventory(sql, named: "database.sql") == dump else { throw CreationMismatch() }
                }
                if !entryIsMissing(candidate) {
                    guard try FolderIdentity(candidate) == materialized,
                          try Set(fs.contentsOfDirectory(atPath: candidate.path)).isSubset(of: ["site", "database.sql"])
                    else { throw CreationMismatch() }
                    for name in ["site", "database.sql"] {
                        let item = candidate.appending(path: name)
                        if entryIsMissing(item) { continue }
                        let expected = name == "site" ? members.filter { $0.path != "database.sql" } : dump
                        guard try SiteBackupArchive.inventory(item, named: name) == expected else { throw CreationMismatch() }
                    }
                }
                guard try FolderIdentity(work) == reservation.directory else { throw CreationMismatch() }
                try fs.removeItem(at: work)
            } catch {
                run?.cleanup.keep(work, error)
                throw error
            }
        }
    }
}
