import Foundation
import Darwin
import OSLog

public struct LocalStack: Sendable {
    public static let version = "1.3.0"
    let layout: Layout
    let pageMonitor = PageResponseMonitor()
    let databaseAdminRuntime = DatabaseAdminRuntime()
    var revokeNewSchemaGrants: @Sendable (Database, String) throws -> Void = { try $0.revokeDatabaseAdminScope([$1]) }

    #if DEBUG
    var snapshotLauncherCheck: (@Sendable (URL) throws -> Bool)?
    var adminWebProcessCheck: (@Sendable (ProcessIdentity) -> RecordedProcessState)?
    var adminWebDirectoriesCreated: (@Sendable () throws -> Void)?
    var importStagingDevice: dev_t?
    var backupCheckpoint: (@Sendable (String) -> Void)?
    var publicationCommitCheck: (@Sendable () throws -> Void)?
    var resolutionCheckpoint: (@Sendable (ResolutionPhase, ResolutionBoundary) throws -> Void)?
    var resolutionFault: (@Sendable (ResolutionFault) throws -> Void)?
    var resolutionFreeSpace: (@Sendable () -> UInt64)?
    var deletionCheckpoint: (@Sendable (String) throws -> Void)?
    #endif

    public init(home: URL) {
        layout = Layout(root: canonical(home.standardizedFileURL))
    }

    public func initialize(sharedRoot: URL) throws {
        try initialize(sharedRoot: sharedRoot, fromDashboard: false)
    }

    package func initialize(sharedRoot: URL, fromDashboard: Bool) throws {
        let shared = canonical(sharedRoot.standardizedFileURL)
        guard !inside(shared, layout.root), !inside(layout.root, shared), layout.root.path != "/" else {
            throw LocalWebError(StoredMessage("stack.use-separate-directories-local-root-data-folder"))
        }
        try checkLocalEnvironmentPath(layout.root)
        _ = try configPath(shared)
        guard let brew = Discovery.brewPrefix() else { throw LocalWebError(StoredMessage("stack.homebrew-was-not-found")) }
        try directory(layout.root, privateAccess: true)
        try locked {
            if fromDashboard { try requireNoFullRestoreJournals() }
            for name in ["config", "mariadb", "run", "logs", "state", "dumps-staging", "backups"] {
                let folder = layout.root.appending(path: name)
                try requireRealDirectory(folder, mayBeMissing: true)
                try directory(folder, privateAccess: true)
                guard chmod(folder.path, 0o700) == 0 else { throw LocalWebError(StoredMessage("stack.cannot-set-permissions-local-storage-directory")) }
            }
            if fs.fileExists(atPath: layout.settings.path) {
                let current = try readLocalSettings()
                if canonical(current.sharedRoot.standardizedFileURL).path == shared.path {
                    try requireRealDirectory(current.htdocs)
                    try SharedConfiguration.initialize(in: current)
                    return
                }
                // Inspect the saved path itself so a dangling symlink still blocks relinking.
                guard entryIsMissing(current.sharedRoot) else {
                    throw LocalWebError(StoredMessage("stack.this-local-root-connected-another-data-folder"))
                }
                let services = ["apache", "mariadb", snapshotDatabaseService] + recordedFPM()
                guard !services.contains(where: { owned(readRecord($0, layout)) != nil }) else {
                    throw LocalWebError(StoredMessage("stack.stop-services-this-mac-before-switching-data"))
                }
                let new = Settings(sharedRoot: shared, brewPrefix: current.brewPrefix,
                                   sitePort: current.sitePort, healthPort: current.healthPort)
                try requireRealDirectory(new.htdocs)
                guard !entryIsMissing(new.sites) else {
                    throw LocalWebError(StoredMessage("stack.cannot-find-sites-json-at-destination", String(describing: new.sites.path)))
                }
                do { _ = try readSites(new) }
                catch { throw LocalWebError(StoredMessage("stack.cannot-verify-sites-json-at-destination", String(describing: error.localizedDescription))) }
                try SharedConfiguration.initialize(in: new)
                try writeLocalSettings(new)
                return
            }
            let new = Settings(sharedRoot: shared, brewPrefix: brew, sitePort: 18080, healthPort: 18079)
            try directory(shared)
            for name in ["htdocs", "db-dumps"] {
                let folder = shared.appending(path: name)
                try requireRealDirectory(folder, mayBeMissing: true)
                try directory(folder)
            }
            if entryIsMissing(new.sites) { try SiteRegistry.initialize(in: new) }
            else { _ = try readSites(new) }
            try SharedConfiguration.initialize(in: new)
            try writeLocalSettings(new)
        }
    }

    public func addSite(id: String, path: String, kind: SiteKind, php: String?, database: Bool,
                        databaseName: String? = nil, name: String? = nil, multisiteDomain: String? = nil) throws {
        try locked {
            let settings = try settings()
            let existing = try readSites(settings, requiringUnusedID: id)
            let available = installations(settings)
            guard kind != .staticSite || (php == nil && !database && databaseName == nil) else {
                throw LocalWebError(StoredMessage("stack.static-sites-don-t-support-php-or"))
            }
            let series = try selectedPHP(kind: kind, requested: php, available: available)
            let schema = databaseName ?? (database || multisiteDomain != nil ? "lw_\(id)" : nil)
            let site = Site(id: id, name: name ?? id, path: path, kind: kind, database: schema,
                            php: series, multisiteDomain: multisiteDomain, creationId: UUID())
            try requireNoDeletion(site)
            guard try restoreEntry(id: id) == nil else { throw LocalWebError(StoredMessage("stack.restore-record-same-id-still-exists")) }
            let sites = try checkedSites(existing + [site], in: settings)
            try update(sites, changed: site, settings: settings, available: available,
                       change: .add(SiteRegistry.registration(for: site)))
        }
    }

    public func setPHP(site id: String, series: String) throws {
        try locked {
            let settings = try settings()
            let available = installations(settings)
            guard available[series] != nil else { throw LocalWebError(StoredMessage("configuration.php-fpm-was-not-found", String(describing: series))) }
            let registry = try SiteRegistry(settings)
            try registry.requireSupportedID(id)
            var sites = registry.sites
            guard let index = sites.firstIndex(where: { $0.id == id }), sites[index].kind != .staticSite else {
                throw LocalWebError(StoredMessage("stack.cannot-find-site-that-supports-php", String(describing: id)))
            }
            try requireNoDeletion(sites[index])
            let original = try SiteRegistry.identified(sites[index], in: settings)
            let latest = try SiteRegistry(settings)
            guard let row = latest.sites.firstIndex(of: original) else { throw CreationMismatch(cause: .registrationChanged) }
            sites[index] = original
            sites[index].php = series
            try update(sites, changed: sites[index], settings: settings, available: available,
                       change: .setPHP(series, matching: latest.registration(at: row)))
        }
    }

