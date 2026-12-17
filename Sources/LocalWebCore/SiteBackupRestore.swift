import Darwin
import Foundation

struct BackupRestoreJournal: Codable {
    let site: Site
    let parent: FolderIdentity
    let folder: FolderIdentity?
    let vault: UUID
    let candidate: UUID
    let before: UUID
    let workID: UUID
    var state: GenerationState?
    var rollingBack: Bool
    var phase: String
    // Old journals omit this. Either direction can revisit switching-files after a DROP.
    var databaseSwitchStarted: Bool?
}

extension LocalStack {
    func requireRestoreRegistration(_ site: Site, registry: SiteRegistry) throws {
        guard registry.sites.contains(site) else { throw CreationMismatch() }
        if let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: Set([site.database].compactMap { $0 })) {
            throw LocalWebError(blocker.guidanceMessage)
        }
    }

    func requireRestoreDestination(_ site: Site, settings: Settings, registry: SiteRegistry) throws {
        try requireRestoreRegistration(site, registry: registry)
        let live = settings.htdocs.appending(path: site.path)
        try requireImportVolume(live, switchingChildren: !site.isSingleFile(in: settings))
    }

    func backupJournal(_ id: String) throws -> URL {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw backupError("invalid") }
        return layout.state.appending(path: ".full-restore-" + id + ".json")
    }

    func requireNoBackupRestore(_ id: String) throws {
        let file = try backupJournal(id)
        guard !entryIsMissing(file) else { return }
        if (try? decodeUniqueRecord(BackupRestoreJournal.self, from: file))?.phase == "checked" {
            throw backupError("finish-checked", id)
        }
        throw backupError("journal", id)
    }

    func requireBackupReadyForAdmission(_ id: String) throws {
        let file = try backupJournal(id)
        if !entryIsMissing(file) {
            let journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
            guard journal.early || journal.checkedResult != nil else { throw backupError("journal", id) }
        }
    }

    func finishBackupAdmission(_ id: String) throws {
        try requireBackupReadyForAdmission(id)
        try removeIfPresent(backupJournal(id))
    }

    func backupWordPress(_ site: Site, folder: URL, placingAt: URL? = nil) throws -> MAMPWordPressSite {
        guard let schema = site.database else { throw backupError("wordpress", site.id) }
        let config = try MAMPWordPressConfig(folder: folder, managedSchema: schema)
        guard !config.site.multisite else { throw backupError("unsupported", site.id) }
        try WordPressContentDirectory.requireNoDatabaseDropIn(in: config, placingAt: placingAt)
        return config.site
    }

    func restoreMatches(_ manifest: SiteBackupManifest, _ site: Site) throws {
        guard let creation = site.creationId, creation == manifest.creationId, manifest.siteID == site.id,
              manifest.path == site.path, manifest.kind == site.kind, manifest.php == site.php,
              manifest.database?.schema == site.database else { throw backupError("identity", site.id) }
    }

    @discardableResult
    func beginBackupRestore(_ site: Site, settings: Settings, vault: BackupVault, id: UUID?, recovery: String?,
                            run: BackupRun? = nil) throws -> BackupRecoveryReview? {
        try requireNoResolution(site)
        let file = try backupJournal(site.id)
        let live = settings.htdocs.appending(path: site.path)
        func checkReview() throws {
            guard let review = run?.reviewedSite else { return }
            let current = try self.settings()
            guard current == settings, try SiteRegistry(current).sites.contains(site),
                  (try? BackupSiteReview(site: site, settings: current)) == review else {
                throw backupError("identity", site.id)
            }
        }
        if let recovery {
            try checkReview()
            try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
            if let review = run?.recovery {
                guard try SiteBackupArchive.digest(Data(contentsOf: file)) == review.journalDigest else {
                    throw backupError("identity", site.id)
                }
            }
            let journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
            guard ["resume", "rollback"].contains(recovery), id == nil, journal.site == site, journal.vault == vault.marker,
                  try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                  journal.folder == (try? FolderIdentity(live)) else { throw backupError("identity", site.id) }
            try requireRestoreOwner(journal, settings: settings)
            if journal.checkedResult != nil {
                guard recovery == "resume" else { throw backupError("finish-checked", site.id) }
                // The GUI has just repeated this inspection under both locks.
                if let review = run?.recovery, review.finishChecked { return review }
                let status = inspectRecovery(file, settings: settings, vault: vault, marker: journal.vault, run: run)
                guard let review = status.review, review.finishChecked, review.target.site == site else {
                    throw LocalWebError(status.detail ?? StoredMessage("backupRecovery." + (status.notPossible ?? .invalidJournal).rawValue))
                }
                return review
            }
            if recovery == "resume", !journal.rollingBack, journal.phase != "unchanged" {
                try requireRestoreDestination(site, settings: settings, registry: SiteRegistry(settings))
            }
            try vault.requireSupported(journal.candidate)
            if !["quiescing", "evacuating", "unchanged"].contains(journal.phase) ||
                !entryIsMissing(vault.generation(journal.before)) {
                try vault.requireSupported(journal.before)
            }
            return nil
        }
        try requireNoBackupRestore(site.id)
        guard site.creationId != nil, let id else { throw backupError("identity", site.id) }
        try restoreMatches(vault.read(id, run: run), site)
        run?.begin(.quiescing)
        try checkReview()
        try requireRestoreDestination(site, settings: settings, registry: SiteRegistry(settings))
        let journal = BackupRestoreJournal(site: site, parent: try FolderIdentity(live.deletingLastPathComponent()),
            folder: try? FolderIdentity(live), vault: vault.marker, candidate: id, before: UUID(), workID: UUID(),
            state: nil, rollingBack: false, phase: "quiescing", databaseSwitchStarted: false)
        try writePrivateFile(backupJSON(journal), to: file)
        #if DEBUG
        backupCheckpoint?("quiescing")
        #endif
        return nil
    }

    func restoreFullBackup(_ site: Site, settings: Settings, vault: BackupVault, recovery: String?, db: Database?, run: BackupRun? = nil,
                           checkedReview: BackupRecoveryReview? = nil,
                           installedFile: (MaintenanceFile) -> Void = { _ in },
                           onSwitching: () -> Void = {}, onVerified: () -> Void = {},
                           onBeforeGeneration: (UUID) -> Void = { _ in }) throws -> SiteBackupRecord {
        try requireNoResolution(site)
        let file = try backupJournal(site.id)
        let live = settings.htdocs.appending(path: site.path)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        var journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
        try checkedReview?.checkCompletion(file, vault: vault, settings: settings)
        guard journal.site == site, journal.vault == vault.marker,
              (site.database != nil) == (db != nil) else { throw backupError("identity", site.id) }
        // A crash between DROP and CREATE can leave only the schema absent.
        // Never use its absence as a substitute for local ownership.
        var allowMissing = journal.databaseSwitchStarted != false && ["switching-database", "rolling-back"].contains(journal.phase)
        var ownershipFailed = false
        func checkOwner() throws {
            ownershipFailed = true
            try requireRestoreOwner(journal, settings: settings)
            if let db, !allowMissing, try !db.contains(site) { throw CreationMismatch() }
            ownershipFailed = false
        }
        if recovery != nil { try checkOwner() }
        if journal.phase == "checked" {
            guard recovery == "resume" else { throw backupError("finish-checked", site.id) }
        } else if recovery == "rollback" { journal.rollingBack = true }
        func checkpoint(_ phase: String) throws {
            journal.phase = phase
            try writePrivateFile(backupJSON(journal), to: file)
            run?.committed.rollingBack = journal.rollingBack
            switch phase {
            case "checked": run?.begin(.checked)
            case "unchanged": run?.begin(.unchanged)
            case "evacuating": run?.begin(.evacuating)
            case "prepared": run?.begin(.prepared)
            case "rolling-back": run?.begin(.rollingBack)
            case "switching-files": run?.begin(.switchingFiles)
            case "switching-database": run?.begin(.switchingDatabase)
            default: break
            }
            #if DEBUG
            backupCheckpoint?(phase)
            #endif
        }
        var expectedFile = journal.folder == nil ? try MaintenanceFile(live) : nil
        if ["quiescing", "evacuating", "unchanged"].contains(journal.phase) {
            if journal.rollingBack || journal.phase == "unchanged" {
                try checkpoint("unchanged")
                run?.committed.effect = .unchanged
                onVerified()
                return try vault.currentVerification(vault.record(journal.candidate))
            }
            try checkpoint("evacuating")
            if entryIsMissing(vault.generation(journal.before)) {
                _ = try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "pre-restore", id: journal.before, run: run)
            }
            let before = try vault.read(journal.before, run: run)
            try restoreMatches(before, site)
            _ = try vault.change(journal.before, action: "freeze")
            journal.state = try db.map { database in try store.ownedState { try database.contains(site) } }
            try checkpoint("prepared")
        } else if journal.rollingBack && journal.phase != "checked" {
            try checkpoint("rolling-back")
        }
        onBeforeGeneration(journal.before)
        let work = layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
        let reservation = work.appending(path: ".reservation")
        // A swap can move a sync arrival into work. Even a later recovery must
        // leave it alone if verification was interrupted or failed.
        let pendingSwap = work.appending(path: ".unverified-swap")
        defer {
            if !entryIsMissing(pendingSwap) { run?.cleanup.keep(work, backupError("changed", work.path)) }
        }
        func clearWork() throws {
            guard !entryIsMissing(work) else { return }
            try requirePrivateFile(work, mode: 0o700, type: S_IFDIR)
            guard entryIsMissing(pendingSwap) else { throw backupError("changed", work.path) }
            guard try decodeUniqueRecord(BackupVault.Reservation.self, from: reservation) ==
                BackupVault.Reservation(vault: journal.workID, directory: try FolderIdentity(work)) else { throw CreationMismatch() }
            try fs.removeItem(at: work)
        }
        // Serving may have resumed after the last checkpoint. Later edits belong to the user.
        if let result = journal.checkedResult {
            guard let checkedReview, checkedReview.completion?.pin.receipt.generation == result else {
                throw backupError("identity", site.id)
            }
            let row = try vault.requireSupported(result)
            try clearWork()
            try checkOwner()
            try checkedReview.checkCompletion(file, vault: vault, settings: settings)
            run?.committed.rollingBack = journal.rollingBack
            run?.committed.effect = journal.rollingBack ? .rolledBack : .restored
            onVerified()
            return row
        }
        func apply() throws -> SiteBackupRecord {
            guard try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                  journal.folder == (try? FolderIdentity(live)), try SiteRegistry(settings).sites.contains(site)
            else { throw backupError("identity", site.id) }
            let target = journal.rollingBack ? journal.before : journal.candidate
            let other = journal.rollingBack ? journal.candidate : journal.before
            let previous = try vault.read(other, run: run)
            try clearWork()
            guard mkdir(work.path, 0o700) == 0 else { throw backupError("destination", work.path) }
            try writePrivateFile(backupJSON(BackupVault.Reservation(vault: journal.workID, directory: try FolderIdentity(work))), to: reservation)
            let materialized = work.appending(path: "materialized")
            try directory(materialized, privateAccess: true)
            let manifest = try vault.read(target, into: materialized, run: run)
            try restoreMatches(manifest, site)
            try restoreMatches(previous, site)
            try manifest.multisite?.requireDestination(port: settings.sitePort, path: site.path)
            let wordpress = try backupWordPressConfiguration(site, folder: materialized.appending(path: "site"), settings: settings, placingAt: live)
            guard wordpress?.mode == manifest.multisite?.mode else { throw backupError("network-config", site.id) }
            let sql = materialized.appending(path: "database.sql")
            if let metadata = manifest.database, let db {
                run?.begin(.testRestore)
                try checkDumpTrailer(sql)
                try db.verifyRestoreCandidate(site, sql: sql, expected: metadata) { candidate in
                    guard try wordpress?.networkMetadata(in: candidate) == manifest.multisite else { throw backupError("network-config", site.id) }
                }
            }
            // Preserve a recoverable phase if the interrupted DB is still absent.
            if let db, allowMissing, try !db.contains(site) {
                run?.begin(.switchingFiles)
            } else {
                allowMissing = false
                try checkpoint("switching-files")
            }
            try switchBackupFiles(live: live, staged: materialized.appending(path: "site"), other: previous.members,
                                  desired: manifest.members, work: work, run: run, beforeSwitch: checkOwner,
                                  expectedFile: expectedFile, pendingSwap: pendingSwap) { installed in
                expectedFile = installed
                installedFile(installed)
            }
            try checkpoint("switching-database")
            let untouched = journal.rollingBack && journal.databaseSwitchStarted == false
            if let db, let metadata = manifest.database { try db.requireBackupDatabaseQuiet(metadata.schema) }
            if let db, let metadata = manifest.database, !untouched {
                try checkOwner()
                #if DEBUG
                backupCheckpoint?("before-database-replace")
                #endif
                try db.replace(site, sql: sql, collation: metadata.collation) {
                    // Keep the in-memory value unchanged if the atomic journal write fails.
                    if journal.databaseSwitchStarted != true {
                        var started = journal
                        started.databaseSwitchStarted = true
                        try writePrivateFile(backupJSON(started), to: file)
                        journal = started
                        #if DEBUG
                        self.backupCheckpoint?("database-switch-started")
                        #endif
                    }
                    allowMissing = true
                }
                allowMissing = false
                guard try db.backupMetadata(metadata.schema).inventory == metadata.inventory else { throw backupError("database", site.id) }
                guard try wordpress?.networkMetadata(in: db) == manifest.multisite else { throw backupError("network-config", site.id) }
                guard var state = journal.state else { throw CreationMismatch() }
                if !journal.rollingBack {
                    let history = try store.scan()
                    guard history.issues.isEmpty, history.heads.count <= 1 else { throw backupError("history", site.id) }
                    state.generation = history.heads.first
                    state.unsaved = true
                }
                try checkOwner()
                try store.write(state)
            }
            try checkOwner()
            try checkpoint("checked")
            run?.committed.effect = journal.rollingBack ? .rolledBack : .restored
            let row = try vault.currentVerification(vault.record(target))
            try clearWork()
            onVerified()
            return row
        }
        // From here on, losing the journal cannot by itself authorize readmission.
        onSwitching()
        do { return try apply() }
        catch {
            guard !ownershipFailed, !journal.rollingBack, journal.phase != "checked", entryIsMissing(pendingSwap) else { throw error }
            try checkOwner()
            let failure = error
            run?.remember(error)
            journal.rollingBack = true
            try checkpoint("rolling-back")
            try rethrowAfterCleanup(failure) { _ = try apply() }
        }
    }

    func backupChildren(_ members: [BackupMember]) -> [String: [BackupMember]] {
        Dictionary(grouping: members.dropFirst(), by: { String($0.path.split(separator: "/")[1]) })
    }

    // Preserve the site's directory identity in sites.json. Replace one direct child
    // atomically and accept only complete old/new subtrees when recovering a crash.
    private func switchBackupFiles(live: URL, staged: URL, other: [BackupMember], desired: [BackupMember],
                                   work: URL, run: BackupRun?, beforeSwitch: () throws -> Void,
                                   expectedFile: MaintenanceFile?, pendingSwap: URL,
                                   installedFile: (MaintenanceFile) -> Void) throws {
        let current = try SiteBackupArchive.inventory(live, run: run)
        let next = desired.filter { $0.path != "database.sql" }
        let old = other.filter { $0.path != "database.sql" }
        guard let root = next.first, root.kind == old.first?.kind, root.kind == current.first?.kind else { throw backupError("changed", live.path) }
        if root.kind == .file {
            run?.begin(.switchingFiles, count: 0, totalCount: 1)
            guard current == old || current == next else { throw backupError("changed", live.path) }
            try beforeSwitch()
            if current != next {
                // Only a single-file restore replaces the root. Trust the staged
                // inode we actually installed, never a later read of the live path.
                let replacement = try MaintenanceFile(staged)
                guard replacement.type == S_IFREG else { throw backupError("volume", live.path) }
                try writePrivateFile(Data(), to: pendingSwap, exclusive: true)
                guard let expectedFile, (try? MaintenanceFile(live)) == expectedFile else {
                    throw backupError("changed", work.path)
                }
                #if DEBUG
                backupCheckpoint?("before-single-file-swap")
                #endif
                guard renamex_np(staged.path, live.path, UInt32(RENAME_SWAP)) == 0 else {
                    try removeIfPresent(pendingSwap)
                    throw backupError("volume", live.path)
                }
                guard (try? MaintenanceFile(staged)) == expectedFile,
                      (try? SiteBackupArchive.inventory(staged)) == current else { throw backupError("changed", work.path) }
                try removeIfPresent(pendingSwap)
                installedFile(replacement)
            }
            run?.advance(count: 1)
        } else {
            let have = backupChildren(current), want = backupChildren(next), prior = backupChildren(old)
            let names = Set(have.keys).union(want.keys).sorted()
            run?.begin(.switchingFiles, count: 0, totalCount: names.count)
            try beforeSwitch()
            for name in names {
                guard have[name] == want[name] || have[name] == prior[name] else { throw backupError("changed", name) }
                if have[name] == want[name] { run?.advance(count: 1); continue }
                let dest = live.appending(path: name)
                let src = staged.appending(path: name)
                let result: Int32
                if want[name] == nil {
                    result = renamex_np(dest.path, work.appending(path: UUID().uuidString).path, UInt32(RENAME_EXCL))
                } else {
                    result = renamex_np(src.path, dest.path, UInt32(have[name] == nil ? RENAME_EXCL : RENAME_SWAP))
                }
                guard result == 0 else { throw backupError("volume", dest.path) }
                run?.advance(count: 1)
            }
            var info = stat()
            guard lstat(live.path, &info) == 0, chmod(live.path, (info.st_mode & 0o666) | root.executeBits) == 0 else { throw backupError("file", live.path) }
        }
        guard try SiteBackupArchive.inventory(live, run: run) == next else { throw backupError("changed", live.path) }
    }
}