    public func checkHTAccess(site id: String) throws -> [String] {
        let settings = try settings()
        guard let site = try readSites(settings, selecting: id).first(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("stack.site-not-found", String(describing: id)))
        }
        if site.isSingleFile(in: settings) { return [] }
        return try legacyDirectives(in: settings.htdocs.appending(path: site.path))
    }

    private func needsIdentityCheck(_ site: Site) -> Bool {
        site.database != nil || !entryIsMissing(layout.state.appending(path: "\(site.id).json"))
            || !entryIsMissing(siteConfig(site.id, layout: layout))
    }

    public func start(site id: String? = nil) throws {
        try locked { try startLocked(site: id) }
    }

    public func startFromLatest(site id: String, local: String, latest: String, reviewedHistory: String? = nil) throws -> URL {
        try locked {
            let settings = try settings()
            let site = try selectSites(readSites(settings, selecting: id), id: id)[0]
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            let state = try store.state()
            let backup = layout.backups.appending(path: "restore-\(UUID().uuidString)")
            try requireNoResolution(site)
            try store.checkOwnership { try localDatabaseExists(site, in: settings) }
            try requireNoDeletion(site)
            let history = try store.scan()
            guard try restoreEntry(id: id) == nil,
                  reviewedHistory == nil || history.fingerprint == reviewedHistory,
                  state.generation == local, history.latestForUnsavedRecovery(state)?.id == latest else {
                throw LocalWebError(StoredMessage("stack.latest-recovery-unavailable"))
            }
            try requireRealDirectory(layout.backups)
            var restored = false
            do {
                try startLocked(site: id, expected: site, latestRecovery: (local, latest, history.fingerprint, backup)) { restored = true }
            } catch {
                guard restored else { throw error }
                throw LocalWebError(.localized("stack.latest-restored-start-failed", [.text(backup.path), StoredMessage(error)]))
            }
            guard restored else { throw LocalWebError(StoredMessage("stack.latest-recovery-unavailable")) }
            return backup
        }
    }

    func startLocked(site id: String?, expected: Site? = nil,
                     latestRecovery: (local: String, latest: String, fingerprint: String, backup: URL)? = nil,
                     reviewedBranch: (generation: String, fingerprint: String)? = nil,
                     resolution: ResolutionRun? = nil, didRestore: () -> Void = {}) throws {
        cleanComparisonFiles()
        let settings = try settings()
        let sites = try readSites(settings, selecting: id)
        let requested = try selectSites(sites, id: id)
        for site in requested {
            try requireNoResolution(site, allowing: resolution?.record)
            try requireNoBackupRestore(site.id)
        }
        if let expected, requested.first != expected { throw CreationMismatch(cause: .registrationChanged) }
        let available = installations(settings)
        let database = Database(settings: settings, layout: layout)
        var active = try publicationState()
        let candidates = id == nil ? requested : sites.filter { $0.id == id || (active.sites.contains($0.id) && active.matches($0)) }
        let publication = Publication(candidates, settings: settings, available: Set(available.keys))
        active.recordHtaccess(publication, checked: candidates)
        let configuration = try validateStart(settings, publication: publication, available: available,
                                              initialize: resolution == nil)
        let needsDatabase = publication.sites.contains { $0.database != nil }
        if resolution == nil { try recoverUnswappedRestores(checkDatabase: needsDatabase) }
        if active.currentMode != .site {
            active.mode = .site
            active.php = nil
        }
        var started: [String] = []
        var errors: [String] = []
        if needsDatabase {
            do {
                try startDatabase(database, started: &started, purpose: resolution == nil ? .allowInstallation : .saveExisting)
            } catch {
                throw rollback(started, failure: "mariadb", error: error)
            }
        }
        for site in requested {
            let saveFailed = active.saveFailed(site.id) != false
            active.sites.remove(site.id)
            active.setError(nil, for: site.id)
            if let reason = site.multisitePortIssue(in: settings) {
                errors.append(coreText("stack.needs-review", String(describing: site.id), String(describing: reason)))
                continue
            }
            guard publication.problems[site.id] == nil else { continue }
            do {
                if resolution == nil { try recoverRestore(for: site) }
                try requireNoDeletion(site, allowing: resolution?.record)
                if site.database == nil, needsIdentityCheck(site) { throw CreationMismatch(cause: .unknownOrigin) }
                let site = try resolution == nil ? SiteRegistry.identified(site, in: settings) : site
                if site.database != nil {
                    let store = GenerationStore(site: site, settings: settings, layout: layout)
                    try resolution?.checkStart(store, database: database)
                    var state: GenerationState
                    if resolution != nil {
                        try store.requireCurrentRegistration()
                        try store.checkOwnership { try database.contains(site) }
                        state = try store.state()
                    } else {
                        state = try store.ownedState { try database.contains(site) }
                    }
                    if let recovery = latestRecovery {
                        let history = try store.scan()
                        guard state.generation == recovery.local, history.fingerprint == recovery.fingerprint, try database.contains(site),
                              history.latestForUnsavedRecovery(state)?.id == recovery.latest else {
                            throw LocalWebError(StoredMessage("stack.latest-recovery-unavailable"))
                        }
                        let selected = state
                        try restoreGeneration(recovery.latest, store: store, database: database, backup: recovery.backup) { verified in
                            let current = try store.scan()
                            guard current.latestForUnsavedRecovery(selected)?.matchesPublication(verified) == true,
                                  current.fingerprint == history.fingerprint else {
                                throw LocalWebError(StoredMessage("stack.latest-recovery-unavailable"))
                            }
                        }
                        didRestore()
                        state = try store.state()
                    } else {
                        if reviewedBranch != nil, state.pending != nil {
                            throw LocalWebError(StoredMessage("stack.branch-selection-changed"))
                        }
                        let protectBackup = state.unsaved || state.pending != nil || saveFailed
                        if let pending = state.pending {
                            guard resolution == nil else { throw ResolutionFailureKind.reviewChanged }
                            guard (try? store.verified(pending.id).matchesPublication(pending)) == true else {
                                throw LocalWebError(StoredMessage("stack.save-incomplete-retry-save"))
                            }
                            try finishSave(pending, state: &state, store: store,
                                           unsaved: state.pendingWhilePublished == true)
                        }
                        let history = try store.scan()
                        let decision = history.decision(state, databaseExists: try database.contains(site))
                        try resolution?.requireDecision(decision)
                        if let reviewedBranch {
                            guard state.generation == reviewedBranch.generation,
                                  state.selectedHistory == reviewedBranch.fingerprint,
                                  history.fingerprint == reviewedBranch.fingerprint, decision == .local,
                                  try store.startBlockers(state: state, history: history, ownershipError: nil, observed: true,
                                                          journals: StartJournals(self), sites: sites).isEmpty else {
                                throw LocalWebError(StoredMessage("stack.branch-selection-changed"))
                            }
                        }
                        switch decision {
                        case .local:
                            try store.requireCurrentRegistration()
                            if resolution == nil { try database.prepare([site]) }
                        case .blocked(let reason):
                            throw LocalWebError(reason)
                        case .restore(let generation):
                            try restoreGeneration(generation, store: store, database: database,
                                                  protectBackup: protectBackup, automatic: true, resolution: resolution)
                            try resolution?.didRestore(store)
                            state = try store.state()
                        }
                    }
                    try resolution?.willStart(store)
                    state.unsaved = true
                    try store.write(state)
                }
                active.sites.insert(site.id)
            } catch {
                if resolution != nil { throw error }
                active.setError(StoredMessage(error), for: site.id)
                errors.append("\(site.id): \(error.localizedDescription)")
            }
        }
        if let resolution, !active.sites.contains(resolution.record.siteID) { throw ResolutionFailureKind.start }
        try applyPublication(active, sites: sites, settings: settings, available: available,
                             started: &started, configuration: configuration, resolution: resolution,
                             rejectedStart: !errors.isEmpty || requested.contains { publication.problems[$0.id] != nil },
                             skipped: { errors.append($0) })
        if !errors.isEmpty { throw LocalWebError(errors.joined(separator: "\n")) }
    }

    @discardableResult
    public func startHtdocs(php: String? = nil) throws -> String? {
        try locked {
            let settings = try settings()
            let sites = try readSites(settings)
            try requireNoResolutions()
            for site in sites { try requireNoBackupRestore(site.id) }
            var active = try publicationState()
            if owned(readRecord("apache", layout)) != nil, !active.sites.isEmpty {
                let names = active.sites.sorted().map { id in
                    guard let site = sites.first(where: { $0.id == id }), site.name != id else { return id }
                    return "\(site.name)（\(id)）"
                }
                throw HtdocsStartBlocked(sites: names)
            }
            let available = php == nil ? [:] : installations(settings)
            if let php, available[php] == nil {
                throw LocalWebError(StoredMessage("configuration.php-fpm-was-not-found", String(describing: php)))
            }
            active.sites.removeAll()
            active.mode = php == nil ? .apache : .apachePHP
            active.php = php
            let publication = Publication([], settings: settings, available: [])
            let configuration = try validateStart(settings, publication: publication, htdocs: active.htdocs(sites),
                                                  available: available)
            let kept = try stopDatabaseUnlessManaged()
            var started: [String] = []
            try applyPublication(active, sites: sites, settings: settings, available: available,
                                 started: &started, configuration: configuration)
            return kept
        }
    }

    public func save(site id: String? = nil) throws -> [String] {
        try locked {
            let report = try saveLocked(site: id)
            return report.uploads.isEmpty ? report.messages : report.messages + [Localization.syncReminder]
        }
    }

    public func saveKeepingServices(site id: String, onCleanup: (String) -> Void = { _ in }) throws -> GenerationSummary? {
        try locked(wait: false) {
            try saveSnapshotLocked(site: id, onCleanup: onCleanup).map {
                GenerationSummary(id: $0.id, createdAt: $0.createdAt, host: $0.host, parent: $0.parent)
            }
        }
    }

    public func saveForDashboard(site id: String, keepingServices: Bool) throws -> DatabaseSaveReport {
        try locked(wait: !keepingServices) {
            guard keepingServices else { return try saveLocked(site: id, dashboard: true) }
            let settings = try settings()
            let site = try selectSites(readSites(settings, selecting: id), id: id)[0]
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            var active = try publicationState()
            var report = DatabaseSaveReport()
            let pending = active.saveFailed(id) == nil ? try store.state().pending : nil
            var completedRetry = false
            do {
                var cleanup: String?
                if let generation = try saveSnapshotLocked(site: id, retrying: active.saveFailed(id) == true,
                                                          onCleanup: { cleanup = $0 }) {
                    // The retry returned only after publishing and committing the local state.
                    completedRetry = pending?.matchesPublication(generation) == true
                    recordSave(generation, store: store, in: &report)
                    if let cleanup { report.messages.append(cleanup) }
                }
            } catch {
                active.setSaveError(StoredMessage(error), for: id)
                try encode(active, to: publicationFile)
                let detail = "\(site.name) (\(id)): \(error.localizedDescription)"
                if error is MariaDBRestartRequired { throw MariaDBRestartRequired(detail) }
                throw LocalWebError(detail)
            }
            if active.saveFailed(id) == true || completedRetry {
                active.setError(nil, for: id)
                try encode(active, to: publicationFile)
            }
            return report
        }
    }

    private func saveSnapshotLocked(site id: String, retrying: Bool = false, onCleanup: (String) -> Void) throws -> Generation? {
        cleanComparisonFiles()
        let settings = try settings()
        guard let selectedSite = try selectSites(readSites(settings, selecting: id), id: id).first, selectedSite.database != nil else {
            throw LocalWebError(StoredMessage("generations.specify-site-that-uses-database"))
        }
        try requireNoResolution(selectedSite)
        try recoverUnswappedRestores()
        try requireNoBackupRestore(selectedSite.id)
        try recoverRestore(for: selectedSite)
        try requireNoDeletion(selectedSite)
        let site = try SiteRegistry.identified(selectedSite, in: settings)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let database = Database(settings: settings, layout: layout)
        try stopSnapshotDatabase()
        let active = try publicationState()
        let published = active.sites.contains(id) && owned(readRecord("apache", layout)) != nil
        var state = try store.ownedState { try localDatabaseExists(site, in: settings) }
        let history = try store.scan(resuming: state.pending)
        let generation: Generation
        if let pending = state.pending {
            generation = pending
        } else {
            let supersedes = history.supersededHeads(for: state)
            try history.checkSnapshot(state: state, supersedes: supersedes)
            let managed = try hasManagedSaveCandidate(site)
            guard state.unsaved || managed || published || !supersedes.isEmpty || retrying else { return nil }
            let databaseRunning = owned(readRecord("mariadb", layout)) != nil
            if published && !databaseRunning { throw LocalWebError(StoredMessage("stack.cannot-verify-running-mariadb-instance")) }
            func stage(using database: Database) throws -> Generation? {
                try stageSave(store, database: database, state: &state, supersedes: supersedes,
                              keepUnsaved: published, live: databaseRunning, checkHistory: {
                    let current = try store.scan()
                    guard current.fingerprint == history.fingerprint, current.issues.isEmpty else {
                        throw LocalWebError(StoredMessage("stack.shared-generation-history-changed-during-save-review"))
                    }
                })
            }
            let staged = try databaseRunning ? stage(using: database) : withStoppedDatabase(settings, stage)
            guard let staged else { return nil }
            generation = staged
        }
        try store.publish(generation, state: state)
        onCleanup(try finishSave(generation, state: &state, store: store,
                                 unsaved: published || state.pendingWhilePublished == true))
        return generation
    }

    private func recordSave(_ generation: Generation, store: GenerationStore, in report: inout DatabaseSaveReport) {
        report.messages.append(coreText("stack.dashboard-saved", store.site.name, store.site.id, generation.id))
        report.uploads.append(store.uploadConfirmed(generation.id))
    }

    private func saveLocked(site id: String?, allStopping stoppingSites: Set<String>? = nil,
                            dashboard: Bool = false, keepDatabaseUntilShutdown: Bool = false,
                            verifySnapshot: () throws -> Void = {}, publishedSite: (Site) -> Void = { _ in }, savedCandidate: (Site) -> Void = { _ in },
                            savingSite: (String) -> Void = { _ in }) throws -> DatabaseSaveReport {
        cleanComparisonFiles()
        let settings = try settings()
        let sites = try readSites(settings, selecting: id)
        guard let records = try? resolutionRecords() else { throw LocalWebError(StoredMessage("resolution.pending")) }
        var report = DatabaseSaveReport()
        let selected = try selectSites(sites, id: id).filter { site in
            guard stoppingSites?.contains(site.id) ?? true else { return false }
            if !entryIsMissing(try backupJournal(site.id)) {
                if id != nil { try requireNoBackupRestore(site.id) }
                report.skipFullRestore(site)
                return false
            }
            if !resolutionBlocks(site, records: records) { return true }
            if id != nil { throw LocalWebError(StoredMessage("resolution.pending")) }
            report.skippedSave = true
            report.messages.append(coreText("stack.skipped-save", site.name, site.id, coreText("resolution.pending")))
            return false
        }
        if report.skippedSave && selected.isEmpty { return report }
        try recoverUnswappedRestores()
        for site in selected { try requireNoBackupRestore(site.id) }
        let writable = try databaseSaveRegistrations()
        let managed = try !adminUsers("stack").isEmpty
        let database = Database(settings: settings, layout: layout)
        var active = try publicationState()
        if stoppingSites == nil { active.sites.subtract(selected.map(\.id)) }
        else { active.sites.removeAll() }
        try drainApache()
        let available = installations(settings)
        var started: [String] = []
        var errors: [String] = []
        var needsRestart = false
        for site in selected where needsIdentityCheck(site) || (try? restoreEntry(id: site.id)) != nil {
            do {
                try recoverRestore(for: site)
                try requireNoDeletion(site)
                guard site.database != nil else { throw CreationMismatch(cause: .unknownOrigin) }
                let site = try SiteRegistry.identified(site, in: settings)
                let store = GenerationStore(site: site, settings: settings, layout: layout)
                var state = try store.ownedState { try localDatabaseExists(site, in: settings) }
                let retrying = dashboard && active.saveFailed(site.id) == true
                savingSite(site.name)
                var saved: Generation?
                var cleanupMessages: [String] = []
                let resumed = state.pending
                do {
                    if let pending = resumed {
                        try store.publish(pending, state: state, holdingSQLLock: keepDatabaseUntilShutdown, beforePublish: verifySnapshot)
                        cleanupMessages.append(try finishSave(pending, state: &state, store: store,
                                                             unsaved: state.pendingWhilePublished == true, cleanup: !keepDatabaseUntilShutdown))
                        saved = pending
                        publishedSite(site)
                        if dashboard { recordSave(pending, store: store, in: &report) }
                    }
                    let supersedes = state.selectedHistory == nil ? [] : try store.scan().supersededHeads(for: state)
                    let adminWritable = site.database.flatMap { writable[$0] } == site.id + ":" + (site.creationId?.uuidString ?? "")
                    if state.unsaved || adminWritable || !supersedes.isEmpty || ((stoppingSites != nil || retrying) && saved == nil) {
                        try startDatabase(database, started: &started, purpose: .saveExisting)
                        var sharedHasNewerHead = false
                        if let generation = try stageSave(store, database: database, state: &state, supersedes: supersedes,
                                                          live: managed && !keepDatabaseUntilShutdown, onUnchanged: { sharedHasNewerHead = $0 },
                                                          checkHistory: verifySnapshot) {
                            try store.publish(generation, state: state, holdingSQLLock: keepDatabaseUntilShutdown, beforePublish: verifySnapshot)
                            cleanupMessages.append(try finishSave(generation, state: &state, store: store, cleanup: !keepDatabaseUntilShutdown))
                            saved = generation
                            publishedSite(site)
                            if dashboard { recordSave(generation, store: store, in: &report) }
                        } else {
                            try verifySnapshot()
                            let key = sharedHasNewerHead ? "stack.stale-unchanged" : "stack.saved-unchanged"
                            report.messages.append(coreText(key, site.name, site.id))
                            active.setError(nil, for: site.id)
                        }
                    }
                    if adminWritable { savedCandidate(site) }
                } catch let conflict as PublicationConflict {
                    guard stoppingSites != nil, let pending = state.pending else { throw conflict }
                    let isResumed = pending.id == resumed?.id
                    if isResumed { try startDatabase(database, started: &started, purpose: .saveExisting) }
                    let backup = try protectUnpublished(pending, store: store, state: &state,
                                                        database: database, resumed: isResumed, reason: conflict.message)
                    report.messages.append(coreText("stack.stale-protected", site.name, site.id,
                                                    conflict.localizedDescription, backup.path))
                    active.setError(nil, for: site.id)
                }
                if !dashboard, let generation = saved {
                    report.messages.append(coreText("stack.saved", site.id, generation.id))
                    report.uploads.append(store.uploadConfirmed(generation.id))
                }
                report.messages += cleanupMessages.filter { !$0.isEmpty }
                if saved != nil { active.setError(nil, for: site.id) }
            } catch let mismatch as CreationMismatch where stoppingSites != nil {
                if active.recordedError(for: site.id) == nil { active.setError(mismatch.message, for: site.id) }
                report.skippedSave = true
                report.messages.append(coreText("stack.skipped-save", site.name, site.id, mismatch.localizedDescription))
            } catch {
                if error is MariaDBRestartRequired { needsRestart = true }
                let reason = active.setSaveError(StoredMessage(error), for: site.id).display
                let label = dashboard ? "\(site.name) (\(site.id))" : site.id
                errors.append("\(label): \(reason)")
            }
        }
        if active.sites.isEmpty {
            try encode(active, to: publicationFile)
            try stopUnusedFPM(keeping: [])
            if errors.isEmpty, !keepDatabaseUntilShutdown, let reason = try stopDatabaseUnlessManaged() { report.messages.append(reason) }
        } else {
            try applyPublication(active, sites: sites, settings: settings, available: available, started: &started)
        }
        if !errors.isEmpty {
            let detail = ([report.text].compactMap { $0 } + errors).joined(separator: "\n")
            if needsRestart { throw MariaDBRestartRequired(detail) }
            throw LocalWebError(detail)
        }
        return report
    }

    public func syncStatus(site id: String? = nil) throws -> [String] {
        try locked {
            let settings = try settings()
            let active = try publicationState()
            let database = Database(settings: settings, layout: layout)
            let dbRunning = owned(readRecord("mariadb", layout)) != nil
            let selected = try selectSites(readSites(settings, selecting: id), id: id).filter { $0.database != nil }
            if !selected.isEmpty { try database.verifiedDatadir(allowStopped: true) }
            return try selected.map { site in
                let store = GenerationStore(site: site, settings: settings, layout: layout)
                let state = try store.state()
                let history = try store.scan()
                let heads = history.heads.joined(separator: ", ")
                var line = coreText("stack.local-generation-shared-heads", String(describing: site.id), String(describing: state.generation ?? coreText("stack.none")), String(describing: heads.isEmpty ? coreText("stack.none") : heads))
                line += "  \(state.unsaved ? coreText("stack.unsaved-2") : coreText("stack.no-unsaved-changes"))"
                if state.pending != nil { line += coreText("stack.save-incomplete-retry-save-2") }
                if history.heads.count > 1 { line += coreText("stack.branched") }
                let knownDatabase = state.generation != nil || state.unsaved
                let databaseExists = dbRunning ? (try? database.contains(site)) ?? knownDatabase : knownDatabase
                do {
                    try store.checkOwnership { databaseExists }
                    if case .blocked(let reason) = history.decision(state, databaseExists: databaseExists) { line += "  \(reason.display)" }
                } catch { line += "  \(error.localizedDescription)" }
                for warning in history.uploadWarnings { line += "  \(warning)" }
                if let error = active.statusText(site.id), !line.contains(error) { line += "  \(error)" }
                return line
            }
        }
    }

    public func restore(site id: String, generation: String, reviewedBranch: String? = nil) throws {
        try restoreWithBackup(site: id, generation: generation, reviewedBranch: reviewedBranch)
    }

    @discardableResult
    private func restoreWithBackup(site id: String, generation: String, reviewedBranch: String?) throws -> URL {
        try locked {
            try requireDatabaseAdminReleased()
            let settings = try settings()
            let sites = try readSites(settings, selecting: id)
            guard let selectedSite = try selectSites(sites, id: id).first, selectedSite.database != nil else {
                throw LocalWebError(StoredMessage("generations.specify-site-that-uses-database"))
            }
            try requireNoResolution(selectedSite)
            try recoverUnswappedRestores()
            try requireNoBackupRestore(selectedSite.id)
            try recoverRestore(for: selectedSite)
            try requireNoDeletion(selectedSite)
            let site = try SiteRegistry.identified(selectedSite, in: settings)
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            let local = try store.ownedState { try localDatabaseExists(site, in: settings) }
            guard local.pending == nil else {
                throw LocalWebError(StoredMessage("stack.save-incomplete-retry-save-first"))
            }
            let database = Database(settings: settings, layout: layout)
            let history = try store.scan()
            func checkSelection(_ current: GenerationHistory) throws {
                guard let reviewedBranch else { return }
                guard current.issues.isEmpty, current.fingerprint == reviewedBranch,
                      current.heads.count > 1, current.heads.contains(generation) else {
                    throw LocalWebError(StoredMessage("stack.branch-selection-changed"))
                }
            }
            try checkSelection(history)
            if history.pruned.contains(generation) {
                throw LocalWebError(StoredMessage("retention.pruned-generation", generation))
            }
            var active = try publicationState()
            let protectBackup = local.unsaved || active.saveFailed(id) != false
            active.sites.remove(id)
            try drainApache()
            var started: [String] = []
            let backup: URL
            do {
                try startDatabase(database, started: &started)
                backup = try restoreGeneration(generation, store: store, database: database,
                                               selection: history.issues.isEmpty ? history.fingerprint : nil,
                                               protectBackup: protectBackup) { _ in
                    if reviewedBranch != nil { try checkSelection(store.scan()) }
                }
                active.setError(nil, for: id)
            } catch {
                active.setError(StoredMessage(error), for: id)
                try encode(active, to: publicationFile)
                if active.sites.isEmpty { try? stop("mariadb") }
                else {
                    try? applyPublication(active, sites: sites, settings: settings, available: installations(settings), started: &started)
                }
                throw error
            }
            if active.sites.isEmpty {
                try encode(active, to: publicationFile)
                try stopUnusedFPM(keeping: [])
                try stop("mariadb")
            } else {
                try applyPublication(active, sites: sites, settings: settings, available: installations(settings), started: &started)
            }
            return backup
        }
    }

    // Migration scripts hold the same .lock across this check and their client process.
    public func verifyMigrationDatabase() throws {
        try Database(settings: settings(), layout: layout).verifiedDatadir()
    }

    public func dumpMAMP(databases: [String]) throws -> URL {
        try locked { try dumpMAMPLocked(databases: databases) }
    }

    func dumpMAMPLocked(databases: [String], source: MAMPWordPressConfig? = nil,
                        detectedServer: (installation: MAMPInstallation, version: String)? = nil,
                        jobCreated: (URL) -> Void = { _ in }) throws -> URL {
        try requireRealDirectory(layout.run)
        try requireRealDirectory(layout.logs)
        return try makeMAMPDump(databases, source: source, layout: layout,
                                detectedServer: detectedServer, jobCreated: jobCreated)
    }

    public func compareMAMP(job path: URL) throws -> [String] {
        try locked { try compareMAMPLocked(job: path) }
    }

    func compareMAMPLocked(job path: URL) throws -> [String] {
        let settings = try settings()
        let job = try migrationJob(path)
        let comparison = layout.staging.appending(path: "check-\(UUID().uuidString.prefix(8))")
        for name in ["config", "run", "logs", "mariadb", "state"] {
            try directory(comparison.appending(path: name), privateAccess: true)
        }
        let temporary = LocalStack(home: comparison)
        let database = Database(settings: settings, layout: temporary.layout)
        var started: [String] = []
        let result = Result {
            try temporary.startDatabase(database, started: &started)
            let names = try fs.contentsOfDirectory(atPath: job.appending(path: "original").path)
                .filter { $0.hasSuffix(".sql") }.map { String($0.dropLast(4)) }.sorted()
            guard !names.isEmpty else { throw LocalWebError(StoredMessage("stack.there-are-no-dumps-compare")) }
            var report = coreText("stack.mysql-mariadb-comparison")
            var summary: [String] = []
            let alias = try database.serverValue("""
                SELECT COMMENT FROM information_schema.COLLATIONS WHERE COLLATION_NAME = 'utf8mb4_0900_ai_ci'
                """)
            report += coreText("stack.utf8mb4-0900-ai-ci-mariadb", String(describing: alias))
            for name in names {
                let (sql, before) = try originalDump(name, job: job)
                let site = Site(id: name, name: name, path: name, kind: .wordpress, database: name, php: nil)
                try database.prepare([site])
                try database.replace(site, sql: sql, collation: before.collation, mysql80Defaults: true)
                let after = try schemaSnapshot(name) { statement in
                    let text = try database.serverValue(statement)
                    guard text.utf8.count < 262_143 else { throw LocalWebError(StoredMessage("stack.mariadb-comparison-results-are-too-large")) }
                    return text.split(whereSeparator: \.isNewline).map(String.init)
                }
                let diff = compareSchemas(before, after)
                report += coreText("stack.default-database-collation-mysql-mariadb", String(describing: name), String(describing: before.collation), String(describing: after.collation))
                report += diff.summary + "\n"
                let count = before.tables.filter { after.tables[$0.key]?.rows == $0.value.rows }.count
                let mismatch = count != before.tables.count || count != after.tables.count
                summary.append(coreText("stack.matching-row-counts-tables-mariadb-tables", String(describing: name), String(describing: count), String(describing: before.tables.count), String(describing: after.tables.count)))
                try LocalWebCore.save(diff.details, to: job.appending(path: "\(name)-differences.tsv"))
                try encode(after, to: job.appending(path: "\(name)-mariadb.json"))
                try LocalWebCore.save(report, to: job.appending(path: "SCHEMA.md"))
                guard !mismatch else { throw LocalWebError(StoredMessage("stack.tables-or-row-counts-differ-check-schema", String(describing: name))) }
            }
            let notes = job.appending(path: "NOTES.md")
            var text = try String(contentsOf: notes, encoding: .utf8)
            let heading = coreText("stack.mariadb-11-8-test-restore")
            if let old = text.range(of: heading) { text = String(text[..<old.lowerBound]) }
            text += heading + coreText("stack.original-sql-was-kept-intact-preserve-mysql")
            try LocalWebCore.save(text, to: notes)
            return summary
        }
        try temporary.stop("mariadb")
        let summary = try result.get()
        try removeIfPresent(temporary.layout.data)
        return summary
    }

    public func importMAMP(site id: String, job path: URL, keepDatabaseRunning: Bool = false) throws {
        try locked { try importMAMPLocked(site: id, job: path, keepDatabaseRunning: keepDatabaseRunning) }
    }

    func importMAMPLocked(site id: String, job path: URL, keepDatabaseRunning: Bool,
                          previousData: URL? = nil, expected: Site? = nil) throws {
        try requireDatabaseAdminReleased()
        let settings = try settings()
        if keepDatabaseRunning, owned(readRecord("apache", layout)) != nil {
            throw LocalWebError(StoredMessage("stack.stop-apache-before-migrating"))
        }
        let job = try migrationJob(path)
        let sites = try readSites(settings, selecting: id)
        guard let selectedSite = try selectSites(sites, id: id).first, let name = selectedSite.database else {
            throw LocalWebError(StoredMessage("generations.specify-site-that-uses-database"))
        }
        if let expected, expected != selectedSite { throw CreationMismatch(cause: .registrationChanged) }
        try requireNoResolution(selectedSite)
        try recoverUnswappedRestores()
        try requireNoBackupRestore(selectedSite.id)
        try recoverRestore(for: selectedSite)
        try requireNoDeletion(selectedSite)
        let site = try SiteRegistry.identified(selectedSite, in: settings)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let history = try store.scan()
        guard !fs.fileExists(atPath: store.stateFile.path), history.records.isEmpty, history.issues.isEmpty else {
            throw LocalWebError(StoredMessage("stack.migration-blocked-by-existing-local-state-or"))
        }
        let (sql, metadata) = try originalDump(name, job: job)
        guard fs.fileExists(atPath: job.appending(path: "\(name)-mariadb.json").path) else {
            throw LocalWebError(StoredMessage("stack.run-mamp-compare-test-restoring-mariadb-first"))
        }
        let database = Database(settings: settings, layout: layout)
        var started: [String] = []
        do {
            try startDatabase(database, started: &started)
            guard try !database.contains(site) else { throw LocalWebError(StoredMessage("stack.destination-local-database-already-exists")) }
            try replaceDatabase(store, sql: sql, collation: metadata.collation, database: database,
                                state: GenerationState(unsaved: true), mysql80Defaults: true, previousData: previousData)
        } catch {
            for service in started.reversed() { try? stop(service) }
            throw error
        }
        if !keepDatabaseRunning { try stop("mariadb") }
    }

    @discardableResult
    public func stop() throws -> String? {
        try locked {
            let message = try stopLocked()
            let messages = [message, legacyDatabaseAdminNotice()].compactMap { $0 }
            return messages.isEmpty ? nil : messages.joined(separator: "\n")
        }
    }

    @discardableResult
    private func stopLocked(releaseDatabase: Bool = false, expectedDatabase: ProcessIdentity? = nil,
                            frozen: MariaDBReadLock? = nil) throws -> String? {
        var kept: String?
        _ = try settings()
        var errors: [String] = []
        let services = ["apache"] + (try deliveryPools()).sorted() + ["mariadb", snapshotDatabaseService]
        for service in services { _ = try verifiedStopRecord(service) }
        for service in services {
            do {
                if service == "mariadb", hasAdminWebRecords {
                    // Quit can release a hold, but cannot override an unknown Web user.
                    if entryIsMissing(layout.record(service)), entryIsMissing(layout.pid(service)), entryIsMissing(databaseHoldFile) { continue }
                    if releaseDatabase, try databaseAdminWebUses("stack") {
                        throw LocalWebError(StoredMessage("dbAdmin.in-use", "phpMyAdmin"))
                    }
                }
                if service == "mariadb", !releaseDatabase { kept = try stopDatabaseUnlessManaged() }
                else if service == "mariadb", let expectedDatabase {
                    try requireDatabasePeer(layout.socket(service), process: expectedDatabase)
                    if let frozen {
                        try requireServiceOrigin(service, files: layout, process: expectedDatabase)
                        try frozen.shutdown()
                        guard eventually(seconds: 12, {
                            serviceProcessState(expectedDatabase) == .stopped
                        }),
                              readRecord(service, layout)?.process == expectedDatabase else { throw CreationMismatch(cause: .serviceUnavailable) }
                        try removeIfPresent(layout.record(service))
                    } else { try stop(service, expecting: expectedDatabase) }
                } else { try stop(service) }
            }
            catch { errors.append("\(service): \(error.localizedDescription)") }
        }
        if !errors.isEmpty { throw LocalWebError(errors.joined(separator: "\n")) }
        var active = try publicationState()
        active.sites.removeAll()
        try encode(active, to: publicationFile)
        return kept
    }

    public func status(checkPages: Bool = false, detectedPHP: [PHPInstallation]? = nil) async throws -> StackStatus {
        try await status(checkPages: checkPages, detectedPHP: detectedPHP, dashboard: nil)
    }

    // Only the GUI may carry forward an explicit recheck of the same saved diagnostic.
    package func status(checkPages: Bool, detectedPHP: [PHPInstallation]?,
                        dashboard: DashboardConfiguration?) async throws -> StackStatus {
        let settings = try settings()
        let sites = try dashboard == nil ? readSites(settings) : SiteRegistry.forPublication(settings).sites
        let available = Set((detectedPHP ?? Discovery.php(in: settings.brewPrefix)).filter { $0.fpm != nil }.map(\.series))
        let active = try publicationState()
        let seriesServices = available.union(sites.compactMap(\.php)).union([active.php].compactMap { $0 })
            .map { "php-fpm-\($0)" }
        let names = ["apache", "mariadb"] + Set(seriesServices).union(recordedFPM()).sorted()
        let busy = lockIsHeld()
        async let services: [ServiceStatus] = withTaskGroup(of: ServiceStatus.self) { group in
            for name in names {
                group.addTask { await onBackground { serviceStatus(name, settings, busy: busy) } }
            }
            var statuses: [String: ServiceStatus] = [:]
            for await result in group { statuses[result.service] = result }
            return names.compactMap { statuses[$0] }
        }
        let apache = owned(readRecord("apache", layout))
        let siteResults = await withTaskGroup(of: SiteStatus.self) { group in
            for site in sites {
                group.addTask {
                    await onBackground {
                        let missingPHP = site.php.flatMap { available.contains($0) ? nil : coreText("configuration.php-fpm-was-not-found", $0) }
                        let saved = active.htaccessProblems?[site.id]
                        let cleared = dashboard?.sharedRoot == settings.sharedRoot &&
                            dashboard?.sites.first { $0.id == site.id }?.clearedHtaccess == saved
                        if let problem = site.multisitePortIssue(in: settings) ?? active.statusText(site.id)
                            ?? missingPHP ?? (cleared ? nil : saved?.display(for: site)) {
                            return SiteStatus(id: site.id, php: site.php, version: nil, error: problem,
                                              requiresReview: site.multisitePortIssue(in: settings).map { _ in true })
                        }
                        guard apache != nil, active.sites.contains(site.id) else {
                            return SiteStatus(id: site.id, php: site.php, version: nil, error: nil)
                        }
                        let version = site.php.flatMap { _ in siteVersion(site, settings) }
                        let known = site.php.map { version?.hasPrefix($0 + ".") == true } ?? true
                        let problem = known ? nil : coreText("stack.cannot-check-php-version-through-apache")
                        return SiteStatus(id: site.id, php: site.php, version: version, error: problem)
                    }
                }
            }
            var results: [String: SiteStatus] = [:]
            for await result in group { results[result.id] = result }
            return sites.compactMap { results[$0.id] }
        }
        let serviceResults = await services
        var results = siteResults
        if checkPages {
            let healthyApache = serviceResults.first { $0.service == "apache" && $0.responding }
            var targets: [PageTarget] = []
            if let apache, healthyApache?.pid == apache.pid {
                for (site, status) in zip(sites, siteResults) where active.sites.contains(site.id) && status.error == nil {
                    targets.append(PageTarget(id: site.id, creationId: site.creationId, port: settings.sitePort,
                                              path: site.webPath(in: settings), php: site.php, apache: apache))
                }
            }
            let responses = await pageMonitor.observe(targets)
            results = siteResults.map { $0.withPageResponse(responses[$0.id]) }
        }
        return StackStatus(services: serviceResults, sites: results, mode: active.currentMode, php: active.php)
    }

    /// A one-shot CLI diagnostic can wait after displaying its service snapshot.
    public func completingPageChecks(in status: StackStatus, waitUpTo limit: Duration? = nil) async -> StackStatus {
        guard status.sites.contains(where: { $0.pageCheckPending == true }) else { return status }
        let responses = await pageMonitor.finished(waitUpTo: limit)
        var result = status
        result.sites = status.sites.map { $0.pageCheckPending == true ? $0.withPageResponse(responses[$0.id]) : $0 }
        return result
    }

    public func logs(_ service: String) throws -> String {
        guard ["apache", "mariadb", "app"].contains(service) || isFPM(service) else {
            throw LocalWebError(StoredMessage("stack.unknown-service", String(describing: service)))
        }
        _ = try settings()
        let path = layout.log(service)
        guard fs.fileExists(atPath: path.path) else { return coreText("stack.no-logs-yet") }
        let file = try FileHandle(forReadingFrom: path)
        let end = try file.seekToEnd()
        try file.seek(toOffset: end > 65_536 ? end - 65_536 : 0)
        return redacted(String(decoding: try file.read(upToCount: 65_536) ?? Data(), as: UTF8.self))
    }

    public func redacted(_ message: String) -> String {
        var text = message
        var secrets: [String] = []
        if let nonce = try? String(contentsOf: layout.nonce, encoding: .utf8) { secrets.append(nonce) }
        if let accounts = try? decode(Accounts.self, from: layout.account) {
            secrets += [accounts.admin, accounts.monitor] + accounts.sites.values
        }
        for secret in secrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: coreText("stack.redacted"))
        }
        return text
    }
}

public extension LocalStack {
    var home: URL { layout.root }

    static var defaultHome: URL { LocalEnvironmentPreferences().resolve().current }

    func restoreReviewedBranchForDashboard(site id: String, generation: String, fingerprint: String) throws -> URL {
        try restoreWithBackup(site: id, generation: generation, reviewedBranch: fingerprint)
    }

    func startReviewedBranchForDashboard(site id: String, generation: String, fingerprint: String) throws {
        try locked {
            let settings = try settings()
            let sites = try SiteRegistry(settings).sites
            let site = try selectSites(sites, id: id)[0]
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            let state = try store.state()
            let history = try store.scan()
            try store.checkOwnership { try localDatabaseExists(site, in: settings) }
            guard try !databaseOperationIsActive(layout.root.appending(path: ".db-admin.lock")),
                  state.generation == generation, state.selectedHistory == fingerprint, history.fingerprint == fingerprint,
                  try store.startBlockers(state: state, history: history, ownershipError: nil, observed: nil,
                                          journals: StartJournals(self), sites: sites).isEmpty,
                  Publication([site], settings: settings, available: Set(installations(settings).keys)).problems.isEmpty
            else { throw LocalWebError(StoredMessage("stack.branch-selection-changed")) }
            try startLocked(site: id, expected: site, reviewedBranch: (generation, fingerprint))
        }
    }

    func dashboard() throws -> DashboardConfiguration? {
        try dashboard(deadline: nil)
    }

    package func dashboard(deadline: ContinuousClock.Instant?, recheckHtaccess: Bool = false,
                           previous: DashboardConfiguration? = nil) throws -> DashboardConfiguration? {
        guard fs.fileExists(atPath: layout.settings.path) else { return nil }
        return try withLocalLock(at: layout.root.appending(path: ".lock"), deadline: deadline, existingOnly: true) {
            let settings = try settings()
            let active = try publicationState()
            let journals = try StartJournals(self)
            let interrupted = journals.restores.entries.map(\.record.site)
            let database = Database(settings: settings, layout: layout)
            let dbRunning = owned(readRecord("mariadb", layout)) != nil
            let busy = try databaseOperationIsActive(layout.root.appending(path: ".db-admin.lock"))
            // Use the verified socket probe without creating a password options file.
            func observedDatabase(_ site: Site) -> Bool? {
                guard let schema = site.database else { return false }
                guard dbRunning, !busy, let result = try? database.databaseAdminQuery(
                    "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)';"
                ), result.ok else { return nil }
                return result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }
            let registry: SiteRegistry
            var rootProblems = [String]()
            do { registry = try SiteRegistry(settings, allowSharedDatabase: true) }
            catch let error as LocalWebError where journals.deletions.entries.isEmpty {
                guard case .localized("model.site-root-cannot-be-symbolic-link", _) = error.message else { throw error }
                registry = try SiteRegistry.forPublication(settings, allowSharedDatabase: true)
                rootProblems.append(error.localizedDescription)
            }
            catch where !journals.deletions.entries.isEmpty {
                // Keep the record-only recovery action reachable without offering any sites.
                return DashboardConfiguration(documentRoot: settings.htdocs, accessURL: settings.siteURL,
                    sharedRoot: settings.sharedRoot, sitePort: settings.sitePort, healthPort: settings.healthPort,
                    interruptedRestores: interrupted, recoveryProblems: journals.deletions.problems + journals.restores.problems
                        + [coreText("siteRegistry.cannot-read-site-registry")],
                    interruptedDeletions: journals.deletions.entries.map(\.record.siteID), sites: [])
            }
            let available = registry.sites.contains { $0.php != nil } ? Set(installations(settings).keys) : []
            let sites = registry.sites.map { site in
                let url = URL(string: site.webPath(in: settings), relativeTo: settings.siteURL)!.absoluteURL
                let store = GenerationStore(site: site, settings: settings, layout: layout)
                let observed = observedDatabase(site)
                let ownershipError: Error?
                do {
                    try store.checkOwnership { observed == true }
                    ownershipError = nil
                } catch {
                    ownershipError = error
                }
                let canArchive = ownershipError is CreationMismatch
                let canAdopt = site.isLegacyCreation && site.database != nil && (canArchive || interrupted.contains(site.id)) &&
                    (try? adoptionTarget(site.id, proposed: UUID(), databaseExists: { _ in observed })) != nil
                let local = Result { try store.state() }
                let shared = Result { try site.database == nil ? GenerationHistory() : store.scan() }
                var state = try? local.get()
                let saveKnown = state != nil
                if !saveKnown, let mismatch = ownershipError as? CreationMismatch,
                   case .differentCreations = mismatch.cause,
                   let data = try? SiteBackupArchive.input(store.stateFile).readToEnd() {
                    state = try? GenerationState.forReview(data).value
                }
                let history = try? shared.get()
                var reasons = store.startBlockers(state: state, history: history, ownershipError: ownershipError,
                                                  observed: observed, journals: journals, sites: registry.sites)
                if !saveKnown, state != nil {
                    reasons.removeAll { $0 == .unsaved }
                    reasons.append(.unknownSaveState)
                }
                if busy { reasons.append(.busy) }
                let saved = active.htaccessProblems?[site.id]
                var cleared: HtaccessProblem?
                if let saved, saved.display(for: site) != nil {
                    if recheckHtaccess {
                        if Publication([site], settings: settings, available: available).problems.isEmpty { cleared = saved }
                    } else if previous?.sharedRoot == settings.sharedRoot,
                              previous?.sites.first(where: { $0.id == site.id })?.clearedHtaccess == saved {
                        cleared = saved
                    }
                }
                if site.multisitePortIssue(in: settings) != nil || site.php.map({ !available.contains($0) }) == true ||
                    (dbRunning && !busy && observed == nil) || (saved?.display(for: site) != nil && cleared == nil) {
                    reasons.append(.serviceUnavailable)
                }
                let blockers = StartBlocker.ordered(reasons)
                let generations: SiteGenerations?
                if site.database != nil {
                    do {
                        if let ownershipError { throw ownershipError }
                        let state = try local.get()
                        let history = try shared.get()
                        let decision = history.decision(state, databaseExists: state.generation != nil || state.unsaved)
                        let reason: String?
                        if case .blocked(let message) = decision { reason = message.display }
                        else { reason = nil }
                        generations = SiteGenerations(
                            local: state.generation, unsaved: state.unsaved, pending: state.pending != nil,
                            newer: history.heads.count == 1 && history.heads.first != state.generation,
                            branched: history.heads.count > 1, issues: history.issues, blocked: reason,
                            entries: history.records.values.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
                                .map {
                                    var entry = GenerationSummary($0)
                                    entry.pruned = history.pruned.contains($0.id)
                                    return entry
                                },
                            latest: history.heads.count == 1 ? history.heads.first.flatMap { history.records[$0] }.map(GenerationSummary.init) : nil,
                            heads: history.heads, fingerprint: history.fingerprint,
                            canStartFromLatest: observed != false && !interrupted.contains(site.id) &&
                                history.latestForUnsavedRecovery(state) != nil,
                            canRetryPending: blockers == [.pendingDump, .missingManifest] && store.canRetryPending(state),
                            uploadWarnings: history.uploadWarnings,
                            adoptedBranch: history.heads.count > 1 && decision == .local
                                ? state.generation.flatMap { history.records[$0] }.map(GenerationSummary.init) : nil)
                    } catch {
                        generations = SiteGenerations(local: nil, unsaved: false, pending: false, newer: false,
                                                       branched: false, issues: [redacted(error.localizedDescription)],
                                                       blocked: coreText("stack.cannot-load-generation-state"), entries: [])
                    }
                } else {
                    generations = nil
                }
                var restoreRefusal: String?
                do { try requireRestoreDestination(site, settings: settings, registry: registry) }
                catch { restoreRefusal = BackupFailure.safeMessage(error)?.display ?? StartBlocker.unverifiedIdentity.guidance }
                return DashboardSite(id: site.id, name: site.name, php: site.php, usesDatabase: site.database != nil,
                                     url: url, published: active.sites.contains(site.id) && site.multisitePortIssue(in: settings) == nil,
                                     generations: generations,
                                     lastError: site.multisitePortIssue(in: settings) ?? active.recordedError(for: site.id).map { redacted($0.display) },
                                     recordedSaveFailure: active.saveFailed(site.id) == true ? active.recordedError(for: site.id).map { redacted($0.display) } : nil,
                                     canAdoptLocalData: canAdopt, canArchiveLocalData: canArchive, kind: site.kind,
                                     restoreRefusal: restoreRefusal,
                                     backupReview: try? BackupSiteReview(site: site, settings: settings),
                                     startBlocker: blockers.first, secondaryBlockers: Array(blockers.dropFirst()),
                                     comparison: RecreationComparison(site, state: state, history: history, saveStateKnown: saveKnown),
                                     clearedHtaccess: cleared)
            }
            return DashboardConfiguration(documentRoot: settings.htdocs, accessURL: settings.siteURL,
                                          sharedRoot: settings.sharedRoot, sitePort: settings.sitePort,
                                          healthPort: settings.healthPort, interruptedRestores: interrupted,
                                          recoveryProblems: journals.deletions.problems + journals.restores.problems + rootProblems,
                                          interruptedDeletions: journals.deletions.entries.map(\.record.siteID),
                                          sites: sites)
        }
    }

    // Only read the port fields from the 1.1.0 journals. A stopped service
    // still owns its saved ports, even when it has no shared registration.
    func legacyRedminePorts() -> Set<UInt16> {
        struct Binding: Decodable { let port: UInt16 }
        struct Saved: Decodable { let automaticPort: UInt16?; let manual: Binding? }
        struct Ports: Decodable { let puma: UInt16; let web: UInt16 }
        struct Install: Decodable { let ports: Ports; let lan: Binding?; let lanSettings: Saved? }
        struct Runtime: Decodable {
            struct Configuration: Decodable { let binding: Binding? }
            let configuration: Configuration
        }
        let root = layout.root.appending(path: "redmine")
        guard !entryIsMissing(root) else { return [] }
        var unreadable = 0
        defer {
            if unreadable > 0 {
                Logger(subsystem: "org.localwebstack.app", category: "ports")
                    .warning("Unreadable legacy port records: \(unreadable, privacy: .public)")
            }
        }
        var reserved: Set<UInt16> = []
        guard (try? requireRealDirectory(root)) != nil,
              let entries = try? fs.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { unreadable += 1; return reserved }
        for folder in entries {
            guard (try? requireRealDirectory(folder)) != nil else { continue }
            func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
                let file = folder.appending(path: name)
                do {
                    try requireRealDirectory(file.deletingLastPathComponent(), mayBeMissing: true)
                    if entryIsMissing(file) { return nil }
                    let reader = try SiteBackupArchive.input(file)
                    defer { try? reader.close() }
                    let data = try reader.readToEnd() ?? Data()
                    try requireUniqueJSONKeys(data)
                    return try JSONDecoder().decode(type, from: data)
                } catch { unreadable += 1; return nil }
            }
            if let install = load(Install.self, "state/install.json") {
                reserved.formUnion([install.ports.puma, install.ports.web])
                if let saved = install.lanSettings {
                    reserved.formUnion([saved.automaticPort, saved.manual?.port].compactMap { $0 })
                } else if let port = install.lan?.port { reserved.insert(port) }
            }
            if let port = load(Runtime.self, "run/lan.json")?.configuration.binding?.port { reserved.insert(port) }
        }
        return reserved
    }

    func setPorts(site: UInt16, health: UInt16) throws {
        try setPorts(site: site, health: health, fromDashboard: false)
    }

    package func setPorts(site: UInt16, health: UInt16, fromDashboard: Bool) throws {
        guard site >= 1024, health >= 1024, site != health else {
            throw LocalWebError(StoredMessage("stack.choose-different-ports-between-1024-65535"))
        }
        try locked {
            if fromDashboard { try requireNoFullRestoreJournals() }
            let settings = try settings()
            guard owned(readRecord("apache", layout)) == nil else {
                throw LocalWebError(StoredMessage("stack.stop-published-sites-before-changing-ports"))
            }
            let reserved = legacyRedminePorts()
            if let conflict = [site, health].first(where: reserved.contains) {
                throw LocalWebError(StoredMessage("stack.legacy-redmine-port", String(conflict)))
            }
            try writeLocalSettings(Settings(sharedRoot: settings.sharedRoot, brewPrefix: settings.brewPrefix,
                                            sitePort: site, healthPort: health))
        }
    }

    func diagnosticReport() -> [String] {
        var lines = Discovery.doctor()
        guard let settings = try? settings() else { return lines }
        lines.append(coreText("stack.app-ports-site-health-check", String(describing: settings.sitePort), String(describing: settings.healthPort)))
        let mamp = Discovery.mampSettings()
        for (name, value) in [("Apache", mamp.apachePort), ("Nginx", mamp.nginxPort), ("MySQL", mamp.mysqlPort)] {
            if let value, let port = UInt16(value), [settings.sitePort, settings.healthPort].contains(port) {
                lines.append(coreText("stack.warning-mamp-s-also-uses-port", String(describing: name), String(describing: port)))
            }
        }
        return lines
    }

    // spawn writes .starting. Only ready(), after the service-specific health
    // check, clears it. A successful stop removes the record altogether.
    func serviceProgress(previous: [ServiceStatus], tracked: Set<String>) -> [String: DashboardServiceProgress] {
        let busy = lockIsHeld()
        let services = tracked.union(previous.map(\.service)).union(recordedFPM()).union(["apache", "mariadb"])
        var result: [String: DashboardServiceProgress] = [:]
        for service in services where service == "apache" || service == "mariadb" || isFPM(service) {
            guard let record = readRecord(service, layout) else {
                if entryIsMissing(layout.record(service)) {
                    result[service] = DashboardServiceProgress(state: .stopped, error: nil)
                }
                continue
            }
            let state: ServiceState
            let process = owned(record)
            switch record.transition {
            case .starting where busy: state = .starting
            case .stopping where busy: state = .stopping
            case .failed:
                // A failed reload can leave the previous, healthy process serving.
                let wasRunning = previous.contains { $0.service == service && $0.state == .running && $0.pid == process?.pid }
                state = process != nil && wasRunning ? .running : .failed
            case nil:
                guard let process else {
                    result[service] = DashboardServiceProgress(state: .stopped, error: nil)
                    continue
                }
                // A prior health failure for this same process needs a fresh check.
                let prior = previous.first { $0.service == service && $0.pid == process.pid }
                if prior?.state == .unresponsive { continue }
                state = .running
            default:
                continue
            }
            let error = (record.errorMessage?.display ?? record.error).map(redacted)
            result[service] = DashboardServiceProgress(state: state, error: error)
        }
        return result
    }

    @discardableResult
    func stopAndSave(retrying failedSites: Set<String> = []) throws -> DatabaseSaveReport {
        try shutDown(saveChanges: true, retrying: failedSites, quitting: false)
    }

    enum ShutdownProgress: Sendable {
        case saving(String?), stopping
    }

    // Preview the same candidates without taking the operation lock or scanning shared history.
    // Shutdown always rechecks them under the lock.
    package func stopSavesDatabase(retrying failedSites: Set<String>) -> Bool {
        (try? !shutdownSaveSites(settings(), active: publicationState(), retrying: failedSites).isEmpty) ?? false
    }

    private func shutdownSaveSites(_ settings: Settings, active: PublishedSites,
                                   retrying failedSites: Set<String>, skipped: (Site) -> Void = { _ in }) throws -> [Site] {
        let writable = try databaseSaveRegistrations()
        guard let records = try? resolutionRecords() else { throw LocalWebError(StoredMessage("resolution.pending")) }
        return try readSites(settings).filter { site in
            guard let schema = site.database, !resolutionBlocks(site, records: records) else { return false }
            if !entryIsMissing(try backupJournal(site.id)) {
                skipped(site)
                return false
            }
            if writable[schema] == site.id + ":" + (site.creationId?.uuidString ?? "") { return true }
            if active.sites.contains(site.id) || failedSites.contains(site.id) ||
                active.saveFailed(site.id) == true { return true }
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            // A state that cannot be read must reach the save path and report the error.
            guard let state = try? store.state() else { return true }
            return state.unsaved || state.pending != nil
        }
    }

    @discardableResult
    func shutDown(saveChanges: Bool, retrying failedSites: Set<String> = [], quitting: Bool = true,
                  progress: (ShutdownProgress) -> Void = { _ in }) throws -> DatabaseSaveReport {
        try shutDown(saveChanges: saveChanges, retrying: failedSites, quitting: quitting, afterDump: { _ in }, progress: progress)
    }

    @discardableResult
    internal func shutDown(saveChanges: Bool, retrying failedSites: Set<String> = [], quitting: Bool = true,
                  afterDump: (MariaDBReadLock?) -> Void,
                  progress: (ShutdownProgress) -> Void = { _ in }) throws -> DatabaseSaveReport {
        guard fs.fileExists(atPath: layout.settings.path) else { return DatabaseSaveReport() }
        let quitLog = Logger(subsystem: "org.localwebstack.app", category: "quit")
        quitLog.info("Shutdown waiting for stack lock")
        func perform() throws -> DatabaseSaveReport {
            try locked {
                if quitting && saveChanges {
                    for service in ["apache", "mariadb", snapshotDatabaseService] + (try deliveryPools()) {
                        _ = try verifiedStopRecord(service)
                    }
                    try drainApache()
                }
                let legacyWeb = legacyDatabaseAdminNotice()
                if quitting && hasAdminWebRecords && legacyWeb == nil { try stopDatabaseAdminLocked() }
                var skipped: [Site] = []
                func candidatesForShutdown() throws -> [Site] {
                    skipped.removeAll()
                    return try shutdownSaveSites(settings(), active: publicationState(), retrying: failedSites) { skipped.append($0) }
                }
                var initialCandidates = try saveChanges ? candidatesForShutdown() : []
                var attempted = Set(initialCandidates.map(\.id))
                let frozen: (lock: MariaDBReadLock, process: ProcessIdentity)?
                do {
                    if quitting && saveChanges {
                        // Both shutdown locks are held. A leftover dbsave would
                        // otherwise block the managed write freeze for every site.
                        try releaseBackupDatabase(settings(), forShutdown: true)
                        frozen = try freezeManagedWritesForShutdown()
                    } else { frozen = nil }
                } catch { throw ShutdownSaveFailure(attemptedSites: attempted, errorDescription: error.localizedDescription, requiresDatabaseRestart: false) }
                defer { frozen?.lock.release() }
                if frozen != nil {
                    initialCandidates = try candidatesForShutdown()
                    attempted.formUnion(initialCandidates.map(\.id))
                }
                var confirmed: [Site] = []
                var published: [String: Site] = [:]
                let held = try quitting ? verifiedHeldDatabaseForQuit() : nil
                if let held, let frozen, frozen.process != held { throw CreationMismatch(cause: .serviceUnavailable) }
                let expectedDatabase = frozen?.process ?? held

                quitLog.info("Shutdown acquired stack lock")
                cleanComparisonFiles()
                var report = DatabaseSaveReport()
                if saveChanges {
                    quitLog.info("Checking which databases need saving")
                    let sites = initialCandidates
                    quitLog.info("Save candidates checked: \(sites.count, privacy: .public)")
                    let candidates = Set(sites.map(\.id))
                    if !candidates.isEmpty {
                        progress(.saving(sites.count == 1 ? sites.first?.name : nil))
                        do {
                            quitLog.info("Database saving started")
                            report = try saveLocked(site: nil, allStopping: candidates, dashboard: true, keepDatabaseUntilShutdown: frozen != nil,
                                                    verifySnapshot: { afterDump(frozen?.lock); try frozen?.lock.verify() }, publishedSite: { published[$0.id] = $0 }, savedCandidate: { confirmed.append($0) }) {
                                quitLog.info("Saving database for site \($0, privacy: .private)")
                                progress(.saving($0))
                            }
                            quitLog.info("Database saving completed")
                        } catch {
                            var detail = error.localizedDescription
                            do { if frozen == nil { try stopLocked() } }
                            catch let stopError { detail += "\n" + stopError.localizedDescription }
                            throw ShutdownSaveFailure(attemptedSites: candidates, errorDescription: redacted(detail),
                                                      requiresDatabaseRestart: error is MariaDBRestartRequired)
                        }
                    }
                }
                for site in skipped { report.skipFullRestore(site) }
                progress(.stopping)
                quitLog.info("Stopping stack services")
                do {
                    if let reason = try stopLocked(releaseDatabase: quitting, expectedDatabase: expectedDatabase, frozen: frozen?.lock),
                       !report.messages.contains(reason) { report.messages.append(reason) }
                } catch where frozen != nil {
                    throw ShutdownSaveFailure(attemptedSites: attempted, errorDescription: error.localizedDescription, requiresDatabaseRestart: false)
                }
                if quitting {
                    try removeIfPresent(databaseHoldFile)
                    if frozen != nil {
                        // Retain the skipped owner's write marker on disk for the next save.
                        let remaining = try acknowledgeDatabaseSaves(confirmed).filter { schema, owner in
                            !skipped.contains { site in
                                site.database == schema && site.creationId.map { owner == site.id + ":" + $0.uuidString } == true
                            }
                        }
                        guard remaining.isEmpty else {
                            throw ShutdownSaveFailure(attemptedSites: attempted, errorDescription: coreText("dbAdmin.unresolved-saves", remaining.keys.sorted().joined(separator: ", ")), requiresDatabaseRestart: false)
                        }
                        for site in published.values.sorted(by: { $0.id < $1.id }) {
                            report.messages.append(automaticCleanup(GenerationStore(site: site, settings: try settings(), layout: layout), afterPublication: true))
                        }
                    }
                }
                if let legacyWeb, !report.messages.contains(legacyWeb) { report.messages.append(legacyWeb) }
                quitLog.info("Shutdown work completed")
                return report
            }
        }
        return try Database.$shutdownPhase.withValue(quitting ? "quit" : "stop") {
            try quitting ? withDatabaseAdminLock(perform) : perform()
        }
    }
}

extension LocalStack {
    func settings() throws -> Settings {
        let settings = try readLocalSettings()
        if entryIsMissing(settings.sharedRoot) {
            throw LocalWebError(StoredMessage("stack.data-folder-not-found-if-it-moved", String(describing: settings.sharedRoot.path)))
        }
        try requireRealDirectory(settings.htdocs)
        return settings
    }

    func writeLocalSettings(_ settings: Settings) throws {
        var fields = try configurationObject(at: layout.settings)
        let updates = try configurationObject(JSONEncoder().encode(settings))
        fields.merge(updates) { _, new in new }
        try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
            .write(to: layout.settings, options: .atomic)
    }

    func readLocalSettings() throws -> Settings {
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups] {
            try requireRealDirectory(folder)
        }
        let settings: Settings
        do { settings = try decode(Settings.self, from: layout.settings) }
        catch { throw LocalWebError(StoredMessage("stack.cannot-read-local-root-run-init-first")) }
        guard settings.sitePort >= 1024, settings.healthPort >= 1024,
              settings.sitePort != settings.healthPort else {
            throw LocalWebError(StoredMessage("stack.invalid-port-local-settings"))
        }
        return settings
    }

    func readSites(_ settings: Settings, allowSharedDatabase: Bool = false, requiringUnusedID id: String? = nil,
                   selecting target: String? = nil) throws -> [Site] {
        let registry = try SiteRegistry(settings, allowSharedDatabase: allowSharedDatabase)
        if let id {
            try registry.requireUnusedID(id)
            try SiteRegistry.requireNoLegacyData(id, in: settings, layout: layout)
        }
        if let target { try registry.requireSupportedID(target) }
        return registry.sites
    }

    func selectedPHP(kind: SiteKind, requested: String?, available: [String: PHPInstallation]) throws -> String? {
        guard kind != .staticSite else { return nil }
        let series = requested ?? (available["8.6"] != nil ? "8.6" : available.keys.sorted {
            $0.compare($1, options: .numeric) == .orderedAscending
        }.last)
        guard let series, available[series] != nil else { throw LocalWebError(StoredMessage("stack.requested-php-fpm-was-not-found")) }
        return series
    }

    func installations(_ settings: Settings) -> [String: PHPInstallation] {
        Dictionary(uniqueKeysWithValues: Discovery.php(in: settings.brewPrefix).filter { $0.fpm != nil }
            .map { ($0.series, $0) })
    }

    func locked<T>(wait: Bool = true, deadline: ContinuousClock.Instant? = nil, _ body: () throws -> T) throws -> T {
        try withLocalLock(at: layout.root.appending(path: ".lock"), wait: wait, deadline: deadline, body)
    }

    func withLocalLock<T>(at file: URL, wait: Bool = true, deadline: ContinuousClock.Instant? = nil,
                          existingOnly: Bool = false, _ body: () throws -> T) throws -> T {
        // A dashboard read no longer creates the lock that subsequent read-only
        // queries (including the vault destination) used to find in an empty root.
        // Reject the snapshot if a writer appears. Never bypass a vault lock.
        if existingOnly, file == layout.root.appending(path: ".lock"), entryIsMissing(file) {
            do { return try observingDatabaseLocks([file]) { _ in try body() } }
            catch is DatabaseObservationBusy { throw LocalLockTimeout() }
        }
        let mode = existingOnly ? O_RDONLY : O_CREAT | O_RDWR
        let fd = open(file.path, mode | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LocalWebError(StoredMessage("stack.cannot-open-local-root-run-init-set")) }
        defer { close(fd) }
        while flock(fd, LOCK_EX | (wait && deadline == nil ? 0 : LOCK_NB)) != 0 {
            if let deadline, errno == EWOULDBLOCK {
                guard ContinuousClock.now < deadline else { throw LocalLockTimeout() }
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            if !wait && errno == EWOULDBLOCK { throw LocalWebError(StoredMessage("stack.another-operation-using-local-database")) }
            if errno != EINTR { throw LocalWebError(StoredMessage("stack.cannot-lock-local-root")) }
        }
        return try body()
    }

    func lockIsHeld() -> Bool {
        (try? databaseOperationIsActive(layout.root.appending(path: ".lock"))) ?? false
    }

    func isFPM(_ name: String) -> Bool {
        name.hasPrefix("php-fpm-") && validSeries(String(name.dropFirst("php-fpm-".count)))
    }

    func withServicesStoppedForEnvironmentSwitch<T>(
        checkProcess: (ProcessIdentity) -> RecordedProcessState, _ body: () throws -> T
    ) throws -> T {
        // An uninitialized root has no runtime directory or lock to inspect.
        guard !entryIsMissing(layout.run) || !entryIsMissing(layout.root.appending(path: ".lock")) else {
            try requireNoFullRestoreJournals()
            try requireNoResolutions()
            guard entryIsMissing(layout.settings) else {
                throw LocalWebError(StoredMessage("environment.cannot-check-services"))
            }
            return try body()
        }
        let result = try locked(wait: false) {
            try requireNoFullRestoreJournals()
            try requireNoResolutions()
            let fpm: [String]
            if entryIsMissing(layout.run) {
                guard entryIsMissing(layout.settings) else {
                    throw LocalWebError(StoredMessage("environment.cannot-check-services"))
                }
                fpm = []
            } else {
                try requireRealDirectory(layout.run)
                fpm = try recordedFPM(in: fs.contentsOfDirectory(atPath: layout.run.path))
            }
            for service in ["apache", "mariadb", snapshotDatabaseService] + fpm {
                guard !entryIsMissing(layout.record(service)) else { continue }
                guard let record = readRecord(service, layout) else {
                    throw LocalWebError(StoredMessage("environment.cannot-check-services"))
                }
                guard let process = record.process else { continue }
                switch checkProcess(process) {
                case .stopped: continue
                case .running:
                    throw LocalWebError(StoredMessage("environment.services-running"))
                case .unknown:
                    throw LocalWebError(StoredMessage("environment.cannot-check-services"))
                }
            }
            return try body()
        }
        return result
    }

    private func recordedFPM(in entries: [String]) -> [String] {
        entries.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.filter(isFPM)
    }

    func recordedFPM() -> [String] {
        recordedFPM(in: (try? fs.contentsOfDirectory(atPath: layout.run.path)) ?? [])
    }

    func deliveryPools() throws -> [String] {
        try requireRealDirectory(layout.run)
        let entries = try fs.contentsOfDirectory(atPath: layout.run.path)
        let pools = recordedFPM(in: entries)
        for name in entries where name.hasSuffix(".pid") {
            let service = String(name.dropLast(4))
            if isFPM(service), !pools.contains(service) { throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", service)) }
        }
        for service in pools {
            guard let record = readRecord(service, layout) else { throw CreationMismatch(cause: .serviceUnavailable) }
            if let process = record.process {
                switch checkRecordedProcess(process) {
                case .running: try requireServiceOrigin(service, files: layout, process: process)
                case .unknown: throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", service))
                case .stopped:
                    if !entryIsMissing(layout.pid(service)) { throw CreationMismatch(cause: .serviceUnavailable) }
                }
            } else if !entryIsMissing(layout.pid(service)) { throw CreationMismatch(cause: .serviceUnavailable) }
        }
        return pools
    }

    func update(_ sites: [Site], changed: Site, settings: Settings,
                available: [String: PHPInstallation], change: SiteRegistry.Change) throws {
        func writeRegistration() throws {
            try SiteRegistry.apply(change, id: changed.id, in: settings, layout: layout)
        }
        guard owned(readRecord("apache", layout)) != nil else {
            try writeRegistration()
            return
        }
        let active = try publicationState()
        if case .add = change, changed.database != nil, active.currentMode != .site {
            // Publish the new deny rule before committing the shared registration.
            let publication = Publication([], settings: settings, available: [])
            var started: [String] = []
            do {
                try applyApache(settings, publication: publication, started: &started, htdocs: active.htdocs(sites)) {
                    try writeRegistration()
                }
            } catch {
                throw rollback(started, failure: "apache", error: error)
            }
            return
        }
        guard active.sites.contains(changed.id) else {
            try writeRegistration()
            return
        }
        let publication = Publication([changed], settings: settings, available: Set(available.keys))
        if let reason = publication.problems[changed.id] { throw LocalWebError(reason) }
        var started: [String] = []
        var errors: [String] = []
        try applyPublication(active, sites: sites, settings: settings, available: available, started: &started,
                             preparingDatabaseFor: changed.id, beforeCommit: writeRegistration, skipped: { errors.append($0) })
        if !errors.isEmpty { throw LocalWebError(errors.joined(separator: "\n")) }
    }

    private func fpmLaunch(_ series: String, settings: Settings, folder: URL,
                           config: URL) throws -> (arguments: [String], environment: [String: String]) {
        let homebrew = settings.brewPrefix.appending(path: "etc/php/\(series)")
        let scan = homebrew.appending(path: "conf.d").path
        guard !scan.contains(":"), !folder.path.contains(":") else {
            throw LocalWebError(StoredMessage("stack.colons-are-unsupported-php-configuration-directory-paths", String(describing: SharedConfiguration.phpName)))
        }
        var environment = serviceEnvironment
        environment["PHP_INI_SCAN_DIR"] = "\(scan):\(folder.path)"
        let ini = homebrew.appending(path: "php.ini")
        let primary = fs.fileExists(atPath: ini.path) ? ["-c", ini.path] : []
        return (["-y", config.path] + primary, environment)
    }

    private func validateFPM(_ series: String, binary: URL, settings: Settings, folder: URL, ini: Data) throws {
        let service = "php-fpm-\(series)"
        let config = try fpmConfiguration(service, layout: layout, folder: folder, sharedINI: ini)
        let launch = try fpmLaunch(series, settings: settings, folder: folder, config: config)
        let test = command(binary, launch.arguments + ["-t"], environment: launch.environment)
        // PHP reports some INI parse/startup failures to stderr while returning success from -t.
        let reportedError = test.text.split(whereSeparator: \.isNewline).contains {
            $0.hasPrefix("PHP:") || $0.hasPrefix("PHP Warning:") || $0.hasPrefix("PHP Fatal error:")
                || $0.hasPrefix("Warning:") || $0.hasPrefix("Fatal error:")
        }
        guard test.ok, !reportedError else {
            let detail = test.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LocalWebError(.joined([
                StoredMessage("stack.php-fpm-t-failed-php", SharedConfiguration.phpName, series),
                detail.isEmpty ? StoredMessage("database.exit-code", String(test.code)) : .text(detail),
            ], separator: ""))
        }
    }

    func startFPM(_ series: String, settings: Settings, available: [String: PHPInstallation],
                  started: inout [String], sharedINI: Data? = nil) throws {
        let service = "php-fpm-\(series)"
        guard let binary = available[series]?.fpm else { throw LocalWebError(StoredMessage("stack.php-was-not-found", String(describing: series))) }
        let folder = layout.config.appending(path: "\(service).d")
        let previous = try? Data(contentsOf: folder.appending(path: "90-shared.ini"))
        if let sharedINI, previous != sharedINI { try stop(service) }
        if owned(readRecord(service, layout)) == nil {
            try Endpoint.unix(layout.socket(service).path).checkUnused()
            let ini = sharedINI ?? previous ?? Data()
            if sharedINI == nil {
                let candidate = layout.config.appending(path: "fpm-candidate-\(UUID().uuidString)")
                defer { try? removeIfPresent(candidate) }
                try validateFPM(series, binary: binary, settings: settings, folder: candidate, ini: ini)
            }
            let config = try fpmConfiguration(service, layout: layout, folder: folder, sharedINI: ini)
            let launch = try fpmLaunch(series, settings: settings, folder: folder, config: config)
            try directory(layout.run.appending(path: "\(service)-sessions"), privateAccess: true)
            started.append(service)
            try spawn(service, executable: binary, arguments: launch.arguments, layout: layout,
                      environment: launch.environment, reapOnExit: true)
        }
        guard eventually(seconds: 3, {
            owned(readRecord(service, layout)) != nil && FastCGI.ping(layout.socket(service))
        }) else { throw LocalWebError(StoredMessage("stack.php-fpm-did-not-respond-direct-ping")) }
        try ready(service)
    }

    var serviceEnvironment: [String: String] {
        var env = commandEnvironment
        env["HOME"] = layout.root.path
        return env
    }

    private var appliedApacheInclude: URL { layout.config.appending(path: "shared-apache.conf") }

    private func validateApache(_ settings: Settings, publication: Publication, htdocs: HtdocsPublication?,
                                sharedApache: Data?) throws {
        let candidate = layout.config.appending(path: "httpd-candidate-\(UUID().uuidString)")
        try directory(candidate, privateAccess: true)
        defer { try? removeIfPresent(candidate) }
        let include = candidate.appending(path: "apache.conf")
        if let sharedApache { try sharedApache.write(to: include, options: .atomic) }
        let mime = candidate.appending(path: "mime.types")
        try LocalWebCore.save(apacheMimeTypes, to: mime)
        let config = candidate.appending(path: "httpd.conf")
        try LocalWebCore.save(apacheConfiguration(settings, layout: layout, publication: publication,
                                                  revision: "candidate", htdocs: htdocs,
                                                  sharedInclude: sharedApache == nil ? nil : include, mimeTypes: mime), to: config)
        let test = command(settings.httpd, ["-t", "-f", config.path], environment: serviceEnvironment)
        let detail = test.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard test.ok else {
            throw LocalWebError(.joined([
                StoredMessage("stack.httpd-t-failed", SharedConfiguration.apacheName),
                detail.isEmpty ? StoredMessage("database.exit-code", String(test.code)) : .text(detail),
            ], separator: ""))
        }
    }

    func applyApache(_ settings: Settings, publication: Publication, started: inout [String],
                     htdocs: HtdocsPublication? = nil, sharedApache: Data? = nil, admitting: String? = nil,
                     resolution: ResolutionRun? = nil, restorePrevious: Bool = true,
                     verify: () throws -> Void = {}, commit: () throws -> Void) throws {
        if htdocs != nil {
            try requireNoFullRestoreJournals()
            try requireNoResolutions()
        }
        try requireBackupPublication(publication.sites, admitting: admitting, allowing: resolution?.record)
        let previousProcess = owned(try verifiedStopRecord("apache"))
        if previousProcess == nil {
            try Endpoint.tcp(settings.sitePort).checkUnused()
            try Endpoint.tcp(settings.healthPort).checkUnused()
        }
        let revision = UUID().uuidString
        let previousInclude = try? Data(contentsOf: appliedApacheInclude)
        if sharedApache == nil {
            try validateApache(settings, publication: publication, htdocs: htdocs, sharedApache: previousInclude)
        }
        let config = try apacheConfiguration(settings, layout: layout, publication: publication,
                                             revision: revision, htdocs: htdocs,
                                             sharedInclude: (sharedApache ?? previousInclude) == nil ? nil : appliedApacheInclude)
        try prepareHealth(layout: layout, publication: publication, newNonce: previousProcess == nil)

        let previous = try? Data(contentsOf: layout.apache)
        try verify()
        var allowRollback = restorePrevious
        do {
            if let sharedApache { try sharedApache.write(to: appliedApacheInclude, options: .atomic) }
            try LocalWebCore.save(config, to: layout.apache)
            if let previousProcess {
                guard signalOwned(previousProcess, SIGUSR1) else { throw LocalWebError(StoredMessage("stack.cannot-reload-apache-gracefully")) }
            } else {
                try resolution?.fault(.apache)
                started.append("apache")
                try spawn("apache", executable: settings.httpd, arguments: ["-f", layout.apache.path, "-DFOREGROUND"],
                          layout: layout, environment: serviceEnvironment, reapOnExit: true)
            }
            guard eventually(seconds: 5, { healthy("apache", settings, revision: revision) }) else {
                throw LocalWebError(StoredMessage("stack.apache-didn-t-respond-health-check-its"))
            }
            for site in publication.sites {
                guard let series = site.php else { continue }
                guard eventually(seconds: 2, { siteVersion(site, settings)?.hasPrefix(series + ".") == true }) else {
                    throw LocalWebError(StoredMessage("stack.cannot-verify-php-site-through-apache", String(describing: site.id), String(describing: series)))
                }
            }
            try ready("apache")
            do { try verify() }
            catch { allowRollback = false; throw error }
            try commit()
        } catch {
            do {
                if sharedApache != nil {
                    if let previousInclude { try previousInclude.write(to: appliedApacheInclude, options: .atomic) }
                    else { try removeIfPresent(appliedApacheInclude) }
                }
                // The caller will regenerate a verified subset or stop Apache.
                // Never reload an older config containing an excluded site.
                if allowRollback {
                    if let previous { try previous.write(to: layout.apache, options: .atomic) }
                    else { try removeIfPresent(layout.apache) }
                    if let previousProcess, previous != nil {
                        guard signalOwned(previousProcess, SIGUSR1) else {
                            throw LocalWebError(StoredMessage("stack.cannot-send-reload-signal-original-apache-process"))
                        }
                    }
                }
            } catch let restoreError {
                throw LocalWebError(.localized("stack.recovery", [StoredMessage(error), StoredMessage(restoreError)]))
            }
            throw error
        }
    }

    func stopFailedPublication(_ state: PublishedSites, after failure: Error, run: BackupRun? = nil) throws -> Never {
        var stopped = state
        stopped.sites.removeAll()
        do { try stop("apache") }
        catch { throw LocalWebError(.localized("stack.recovery", [StoredMessage(failure), StoredMessage(error)])) }
        let notice = StoredMessage("stack.publication-stopped")
        run?.reportExcludedSites([notice])
        try rethrowAfterCleanup(LocalWebError(.joined([StoredMessage(failure), notice], separator: "\n"))) {
            try encode(stopped, to: publicationFile)
            if unlink(layout.apache.path) != 0 && errno != ENOENT { throw POSIXError(.EIO) }
        }
    }

    func ready(_ service: String) throws {
        guard var record = readRecord(service, layout), owned(record) != nil else {
            throw LocalWebError(StoredMessage("stack.process-exited", String(describing: service)))
        }
        record.transition = nil
        record.error = nil
        try encode(record, to: layout.record(service))
    }

    func stopUnusedFPM(keeping series: Set<String>) throws {
        let wanted = Set(series.map { "php-fpm-\($0)" })
        for service in try deliveryPools() where !wanted.contains(service) { try stop(service) }
    }

    func verifiedStopRecord(_ service: String) throws -> ServiceRecord? {
        let observed = readRecord(service, layout)
        let process = owned(observed)
        if observed == nil && (!entryIsMissing(layout.record(service)) || !entryIsMissing(layout.pid(service))) { throw CreationMismatch(cause: .serviceUnavailable) }
        if let root = observed?.launchRoot, root != (try FolderIdentity(layout.root)) {
            throw LocalWebError(StoredMessage("stack.foreign-service-record", service))
        }
        if let child = observed?.process, process == nil,
           serviceProcessState(child) != .stopped {
            throw LocalWebError(StoredMessage("stack.foreign-service-record", service))
        }
        if let process {
            try requireServiceOrigin(service, files: layout, process: process)
            let native = layout.pid(service)
            if !entryIsMissing(native) {
                guard canonical(native).path == native.path,
                      try String(contentsOf: native, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == String(process.pid)
                else { throw LocalWebError(StoredMessage("stack.foreign-service-record", service)) }
            }
        } else if !entryIsMissing(layout.pid(service)) {
            throw LocalWebError(StoredMessage("stack.foreign-service-record", service))
        }
        return observed
    }

    static let serviceStopTimeout: TimeInterval = 8

    func stop(_ service: String, expecting expected: ProcessIdentity? = nil) throws {
        let observed = try verifiedStopRecord(service)
        let process = owned(observed)
        if let child = observed?.process, process == nil, serviceProcessState(child) != .stopped { throw CreationMismatch(cause: .serviceUnavailable) }
        if let expected, process != expected { throw CreationMismatch(cause: .serviceUnavailable) }
        if var record = observed, let process {
            record.transition = .stopping
            record.error = nil
            try encode(record, to: layout.record(service))
            _ = signalOwned(process, SIGTERM)
            _ = signalOwned(process, SIGCONT)
            guard eventually(seconds: Self.serviceStopTimeout, { serviceProcessState(process) == .stopped }) else {
                throw LocalWebError(StoredMessage("stack.cannot-confirm-that-service-stopped"))
            }
        }
        if let expected, readRecord(service, layout)?.process != expected { throw CreationMismatch(cause: .serviceUnavailable) }
        try removeIfPresent(layout.record(service))
    }

    func rollback(_ started: [String], failure: String, error: Error) -> any Error {
        let reason = StoredMessage(error)
        var messages: [StoredMessage] = [.joined([.text(failure), reason], separator: ": ")]
        for service in started.reversed() {
            do { try stop(service) }
            catch { messages.append(.localized("stack.rollback", [.text(service), StoredMessage(error)])) }
        }
        let previous = readRecord(failure, layout)
        let record = ServiceRecord(process: previous?.process, transition: .failed, error: reason.legacyText,
                                   dataDirectory: previous?.dataDirectory, databaseAdminIntent: previous?.databaseAdminIntent,
                                   launchRoot: previous?.launchRoot, errorMessage: reason.localizedRecord)
        do { try encode(record, to: layout.record(failure)) }
        catch { messages.append(.localized("stack.recording-startup-failure", [StoredMessage(error)])) }
        let message = StoredMessage.joined(messages, separator: "\n")
        if error is MariaDBRestartRequired { return MariaDBRestartRequired(message) }
        return LocalWebError(message)
    }

    func healthy(_ name: String, _ settings: Settings, revision: String? = nil) -> Bool {
        guard owned(readRecord(name, layout)) != nil else { return false }
        switch name {
        case "apache":
            guard let nonce = try? String(contentsOf: layout.nonce, encoding: .utf8),
                  matches(nonce, #"^[0-9a-f]{64}\z"#) else { return false }
            return httpBody(settings.healthPort, path: "/health.txt", revision: revision) == nonce
        case "mariadb":
            return Database(settings: settings, layout: layout).ping()
        default:
            return FastCGI.ping(layout.socket(name))
        }
    }

    func siteVersion(_ site: Site, _ settings: Settings) -> String? {
        guard let nonce = try? String(contentsOf: layout.nonce, encoding: .utf8),
              matches(nonce, #"^[0-9a-f]{64}\z"#),
              let version = httpBody(settings.healthPort, path: "/probe-\(site.id).php", nonce: nonce),
              matches(version, #"^[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.+_-]*\z"#) else { return nil }
        return version
    }

    func serviceStatus(_ name: String, _ settings: Settings, busy: Bool) -> ServiceStatus {
        let record = readRecord(name, layout)
        let process = owned(record)
        let responding = process.map { candidate in
            let ok = name == "mariadb" ? Database(settings: settings, layout: layout).observedPing() : healthy(name, settings)
            return ok && identity(candidate.pid) == candidate
        } ?? false
        let state: ServiceState
        if busy, record?.transition == .stopping { state = .stopping }
        else if responding { state = .running }
        else if busy, record?.transition == .starting { state = .starting }
        else if process != nil { state = .unresponsive }
        else if record?.transition == .failed { state = .failed }
        else { state = .stopped }
        let error: String?
        var optionsError: String?
        if name == "mariadb", process != nil, !responding {
            do { try Database(settings: settings, layout: layout).requirePrivateOptionsDirectory() }
            catch { optionsError = error.localizedDescription }
        }
        if let optionsError {
            error = optionsError
        } else if name == "mariadb", process != nil, record?.dataDirectory == nil {
            error = MariaDBRestartRequired.reason
        } else {
            error = (record?.errorMessage?.display ?? record?.error).map(redacted) ?? (state == .unresponsive ? coreText("stack.service-did-not-respond-its-health-check") : nil)
        }
        return ServiceStatus(service: name, state: state, alive: process != nil, responding: responding,
                             pid: process?.pid, checkedAt: Date(), error: error)
    }
}

func requireRealDirectory(_ url: URL, mayBeMissing: Bool = false) throws {
    var info = stat()
    if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { return }
    if errno == ENOENT && mayBeMissing && !fs.fileExists(atPath: url.path) {
        // A dangling symlink still has an lstat entry.
        if (try? fs.destinationOfSymbolicLink(atPath: url.path)) == nil { return }
    }
    throw LocalWebError(StoredMessage("stack.cannot-verify-real-directory", String(describing: url.path)))
}

private func onBackground<T: Sendable>(_ action: @escaping @Sendable () -> T) async -> T {
    let language = Localization.language
    return await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: Localization.$languageOverride.withValue(language, operation: action))
        }
    }
}

enum SaveFailure {
    static let key = "stack.unsaved"
    // Keep the 0.7.1 marker readable in publication.json.
    static let prefix = "未保存（"
    static let suffix = "）"
}

struct PublishedSites: Codable {
    // Only portable registration fields belong in publication.json. Local
    // filesystem identities are meaningful only for a single maintenance run.
    struct Registration: Codable, Equatable {
        let creationId: UUID?
        let path: String
        let database: String?

        init(_ site: Site) {
            creationId = site.creationId
            path = site.path
            database = site.database
        }
    }

    var sites: Set<String> = [] {
        didSet {
            for id in oldValue.subtracting(sites) { registrations?[id] = nil }
        }
    }
    var registrations: [String: Registration]?

    func matches(_ site: Site) -> Bool {
        guard let saved = registrations?[site.id] else { return true } // Adopt legacy entries once.
        return saved == Registration(site)
    }

    mutating func recordPublication(_ publication: Publication, registered: [Site]) {
        sites = Set(publication.sites.map(\.id))
        registrations = Dictionary(uniqueKeysWithValues: registered.filter { sites.contains($0.id) }.map {
            ($0.id, Registration($0))
        })
    }

    mutating func exclude(_ id: String, reason: StoredMessage) {
        sites.remove(id)
        if saveFailed(id) == false { setError(reason, for: id) }
    }

    var errors: [String: String] = [:]
    var mode: StackMode?
    var php: String?
    var errorMessages: [String: StoredMessage]?
    enum ErrorKind: String, Codable { case save, other }
    var errorKinds: [String: ErrorKind]?

    func recordedError(for id: String) -> StoredMessage? {
        errorMessages?[id] ?? errors[id].map(StoredMessage.text)
    }

    // Preserve the CLI's legacy bilingual rendering only. This value is never
    // used for retry, backup protection or deletion eligibility.
    func statusText(_ id: String) -> String? {
        if let message = errorMessages?[id] { return message.display }
        guard let text = errors[id], text.hasPrefix(SaveFailure.prefix), text.hasSuffix(SaveFailure.suffix)
        else { return errors[id] }
        let detail = text.dropFirst(SaveFailure.prefix.count).dropLast(SaveFailure.suffix.count)
        return StoredMessage(SaveFailure.key, String(detail)).display
    }

    // A pre-typed record cannot establish that it was safe to discard a DB.
    func saveFailed(_ id: String) -> Bool? {
        if let kind = errorKinds?[id] { return kind == .save }
        return recordedError(for: id) == nil ? false : nil
    }

    mutating func setError(_ message: StoredMessage?, for id: String, kind: ErrorKind? = .other) {
        errors[id] = message?.legacyText
        var messages = errorMessages ?? [:]
        messages[id] = message?.localizedRecord
        errorMessages = messages.isEmpty ? nil : messages
        var kinds = errorKinds ?? [:]
        kinds[id] = message == nil ? nil : kind
        errorKinds = kinds.isEmpty ? nil : kinds
    }

    @discardableResult
    mutating func setSaveError(_ detail: StoredMessage, for id: String) -> StoredMessage {
        let failure = StoredMessage.localized(SaveFailure.key, [detail])
        setError(failure, for: id, kind: .save)
        errors[id] = SaveFailure.prefix + detail.legacyText + SaveFailure.suffix
        return failure
    }

    var htaccessProblems: [String: HtaccessProblem]?

    mutating func recordHtaccess(_ publication: Publication, checked sites: [Site]) {
        var problems = htaccessProblems ?? [:]
        for site in sites {
            problems[site.id] = publication.htaccessProblems[site.id]
            problems[site.id]?.recordingID = UUID()
        }
        htaccessProblems = problems.isEmpty ? nil : problems
    }

    var currentMode: StackMode { mode ?? .site }

    func htdocs(_ registered: [Site]) -> HtdocsPublication? {
        guard currentMode != .site else { return nil }
        return HtdocsPublication(php: php, databasePaths: registered.filter { $0.database != nil }.map(\.path))
    }
}

struct StartConfiguration {
    let apache: Data
    let php: Data?
}

struct RestoreTransaction: Codable {
    let site: String
    let candidate: String
    var originalInode: UInt64
    var candidateInode: UInt64
    let state: GenerationState
    // Existing 0.7.1 records use inheritedJournals for the switched (candidate) side.
    var inheritedJournals: [String]?
    var inheritedOriginalJournals: [String]?
    var backupDate: Date?
    var protectBackup: Bool?
    var resolutionID: UUID?

    var allowsDiscardedCopy: Bool {
        if state.creationId != nil { return state.database != nil }
        return state.database == nil && state.unsaved && state.generation == nil &&
            state.pending == nil && state.selectedHistory == nil && state.pendingWhilePublished == nil &&
            inheritedJournals == nil && inheritedOriginalJournals == nil
    }
}

extension LocalStack {
    var publicationFile: URL { layout.run.appending(path: "publication.json") }
    var restoreFile: URL { layout.state.appending(path: ".restore.json") }

    func publicationState() throws -> PublishedSites {
        guard fs.fileExists(atPath: publicationFile.path) else { return PublishedSites() }
        return try decode(PublishedSites.self, from: publicationFile)
    }

    // Interrupted comparisons own only these names. Recovery receipts refer to .sql.gz archives.
    func cleanComparisonFiles(includingDirectories: Bool = true) {
        guard (try? requireRealDirectory(layout.staging)) != nil,
              let names = try? fs.contentsOfDirectory(atPath: layout.staging.path) else { return }
        for name in names {
            let file = layout.staging.appending(path: name)
            var info = stat()
            guard lstat(file.path, &info) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFREG, name.hasSuffix(".sql"),
               UUID(uuidString: String(name.dropLast(4))) != nil {
                _ = unlink(file.path)
            } else if includingDirectories, info.st_mode & S_IFMT == S_IFDIR, UUID(uuidString: name) != nil,
                      let items = try? fs.contentsOfDirectory(atPath: file.path),
                      Set(items).isSubset(of: ["saved.sql", "saved.sql.gz"]) {
                for item in items {
                    let child = file.appending(path: item)
                    if lstat(child.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { _ = unlink(child.path) }
                }
                _ = rmdir(file.path)
            }
        }
    }

    func stageSave(_ store: GenerationStore, database: Database, state: inout GenerationState,
                   supersedes: [String], keepUnsaved: Bool = false, live: Bool = false,
                   onUnchanged: (Bool) -> Void = { _ in },
                   checkHistory: () throws -> Void = {}) throws -> Generation? {
        let sql = layout.staging.appending(path: "\(UUID().uuidString).sql")
        defer { try? removeIfPresent(sql) }
        try database.dumpForSave(store.site, to: sql, live: live)
        if supersedes.isEmpty, let matched = try? store.matchingSavedHistory(sql, state: state, database: database),
           matched.supersededHeads(for: state).isEmpty {
            try checkHistory()
            try store.requireCurrentRegistration()
            let newer = matched.heads.count == 1 && matched.heads.first != state.generation
            if newer { state.selectedHistory = nil }
            state.unsaved = keepUnsaved
            state.pendingWhilePublished = nil
            try store.write(state)
            onUnchanged(newer)
            return nil
        }
        let generation = try store.draft(sql, parent: state.generation, supersedes: supersedes, database: database)
        do {
            try store.requireCurrentRegistration()
            try checkHistory()
            state.unsaved = true
            state.pending = generation
            state.pendingWhilePublished = keepUnsaved ? true : nil
            try store.requireCurrentRegistration()
            try store.write(state)
        } catch {
            try? removeIfPresent(store.staged(generation.id))
            throw error
        }
        return generation
    }

    // Retention only inventories restore-* directories. Unpublished work has no automatic expiry.
    private func protectUnpublished(_ pending: Generation, store: GenerationStore, state: inout GenerationState,
                                    database: Database, resumed: Bool, reason: StoredMessage) throws -> URL {
        struct Backup: Codable {
            let generation: Generation
            let savedGeneration: String?
            let createdAt: Date
            let host: String
            let reason: StoredMessage
        }
        let parent = layout.backups.appending(path: "unpublished")
        try requireRealDirectory(parent, mayBeMissing: true)
        try directory(parent, privateAccess: true)
        let staged = store.staged(pending.id)
        let source = entryIsMissing(staged) ? store.archive(pending.id) : staged
        let digest = try fileDigest(source)
        guard digest.size == pending.size, digest.sha256 == pending.sha256 else {
            throw LocalWebError(StoredMessage("generations.dump-verification-failed-before-publishing"))
        }

        let current = layout.staging.appending(path: "\(UUID()).sql")
        defer { try? removeIfPresent(current) }
        var unsaved = true
        if resumed {
            try database.dump(store.site, to: current)
            unsaved = (try? store.matchingSavedHistory(current, state: state, database: database)) == nil
        }
        func expanded(_ archive: URL) throws -> ComparableDump {
            let sql = layout.staging.appending(path: "\(UUID()).sql")
            defer { try? removeIfPresent(sql) }
            guard command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", archive.path], timeout: 180, outputFile: sql).ok
            else { throw LocalWebError(StoredMessage("stack.cannot-verify-database-product-or-gzip-dump")) }
            return try comparableDump(sql)
        }
        var pendingSQL: ComparableDump?
        func contents() throws -> ComparableDump {
            if let pendingSQL { return pendingSQL }
            let value = try expanded(source)
            pendingSQL = value
            return value
        }
        func matchesBackup(_ folder: URL) throws -> Bool {
            try requireRealDirectory(folder)
            let receipt = folder.appending(path: "backup.json")
            _ = try fileDigest(receipt)
            let backup = try decode(Backup.self, from: receipt)
            let g = backup.generation
            guard backup.savedGeneration == state.generation, g.site == pending.site,
                  g.database == pending.database, g.creationId == pending.creationId, g.parent == pending.parent,
                  g.supersedes == pending.supersedes, g.complete, g.product == pending.product,
                  g.version == pending.version, g.collation == pending.collation else { return false }
            let packed = folder.appending(path: "pending.sql.gz")
            let old = try fileDigest(packed)
            guard old.sha256 == g.sha256, old.size == g.size else { return false }
            if old.sha256 != digest.sha256, try expanded(packed) != contents() { return false }
            let extra = folder.appending(path: "current.sql")
            if entryIsMissing(extra) {
                if !resumed { return true }
                return try comparableDump(current) == contents()
            }
            _ = try fileDigest(extra)
            return try comparableDump(extra) == (resumed ? comparableDump(current) : contents())
        }
        let existing = try fs.contentsOfDirectory(atPath: parent.path).sorted().first { name in
            UUID(uuidString: name) != nil && (try? matchesBackup(parent.appending(path: name))) == true
        }
        let folder = parent.appending(path: existing ?? UUID().uuidString)
        if existing == nil {
            try directory(folder, privateAccess: true)
            var complete = false
            defer { if !complete { try? removeIfPresent(folder) } }
            let copy = folder.appending(path: "pending.sql.gz")
            try fs.copyItem(at: source, to: copy)
            guard try fileDigest(copy) == digest else {
                throw LocalWebError(StoredMessage("generations.dump-verification-failed-before-publishing"))
            }
            if resumed { try fs.moveItem(at: current, to: folder.appending(path: "current.sql")) }
            try encode(Backup(generation: pending, savedGeneration: state.generation, createdAt: Date(),
                              host: Host.current().localizedName ?? "Mac", reason: reason),
                       to: folder.appending(path: "backup.json"))
            complete = true
        }
        try store.requireCurrentRegistration()
        state.unsaved = unsaved
        state.selectedHistory = nil
        // Keep the receipt for an archive already in transit. Its manifest can still arrive later.
        let awaitingManifest = !entryIsMissing(store.archive(pending.id)) &&
            entryIsMissing(store.folder.appending(path: "\(pending.id).json"))
        if !awaitingManifest {
            state.pending = nil
            state.pendingWhilePublished = nil
        } else {
            state.pendingWhilePublished = true
        }
        try store.write(state)
        if !awaitingManifest { try? removeIfPresent(staged) }
        return folder
    }

    @discardableResult
    func finishSave(_ generation: Generation, state: inout GenerationState, store: GenerationStore,
                    unsaved: Bool = false, cleanup: Bool = true) throws -> String {
        try store.requireCurrentRegistration()
        state.generation = generation.id
        state.unsaved = unsaved
        state.selectedHistory = nil
        state.pending = nil
        state.pendingWhilePublished = nil
        try store.write(state)
        try? removeIfPresent(store.staged(generation.id))
        return cleanup ? automaticCleanup(store, afterPublication: true) : ""
    }

    func migrationJob(_ path: URL) throws -> URL {
        let job = canonical(path)
        let parent = layout.root.appending(path: "migration")
        try requireRealDirectory(parent)
        guard job.deletingLastPathComponent().path == parent.path, job.lastPathComponent.hasPrefix("mamp-") else {
            throw LocalWebError(StoredMessage("stack.specify-migration-mamp-folder-this-local-root"))
        }
        try requireRealDirectory(job)
        try requireRealDirectory(job.appending(path: "original"))
        return job
    }

    func originalDump(_ name: String, job: URL) throws -> (URL, SchemaSnapshot) {
        guard validDatabase(name) else { throw LocalWebError(StoredMessage("stack.invalid-source-database-name")) }
        let original = job.appending(path: "original")
        let sql = original.appending(path: "\(name).sql")
        let checksums = try String(contentsOf: original.appending(path: "SHA256SUMS"), encoding: .utf8)
        guard checksums.split(whereSeparator: \.isNewline).contains("\(try fileDigest(sql).sha256)  \(name).sql") else {
            throw LocalWebError(StoredMessage("stack.source-dump-s-sha-256-does-not"))
        }
        try checkDumpTrailer(sql)
        let source = try decode(SchemaSnapshot.self, from: job.appending(path: "\(name)-mysql.json"))
        guard matches(source.collation, #"^[A-Za-z0-9_]+\z"#) else {
            throw LocalWebError(StoredMessage("stack.invalid-source-database-collation"))
        }
        return (sql, source)
    }

    func selectSites(_ sites: [Site], id: String?) throws -> [Site] {
        guard let id else { return sites }
        guard let site = sites.first(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("stack.site-not-found", String(describing: id)))
        }
        return [site]
    }

    // A failed resolution never admits the target or recovers another site's journal.
    func republishResolutionPeers(_ previous: PublishedSites, reviewed: [Site], settings: Settings) throws {
        guard try self.settings() == settings else { throw ResolutionFailureKind.reviewChanged }
        let available = installations(settings)
        var started = [String]()
        if reviewed.contains(where: { $0.database != nil }) {
            try startDatabase(Database(settings: settings, layout: layout), started: &started, purpose: .saveExisting)
        }
        var skipped = false
        try applyPublication(previous, sites: reviewed, settings: settings, available: available, started: &started,
                             recoveringPeers: true, skipped: { _ in skipped = true })
        guard !skipped, Set(reviewed.map(\.id)) == previous.sites,
              try publicationState().sites == previous.sites,
              Publication(reviewed, settings: settings, available: Set(available.keys)).problems.isEmpty,
              owned(try verifiedStopRecord("apache")) != nil else { throw ResolutionFailureKind.start }
    }

    func applyPublication(_ active: PublishedSites, sites: [Site], settings: Settings,
                          available: [String: PHPInstallation], started: inout [String],
                          configuration: StartConfiguration? = nil, preparingDatabaseFor: String? = nil, reviewedSites: [Site]? = nil,
                          resolution: ResolutionRun? = nil, recoveringPeers: Bool = false, rejectedStart: Bool = false,
                          beforeCommit: () throws -> Void = {}, skipped: ((String) -> Void)? = nil) throws {
        var active = active
        var rejected = [String]()
        var registered = [Site]()
        // Reapplying Apache also republishes sites other than the requested one.
        if active.currentMode == .site, !active.sites.isEmpty {
            let current: [Site]
            do { current = try SiteRegistry.forPublication(settings).sites }
            catch {
                guard rejectedStart else { throw error }
                try recover(rollback(started, failure: "apache", error: error))
            }
            for id in active.sites.sorted() {
                do {
                    guard let original = (reviewedSites ?? sites).first(where: { $0.id == id }),
                          let site = current.first(where: { $0.id == id }), active.matches(site),
                          site.creationId == original.creationId || (original.creationId == nil && site.isLegacyCreation),
                          site.path == original.path, site.database == original.database else { throw CreationMismatch(cause: .registrationChanged) }
                    try requireNoResolution(site, allowing: resolution?.record)
                    try requireNoBackupRestore(site.id)
                    if resolution != nil || recoveringPeers {
                        if let reason = try StartJournals(self, allowing: resolution?.record)
                            .blockers(for: site, local: site.database).first { throw reason }
                    } else { try recoverRestore(for: site) }
                    try requireNoDeletion(site, allowing: resolution?.record)
                    if needsIdentityCheck(site) {
                        let store = GenerationStore(site: site, settings: settings, layout: layout)
                        try store.checkOwnership { try localDatabaseExists(site, in: settings) }
                        if id == preparingDatabaseFor, site.database != nil {
                            guard owned(readRecord("mariadb", layout)) != nil else { throw LocalWebError(StoredMessage("stack.start-mariadb")) }
                            try store.requireCurrentRegistration()
                            try Database(settings: settings, layout: layout).prepare([site])
                        }
                    }
                    registered.append(site)
                } catch {
                    let reason: StoredMessage
                    if let mismatch = error as? CreationMismatch, mismatch.cause == .registrationChanged {
                        reason = .localized("siteBackup.peer", [.text(id), mismatch.cause.guidanceMessage])
                    } else { reason = StoredMessage(error) }
                    active.exclude(id, reason: reason)
                    rejected.append("\(id): \(reason.display)")
                }
            }
        }
        let htdocs = active.htdocs(sites)
        let candidates = htdocs == nil ? sites.filter { active.sites.contains($0.id) } : []
        let publication = Publication(candidates, settings: settings, available: Set(available.keys))
        active.recordHtaccess(publication, checked: candidates)
        active.recordPublication(publication, registered: registered)
        var mustReplace = rejectedStart || !rejected.isEmpty || !publication.problems.isEmpty
        let series = htdocs?.php.map { Set([$0]) } ?? publication.series
        var current = "apache"
        do {
            for version in series.sorted() {
                current = "php-fpm-\(version)"
                try startFPM(version, settings: settings, available: available, started: &started,
                             sharedINI: configuration?.php)
            }
            current = "apache"
            try applyApache(settings, publication: publication, started: &started, htdocs: htdocs,
                            sharedApache: configuration?.apache, resolution: resolution,
                            restorePrevious: !mustReplace && !recoveringPeers, verify: {
                guard !active.sites.isEmpty else { return }
                do {
                    let latest = try SiteRegistry.forPublication(settings)
                    for id in active.sites.sorted() {
                        guard let site = latest.sites.first(where: { $0.id == id }), active.matches(site) else {
                            throw LocalWebError(.localized("siteBackup.peer", [.text(id), StartBlocker.registrationChanged.guidanceMessage]))
                        }
                    }
                } catch {
                    mustReplace = true
                    throw error
                }
            }) {
                try resolution?.checkPublication(publication)
                try beforeCommit()
                #if DEBUG
                if !recoveringPeers { try publicationCommitCheck?() }
                #endif
                try encode(active, to: publicationFile)
            }
        } catch {
            let failure = rollback(started, failure: current, error: error)
            guard mustReplace else { throw failure }
            try recover(failure)
        }
        try stopUnusedFPM(keeping: series)
        if let skipped { rejected.forEach(skipped) }
        else if !rejected.isEmpty { throw LocalWebError(rejected.joined(separator: "\n")) }

        func recover(_ failure: Error) throws -> Never {
            // Retry only previously published peers. A failed new start must
            // never be committed by the fallback.
            do {
                guard !recoveringPeers else { throw failure }
                let previous = try publicationState()
                active.sites.formIntersection(previous.sites)
                if let id = preparingDatabaseFor ?? resolution?.record.siteID { active.sites.remove(id) }
                var retry = [String]()
                try applyPublication(active, sites: try SiteRegistry.forPublication(settings).sites, settings: settings, available: available,
                                     started: &retry, recoveringPeers: true, skipped: { _ in })
            } catch {
                try stopFailedPublication(active, after: failure)
            }
            throw failure
        }
    }

    func validateStart(_ settings: Settings, publication: Publication, htdocs: HtdocsPublication? = nil,
                       available: [String: PHPInstallation], initialize: Bool = true) throws -> StartConfiguration {
        if initialize { try SharedConfiguration.initialize(in: settings) }
        let apache = try SharedConfiguration.read(SharedConfiguration.apacheName, in: settings)
        try SharedConfiguration.validateApache(apache)
        try validateApache(settings, publication: publication, htdocs: htdocs, sharedApache: apache)

        let series = htdocs?.php.map { Set([$0]) } ?? publication.series
        guard !series.isEmpty else { return StartConfiguration(apache: apache, php: nil) }
        let php = try SharedConfiguration.read(SharedConfiguration.phpName, in: settings)
        let candidate = layout.config.appending(path: "fpm-candidate-\(UUID().uuidString)")
        defer { try? removeIfPresent(candidate) }
        for version in series.sorted() {
            guard let binary = available[version]?.fpm else { throw LocalWebError(StoredMessage("stack.php-was-not-found", String(describing: version))) }
            try validateFPM(version, binary: binary, settings: settings, folder: candidate, ini: php)
        }
        return StartConfiguration(apache: apache, php: php)
    }

    func drainApache() throws {
        let file = layout.record("apache")
        let record = readRecord("apache", layout)
        guard var checked = record, let process = owned(record) else {
            if !entryIsMissing(layout.pid("apache")) || (!entryIsMissing(file) && record == nil) ||
                record?.process.map({ serviceProcessState($0) != .stopped }) == true {
                throw LocalWebError(StoredMessage("stack.foreign-service-record", "apache"))
            }
            return
        }
        try requireServiceOrigin("apache", files: layout, process: process)
        checked.transition = .stopping
        checked.error = nil
        try encode(checked, to: file)
        guard signalOwned(process, SIGWINCH) else { throw LocalWebError(StoredMessage("stack.cannot-start-draining-apache")) }
        guard eventually(seconds: 30, { serviceProcessState(process) == .stopped }) else {
            throw LocalWebError(StoredMessage("stack.timed-out-waiting-apache-requests-finish-retry"))
        }
        try removeIfPresent(layout.record("apache"))
    }

    var snapshotDatabaseService: String { "dbsave" }

    func stopSnapshotDatabase() throws {
        if fs.fileExists(atPath: layout.record(snapshotDatabaseService).path) { try stop(snapshotDatabaseService) }
    }

    func localDatabaseExists(_ site: Site, in settings: Settings) throws -> Bool {
        guard site.database != nil, !entryIsMissing(layout.data.appending(path: "mysql")) else { return false }
        if owned(readRecord("mariadb", layout)) != nil {
            return try Database(settings: settings, layout: layout).contains(site)
        }
        return try withStoppedDatabase(settings) { try $0.contains(site) }
    }

    func withStoppedDatabase<T>(_ settings: Settings, _ body: (Database) throws -> T) throws -> T {
        try requireRealDirectory(layout.data.appending(path: "mysql"))
        let main = Database(settings: settings, layout: layout)
        guard try main.verifiedDatadir(allowStopped: true) == nil else { throw LocalWebError(StoredMessage("stack.mariadb-running")) }
        let database = Database(settings: settings, layout: layout, service: snapshotDatabaseService)
        var started: [String] = []
        do {
            try startDatabase(database, started: &started, purpose: .saveExisting)
        } catch {
            // A failed preflight or launch does not prove the config is unused.
            if !started.isEmpty { try stopSnapshotDatabase() }
            throw error
        }
        defer { try? removeStoppedSnapshotConfiguration() }
        do {
            let result = try body(database)
            try stopSnapshotDatabase()
            return result
        } catch {
            if !started.isEmpty { try stopSnapshotDatabase() }
            throw error
        }
    }

    enum DatabaseStartPurpose { case allowInstallation, saveExisting, verifyBackup }

    func startDatabase(_ database: Database, started: inout [String], adminIntent: UUID? = nil,
                       purpose: DatabaseStartPurpose = .allowInstallation) throws {
        try withDatabaseStartReservation(database.dataDirectory) {
            try database.cleanOldConnectionOptions()
            let existingOnly: Bool
            if case .normal = database.target {
                existingOnly = try purpose == .saveExisting || !databaseSaveRegistrations().isEmpty
            } else { existingOnly = purpose == .saveExisting }
            if existingOnly {
                try requireRealDirectory(database.dataDirectory.appending(path: "mysql"))
                try requireRegisteredDatabase(database.settings)
            }
            let service = database.service
            let snapshot = service == snapshotDatabaseService
            let standalone = adminIntent != nil
            let recorded = readRecord(service, layout)?.process
            let running: Bool
            do {
                running = try database.verifiedDatadir(allowStopped: true) != nil
            } catch let unavailable as MariaDBUnresponsive {
                guard let recorded else { throw unavailable }
                try waitForDatabase(database, child: recorded)
                running = true
            }
            if standalone {
                guard try databaseServicePermissionsLocked().state == .stopped else {
                    throw LocalWebError(StoredMessage("dbAdmin.identity"))
                }
                try requireRegisteredDatabase(database.settings)
                guard !snapshot, entryIsMissing(layout.record(snapshotDatabaseService)),
                      entryIsMissing(layout.pid(snapshotDatabaseService)) else { throw LocalWebError(StoredMessage("dbAdmin.maintenance")) }
                try requireRealDirectory(database.dataDirectory.appending(path: "mysql"))
            } else if !snapshot { try stopSnapshotDatabase() }
            let firstTrust = entryIsMissing(databaseRegistrationFile)
            if !running {
                try Endpoint.unix(layout.socket(service).path).checkUnused()
                let configuration = snapshot ? layout.config.appending(path: "my-save.cnf") : layout.maria
                try mariaConfiguration(database.settings, layout: layout, data: database.dataDirectory,
                                       service: service, configuration: configuration)
                if !existingOnly, !standalone, !snapshot || purpose == .verifyBackup, case .normal = database.target {
                    if entryIsMissing(layout.data.appending(path: "mysql")), try !restoreFiles().entries.isEmpty {
                        throw LocalWebError(StoredMessage("stack.an-interrupted-restore-prevents-database-initialization"))
                    }
                    try database.initialize()
                }
                try requireUnusedDatabaseFiles(layout, dataDirectory: database.dataDirectory, socket: layout.socket(service))
                if !firstTrust, !snapshot, case .normal = database.target { try trackBeforeDatabaseStart(database.settings) }
                started.append(service)
                let child = try spawn(service, executable: database.settings.maria.appending(path: "bin/mariadbd"),
                                      arguments: ["--defaults-file=\(configuration.path)"], layout: layout,
                                      environment: database.environment, dataDirectory: FolderIdentity(database.dataDirectory), databaseAdminIntent: adminIntent, reapOnExit: true)
                try waitForDatabase(database, child: child)
            }
            if try !database.checkedPing() {
                if !existingOnly, !standalone, !snapshot || purpose == .verifyBackup { try database.prepare([]) }
                guard eventually(seconds: 5, { database.ping() }) else {
                    throw LocalWebError(StoredMessage("stack.mariadb-didn-t-respond-monitoring-select-1"))
                }
            }
            try ready(service)
            if !standalone, !snapshot, case .normal = database.target {
                try rememberNormalDatabase(database)
                if firstTrust { try trackBeforeDatabaseStart(database.settings) }
            }
        }
    }

    func waitForDatabase(_ database: Database, child: ProcessIdentity, timeout: TimeInterval = 60) throws {
        let log = layout.log(database.service).path
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        func checkExit() throws {
            if serviceProcessState(child) == .stopped {
                throw LocalWebError(StoredMessage("database.startup-process-exited", log))
            }
        }

        while true {
            try checkExit()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw LocalWebError(StoredMessage("database.startup-timed-out", log)) }
            do {
                try database.verifiedDatadir(starting: child, probeTimeout: min(remaining, 2))
                return
            } catch {
                try checkExit()
                guard error is MariaDBUnresponsive else { throw error }
            }
            Thread.sleep(forTimeInterval: min(0.25, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
        }
    }

    @discardableResult
    func restoreGeneration(_ id: String, store: GenerationStore, database: Database,
                           selection: String? = nil, backup: URL? = nil, protectBackup: Bool = false, automatic: Bool = false,
                           resolution: ResolutionRun? = nil, beforeExchange: (Generation) throws -> Void = { _ in }) throws -> URL {
        try withVerifiedRestore(id, store: store) { generation, sql in
            try resolution?.checkInput(generation)
            return try replaceDatabase(store, sql: sql, collation: generation.collation, database: database,
                                       state: GenerationState(generation: id, selectedHistory: selection),
                                       previousData: backup, protectBackup: protectBackup, automatic: automatic,
                                       resolution: resolution) {
                try beforeExchange(generation)
                try resolution?.beforeExchange(store)
            }
        }
    }

    func withVerifiedRestore<T>(_ id: String, store: GenerationStore, _ body: (Generation, URL) throws -> T) throws -> T {
        let work = layout.staging.appending(path: UUID().uuidString)
        try directory(work, privateAccess: true)
        defer { try? removeIfPresent(work) }
        let packed = work.appending(path: "dump.sql.gz")
        let sql = work.appending(path: "dump.sql")
        let generation = try store.verified(id, copy: packed)
        guard generation.product == "MariaDB",
              command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", packed.path],
                      timeout: 180, outputFile: sql).ok else {
            throw LocalWebError(StoredMessage("stack.cannot-verify-database-product-or-gzip-dump"))
        }
        try checkDumpTrailer(sql)
        return try body(generation, sql)
    }

    @discardableResult
    func replaceDatabase(_ store: GenerationStore, sql: URL, collation: String?, database: Database,
                         state: GenerationState, mysql80Defaults: Bool = false, previousData: URL? = nil,
                         protectBackup: Bool = false, automatic: Bool = false,
                         resolution: ResolutionRun? = nil, beforeExchange: () throws -> Void = {}) throws -> URL {
        try requireDatabaseAdminReleased()
        try drainApache()
        resolution?.didDrainApache()
        try stop("mariadb")
        // Stage against the real schema name and grants without modifying the active datadir.
        let candidate = previousData ?? layout.backups.appending(path: "restore-\(UUID().uuidString)")
        let held = try restoreFiles()
        guard held.problems.isEmpty else { throw LocalWebError(.joined(held.problemMessages, separator: "\n")) }
        if resolution != nil, !held.entries.isEmpty { throw StartBlocker.interruptedRestore }
        var inherited: [String] = []
        var inheritedOriginals: [String] = []
        for (file, tx) in held.entries {
            guard tx.site != store.site.id, let schema = tx.state.database, schema != store.site.database else { throw CreationMismatch(cause: .interruptedRestore) }
            if try restoreWasSwapped(tx, allowDiscardedCopy: tx.allowsDiscardedCopy) { inherited.append(file.lastPathComponent) }
            else { inheritedOriginals.append(file.lastPathComponent) }
        }
        let journal = entryIsMissing(restoreFile) ? restoreFile : layout.state.appending(path: ".\(candidate.lastPathComponent).json")
        guard entryIsMissing(journal) else { throw CreationMismatch(cause: .interruptedRestore) }
        var swapped = false
        var started: [String] = []
        func exchange() throws {
            guard renameatx_np(AT_FDCWD, layout.data.path, AT_FDCWD, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
                throw LocalWebError(StoredMessage("stack.cannot-switch-mariadb-data-directories-errno", String(describing: errno)))
            }
        }
        do {
            try fs.copyItem(at: layout.data, to: candidate)
            var tagged = state
            tagged.creationId = store.site.creationId
            tagged.database = store.site.database
            let managed = try hasManagedSaveCandidate(store.site)
            var transaction = RestoreTransaction(site: store.site.id, candidate: candidate.lastPathComponent,
                                                 originalInode: try inode(layout.data), candidateInode: try inode(candidate),
                                                 state: tagged, inheritedJournals: inherited,
                                                 inheritedOriginalJournals: inheritedOriginals,
                                                 backupDate: Date(), protectBackup: managed || protectBackup || previousData != nil,
                                                 resolutionID: resolution?.record.operationID)
            try encode(transaction, to: journal)
            let staged = Database(settings: database.settings, layout: layout, target: .staging(transaction))
            try startDatabase(staged, started: &started)
            // Compare the stopped original's copy before provisioning or replacing its schema.
            if managed {
                var original = try store.ownedState { try staged.contains(store.site) }
                let snapshot = layout.staging.appending(path: "\(UUID()).sql")
                defer { try? removeIfPresent(snapshot) }
                try staged.dumpForSave(store.site, to: snapshot, live: false)
                if try store.matchingSavedHistory(snapshot, state: original, database: staged) == nil {
                    original.unsaved = true
                    try store.write(original)
                    if automatic { throw LocalWebError(StoredMessage("generations.there-are-unsaved-local-changes")) }
                } else {
                    transaction.protectBackup = protectBackup || previousData != nil
                    try encode(transaction, to: journal)
                    // Grants survive a datadir exchange. Re-arm those registrations
                    // when the committed database becomes writable again.
                    _ = try acknowledgeDatabaseSaves([store.site])
                }
            }
            if let resolution { try staged.requireResolutionDestination(resolution.record.newSchema) }
            try staged.prepare([store.site], resolution: resolution)
            try resolution?.fault(.prepared)
            try staged.replace(store.site, sql: sql, collation: collation, mysql80Defaults: mysql80Defaults)
            try stop("mariadb")
            try store.requireCurrentRegistration()
            try beforeExchange()
            try exchange()
            swapped = true
            if !entryIsMissing(databaseRegistrationFile) { try registerVerifiedDatabase(database, replacing: FolderIdentity(candidate)) }
            // Predecessors still refer to the pre-exchange inode until this restore commits.
            let committed = Database(settings: database.settings, layout: layout, target: .recovery(transaction))
            if !entryIsMissing(databaseGrantScopeFile) { try trackBeforeDatabaseStart(database.settings) }
            try startDatabase(committed, started: &started)
            try store.requireCurrentRegistration()
            try recordBackup(transaction)
            try store.write(state)
        } catch {
            if error is CreationMismatch || (try? store.requireCurrentRegistration()) == nil {
                try stop("mariadb")
                throw LocalWebError(.localized("stack.restore-record-working-data", [StoredMessage(error), .text(journal.path), .text(candidate.path)]))
            }
            do {
                try stop("mariadb")
                if swapped {
                    try exchange()
                    if !entryIsMissing(databaseRegistrationFile) { try registerVerifiedDatabase(database, replacing: FolderIdentity(candidate)) }
                }
                try removeIfPresent(candidate)
                try removeIfPresent(journal)
                try startDatabase(database, started: &started)
            } catch let rollbackError {
                throw LocalWebError(.localized("stack.database-recovery", [StoredMessage(error), StoredMessage(rollbackError)]))
            }
            throw error
        }
        let committed = try decode(RestoreTransaction.self, from: journal)
        try rebindInherited(committed)
        try removeIfPresent(journal)
        if resolution == nil { automaticCleanup(store, afterPublication: false) }
        return candidate
    }

    func inode(_ path: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw LocalWebError(StoredMessage("stack.cannot-verify-destination-database-directory"))
        }
        return info.st_ino
    }

    func restoreFiles() throws -> RecoveryFiles<RestoreTransaction> {
        try recoveryFiles(prefix: ".restore") { file in
            let tx = try decode(RestoreTransaction.self, from: file)
            guard matches(tx.site, #"^[a-z][a-z0-9_-]{0,31}\z"#),
                  matches(tx.candidate, #"^restore-[a-fA-F0-9-]{36}\z"#),
                  file == restoreFile || file.lastPathComponent == ".\(tx.candidate).json",
                  tx.originalInode != tx.candidateInode, tx.state.database.map(validDatabase) ?? true else {
                throw LocalWebError(StoredMessage("stack.invalid-local-restore-record"))
            }
            return tx
        }
    }

    func restoreEntry(id: String) throws -> (file: URL, record: RestoreTransaction)? {
        let entries = try restoreFiles().entries.filter { $0.record.site == id }
        guard entries.count <= 1 else { throw LocalWebError(StoredMessage("stack.multiple-restore-records-exist-same-site", String(describing: id))) }
        return entries.first
    }

    public func interruptedRestores() throws -> [String] { try restoreFiles().entries.map { $0.record.site } }

    public func resumeRestore(id: String) throws {
        try locked {
            try SiteRegistry(settings(), allowSharedDatabase: true).requireSupportedID(id)
            guard let (file, tx) = try restoreEntry(id: id) else { throw LocalWebError(StoredMessage("stack.cannot-identify-restore-record", String(describing: id))) }
            try requireUnreservedRestore(tx)
            try recover(tx, file: file)
        }
    }

    func requireUnreservedRestore(_ tx: RestoreTransaction) throws {
        if try resolutionRecords().contains(where: { $0.conflicts(tx.site, tx.state.database) }) {
            throw LocalWebError(StoredMessage("resolution.pending"))
        }
    }

    func recoverUnswappedRestores(checkDatabase: Bool = true) throws {
        let files = try restoreFiles()
        guard files.problems.isEmpty else { throw LocalWebError(.joined(files.problemMessages, separator: "\n")) }
        // A DB-less start still has to verify the database before recovering any journal.
        if checkDatabase || !files.entries.isEmpty {
            try Database(settings: settings(), layout: layout).verifiedDatadir(allowStopped: true)
        }
        guard !files.entries.isEmpty else { return }
        let registry = try SiteRegistry(settings(), allowSharedDatabase: true)
        for (file, tx) in files.entries where !registry.isReserved(tx.site) {
            if (try? requireUnreservedRestore(tx)) == nil { continue }
            if try inode(layout.data) == tx.originalInode {
                do { try recover(tx, file: file) }
                catch is CreationMismatch { continue }
            } else if try inode(layout.data) == tx.candidateInode { try rebindInherited(tx) }
        }
    }

    func recoverRestore(for site: Site? = nil) throws {
        let files = try restoreFiles()
        if site == nil || site?.database != nil || files.entries.contains(where: { $0.record.site == site?.id }) {
            try Database(settings: settings(), layout: layout).verifiedDatadir(allowStopped: true)
        }
        guard files.problems.isEmpty else { throw LocalWebError(.joined(files.problemMessages, separator: "\n")) }
        guard !files.entries.isEmpty else { return }
        let registry = try SiteRegistry(settings(), allowSharedDatabase: true)
        for (file, tx) in files.entries where !registry.isReserved(tx.site) {
            if let site, site.id != tx.site {
                if let db = site.database, db == tx.state.database { throw CreationMismatch(cause: .interruptedRestore) }
                continue
            }
            try requireUnreservedRestore(tx)
            try recover(tx, file: file)
        }
    }

    // A different schema's swap copies the held schema unchanged. Journal the hand-off
    // before exchanging directories so a crash can replay the inode update.
    func rebindInherited(_ tx: RestoreTransaction) throws {
        let switched = tx.inheritedJournals ?? []
        let original = tx.inheritedOriginalJournals ?? []
        guard !switched.isEmpty || !original.isEmpty else { return }
        guard try restoreWasSwapped(tx), Set(switched).isDisjoint(with: original) else { throw CreationMismatch(cause: .interruptedRestore) }
        let registry = try SiteRegistry(settings(), allowSharedDatabase: true)
        for name in switched + original {
            guard name == restoreFile.lastPathComponent || matches(name, #"^\.restore-[a-fA-F0-9-]{36}\.json\z"#) else {
                throw CreationMismatch(cause: .interruptedRestore)
            }
            // A predecessor already rebound on a previous attempt may itself have completed.
            if entryIsMissing(layout.state.appending(path: name)) { continue }
            guard let (file, held) = try restoreFiles().entries.first(where: { $0.file.lastPathComponent == name }),
                  held.site != tx.site, let db = held.state.database, db != tx.state.database else { throw CreationMismatch(cause: .interruptedRestore) }
            if registry.isReserved(held.site) { continue }
            let wasSwapped = switched.contains(name)
            let activeSide: WritableKeyPath<RestoreTransaction, UInt64> = wasSwapped ? \.candidateInode : \.originalInode
            let backupSide = wasSwapped ? held.originalInode : held.candidateInode
            let copy = layout.backups.appending(path: held.candidate)
            if wasSwapped || !held.allowsDiscardedCopy || !entryIsMissing(copy) {
                guard try inode(copy) == backupSide else { throw CreationMismatch(cause: .interruptedRestore) }
            }
            if held[keyPath: activeSide] == tx.candidateInode { continue }
            guard held[keyPath: activeSide] == tx.originalInode else { throw CreationMismatch(cause: .interruptedRestore) }
            var updated = held
            updated[keyPath: activeSide] = tx.candidateInode
            try encode(updated, to: file)
        }
    }

    // Match both directory identities before acting on the server or retiring a journal.
    func restoreWasSwapped(_ tx: RestoreTransaction, allowDiscardedCopy: Bool = false) throws -> Bool {
        let active = try inode(layout.data)
        let copy = layout.backups.appending(path: tx.candidate)
        if allowDiscardedCopy, active == tx.originalInode, entryIsMissing(copy) { return false }
        let other = try inode(copy)
        if active == tx.originalInode, other == tx.candidateInode { return false }
        guard active == tx.candidateInode, other == tx.originalInode else {
            throw LocalWebError(StoredMessage("stack.cannot-reconcile-restore-record-both-database-directories"))
        }
        return true
    }

    @discardableResult
    func restoreNormalDatadir(_ tx: RestoreTransaction, db: Database, allowDiscardedCopy: Bool = false) throws -> Bool {
        let candidate = layout.backups.appending(path: tx.candidate)
        let swapped = try restoreWasSwapped(tx, allowDiscardedCopy: allowDiscardedCopy)
        let recovery = Database(settings: db.settings, layout: layout, target: .recovery(tx))
        let restart = layout.run.appending(path: "\(tx.candidate)-restart-normal")
        if let running = try recovery.verifiedDatadir(allowStopped: true, inspectingRecoveryCopy: true) {
            if running.path == canonical(layout.data).path {
                try removeIfPresent(restart)
                return swapped
            }
            guard running.path == canonical(candidate).path, try inode(candidate) == tx.candidateInode else {
                throw LocalWebError(StoredMessage("stack.database-directory-used-by-running-mariadb-instance"))
            }
            // Persist the restart intent before stopping the live copy. A retry must also
            // complete the hand-off if the process died between stop and start.
            try encode(tx.candidateInode, to: restart)
            try stop("mariadb")
        } else if entryIsMissing(restart) {
            return swapped
        }
        guard try decode(UInt64.self, from: restart) == tx.candidateInode else { throw CreationMismatch(cause: .interruptedRestore) }
        var started: [String] = []
        try startDatabase(recovery, started: &started)
        guard try recovery.verifiedDatadir()?.path == canonical(layout.data).path else {
            throw LocalWebError(StoredMessage("stack.cannot-confirm-that-mariadb-restarted-standard-database"))
        }
        try removeIfPresent(restart)
        return swapped
    }

    func recover(_ transaction: RestoreTransaction, file: URL, resolution: ResolutionJournal? = nil) throws {
        if let resolution, !resolution.owns(transaction) { throw ResolutionFailureKind.restore }
        try requireDatabaseAdminReleased()
        let settings = try settings()
        try SiteRegistry(settings, allowSharedDatabase: true).requireSupportedID(transaction.site)
        let db = Database(settings: settings, layout: layout)
        let swapped = try restoreNormalDatadir(transaction, db: db, allowDiscardedCopy: true)
        let candidate = layout.backups.appending(path: transaction.candidate)
        let sites = try readSites(settings)
        guard let site = sites.first(where: { $0.id == transaction.site }),
              site.accepts(transaction.state.creationId),
              transaction.state.database == nil || transaction.state.database == site.database else { throw CreationMismatch(cause: .interruptedRestore) }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        if transaction.state.creationId == nil {
            let history = try store.scan()
            guard transaction.state.generation.flatMap({ history.records[$0] }) != nil else { throw CreationMismatch(cause: .interruptedRestore) }
        }
        if swapped {
            if !entryIsMissing(databaseRegistrationFile) { try registerVerifiedDatabase(db, replacing: FolderIdentity(candidate)) }
            try rebindInherited(transaction)
            if !entryIsMissing(store.stateFile) { try store.checkOwnership { true } }
            try store.requireCurrentRegistration()
            try store.write(transaction.state)
            try recordBackup(transaction)
        } else if !entryIsMissing(candidate) {
            guard try inode(candidate) == transaction.candidateInode else { throw CreationMismatch(cause: .interruptedRestore) }
            try store.requireCurrentRegistration()
            try removeIfPresent(candidate)
        }
        try removeIfPresent(file)
        if swapped, resolution == nil { automaticCleanup(store, afterPublication: false) }
    }
}

package struct LocalLockTimeout: Error {}
