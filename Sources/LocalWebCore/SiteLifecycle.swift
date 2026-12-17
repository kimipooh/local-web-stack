import Foundation

public struct WordPressSetup: Sendable {
    public let locale: String
    public let username: String
    public let email: String
    let password: String

    public init(locale: String = "ja", username: String, email: String, password: String) {
        self.locale = locale
        self.username = username
        self.email = email
        self.password = password
    }

    func validate() throws {
        guard matches(locale, #"^[A-Za-z][A-Za-z0-9_-]{0,31}\z"#),
              matches(username, #"^[A-Za-z0-9_.@-]{1,60}\z"#),
              matches(email, #"^[^@\s]+@[^@\s]+\.[^@\s]+\z"#),
              !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              password.utf8.count < 1024,
              password.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw LocalWebError(StoredMessage("siteLifecycle.check-wordpress-language-code-admin-username-email"))
        }
    }
}

public struct SiteDeletionPlan: OperationPlan, Sendable {
    public var token: UUID?
    public let id: String
    let registration: Data
    let folderIdentity: FolderIdentity?
    var retainedFile: BackupFileIdentity?
    var registrationDigest: String?

    package func registrationMissing(_ error: Error) -> Bool {
        (error as? LocalWebError)?.message == StoredMessage("stack.site-not-found", id)
    }

    package func sameDeletionTarget(as opened: Self, afterStop: Bool) -> Bool {
        guard id == opened.id, registration == opened.registration,
              registrationDigest == opened.registrationDigest, folderIdentity == opened.folderIdentity,
              retainedFile == opened.retainedFile, var before = opened.conditions, let now = conditions else { return false }
        if afterStop { before.published = now.published }
        return before == now
    }
    // Older plans decode with no conditions and must be reviewed again.
    private(set) var conditions: Conditions?

    struct Conditions: Codable, Equatable, Sendable {
        let sharedRoot: URL
        let path: String
        let database: String?
        let sharedDatabase: Bool
        let hasGenerations: Bool
        let folderMissing: Bool
        let createdFolder: Bool
        let ownsFolder: Bool
        var deleteFolder: Bool
        var published: Bool
        let wordpressTrash: WordPressTrashCheck?
    }

    package var registrationOnly: Bool {
        conditions?.database == nil && !(conditions?.deleteFolder == true && canTrashFolder)
    }
    public var isWordPress: Bool { conditions?.wordpressTrash != nil }
    package var databaseImpact: (shared: Bool, generations: Bool, trash: Bool)? {
        guard let conditions, conditions.database != nil else { return nil }
        return (conditions.sharedDatabase, conditions.hasGenerations, conditions.deleteFolder && canTrashFolder)
    }
    public var canTrashFolder: Bool {
        if let check = conditions?.wordpressTrash { return check == .eligible }
        return conditions?.ownsFolder == true
    }
    public var blocked: String? {
        conditions?.published == true ? coreText("siteLifecycle.site-published-stop-it-before-deleting") : nil
    }

    public func selectingFolderForTrash() -> SiteDeletionPlan? {
        guard token == nil, canTrashFolder else { return nil }
        // Both options shown in a review describe the same registration and folder.
        var plan = self
        plan.conditions?.deleteFolder = true
        return plan
    }

    public var removes: [String] {
        guard let conditions else { return [] }
        var items = [coreText("siteLifecycle.site-registration", id), coreText("siteLifecycle.connection-settings-local-state-this-mac-if")]
        if let schema = conditions.database, !conditions.sharedDatabase {
            items.append(coreText("siteLifecycle.local-database-account-if-present", schema))
        }
        if conditions.hasGenerations {
            items.append(coreText("siteLifecycle.active-shared-database-generations-moved-from-db", id))
        }
        if conditions.deleteFolder && canTrashFolder {
            let path = isWordPress ? conditions.sharedRoot.appending(path: "htdocs").appending(path: conditions.path).path : conditions.path
            items.append(coreText("siteLifecycle.site-folder-move-trash", path))
        }
        return items
    }

    public var keeps: [String] {
        guard let conditions else { return [] }
        var items: [String] = []
        if let schema = conditions.database {
            items.append(conditions.sharedDatabase
                ? coreText("siteLifecycle.local-database-account-also-used-by-another", schema)
                : coreText("siteLifecycle.pre-deletion-database-dump-backups-this-mac"))
        }
        if conditions.hasGenerations {
            items.append(coreText("siteLifecycle.archive-shared-database-generations-deleted-site-generations"))
        } else if conditions.database != nil {
            items.append(coreText("siteLifecycle.shared-database-generations-none"))
        }
        if !conditions.deleteFolder || !canTrashFolder {
            let reason: String
            if let check = conditions.wordpressTrash {
                reason = check.reason?.display ?? coreText("siteLifecycle.wordpress-folder-select-checkbox")
            } else {
                reason = switch (conditions.folderMissing, conditions.createdFolder) {
                case (true, true): coreText("siteLifecycle.folder-created-by-app-has-since-disappeared")
                case (true, false): coreText("siteLifecycle.folder-selected-by-user-has-since-disappeared")
                case (false, true): conditions.ownsFolder ? coreText("siteLifecycle.created-by-app-select-checkbox-move-it") : coreText("siteLifecycle.kept-because-user-replaced-folder")
                case (false, false): coreText("siteLifecycle.kept-because-user-selected-folder")
                }
            }
            items.append(coreText("siteLifecycle.site-folder", conditions.path, reason))
        }
        return items
    }

    var wordpressDeletionNotice: String? {
        guard let conditions, let check = conditions.wordpressTrash else { return nil }
        if let reason = check.reason { return coreText("siteLifecycle.wordpress-folder-not-trashed-reason", reason.display) }
        return coreText(conditions.deleteFolder ? "siteLifecycle.wordpress-folder-trashed" : "siteLifecycle.wordpress-folder-kept")
    }
}

public struct SiteDatabaseConnection: Sendable {
    public let database: String
    public let user: String
    public let password: String
    public let socket: String
    public var host: String { "localhost:\(socket)" }
}

extension LocalStack {
    public func createSite(id: String, path: String? = nil, kind: SiteKind, php: String? = nil,
                           database: Bool = false, name: String? = nil, existingFolder: Bool = false,
                           wordpress: WordPressSetup? = nil) throws {
        try locked {
            let settings = try settings()
            let sites = try readSites(settings, requiringUnusedID: id)
            guard (kind == .wordpress) == (wordpress != nil) else {
                throw LocalWebError(StoredMessage("siteLifecycle.enter-administrator-details-create-wordpress-site"))
            }
            guard kind != .staticSite || (php == nil && !database) else {
                throw LocalWebError(StoredMessage("stack.static-sites-don-t-support-php-or"))
            }
            try wordpress?.validate()
            let available = kind == .staticSite ? [:] : installations(settings)
            let series = try selectedPHP(kind: kind, requested: php, available: available)
            let schema = database || wordpress != nil ? "lw_\(id)" : nil
            var site = Site(id: id, name: name ?? id, path: path ?? id, kind: kind, database: schema,
                            php: series, createdFolder: existingFolder ? nil : true, creationId: UUID())
            let db = Database(settings: settings, layout: layout)
            if schema != nil { try db.verifiedDatadir(allowStopped: true) }
            try requireNoDeletion(site)
            _ = try checkedSites(sites + [site], in: settings)
            let folder = settings.htdocs.appending(path: site.path)
            if wordpress != nil, try apachePublishesHtdocs() {
                throw LocalWebError(StoredMessage("siteLifecycle.stop-publishing-htdocs-before-creating-wordpress-site"))
            }
            if existingFolder {
                try requireRealDirectory(folder)
                if wordpress != nil, !(try fs.contentsOfDirectory(atPath: folder.path)).isEmpty {
                    throw LocalWebError(StoredMessage("siteLifecycle.choose-an-empty-folder-wordpress-installation"))
                }
            } else if !entryIsMissing(folder) {
                throw LocalWebError(StoredMessage("siteLifecycle.site-folder-already-exists-select-it-as"))
            }

            let installer = try wordpress.map { setup in
                try WordPressInstaller(settings: settings, layout: layout, site: site,
                                       php: available[series ?? ""]?.cli, setup: setup)
            }
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            let connectionFile = siteConfig(id, layout: layout)
            try requireRealDirectory(settings.dumps, mayBeMissing: true)
            guard entryIsMissing(store.folder), entryIsMissing(store.stateFile), entryIsMissing(connectionFile) else {
                throw LocalWebError(StoredMessage("siteLifecycle.another-generation-or-local-configuration-has-same"))
            }
            guard try restoreEntry(id: id) == nil else {
                throw LocalWebError(StoredMessage("siteLifecycle.database-restore-incomplete-start-or-save-site"))
            }
            var createdFolders: [URL] = []
            var started: [String] = []
            var ownsSchema = false
            defer { if started.contains("mariadb") { try? stop("mariadb") } }
            do {
                if !existingFolder {
                    var component = settings.htdocs
                    for name in site.path.split(separator: "/") {
                        component.append(path: String(name))
                        if component.path == folder.path || entryIsMissing(component) {
                            try fs.createDirectory(at: component, withIntermediateDirectories: false)
                            createdFolders.append(component)
                            if component.path == folder.path { site.folderIdentity = try FolderIdentity(folder) }
                        } else {
                            try requireRealDirectory(component)
                        }
                    }
                }
                try installer?.download()
                if let schema {
                    try startDatabase(db, started: &started)
                    try db.requireUnusedSchema(schema)
                    try revokeNewSchemaGrants(db, schema)
                    if !entryIsMissing(layout.account),
                       try decode(Accounts.self, from: layout.account).sites[id] != nil {
                        throw LocalWebError(StoredMessage("siteLifecycle.local-database-connection-settings-same-id-still"))
                    }
                    ownsSchema = true
                    try db.prepare([site])
                    try installer?.configureAndInstall()
                    try store.write(GenerationState(unsaved: true))
                }
                if !existingFolder, !site.ownsFolder(folder) {
                    throw LocalWebError(StoredMessage("siteLifecycle.site-folder-was-replaced-during-creation"))
                }
                try update(sites + [site], changed: site, settings: settings, available: available,
                           change: .add(SiteRegistry.registration(for: site)))
            } catch {
                var failures: [String] = []
                if ownsSchema, let schema {
                    for (label, cleanup) in [
                        (coreText("mampSiteImport.database-account"), { try db.dropSchema(schema) }),
                        (coreText("siteLifecycle.database-credentials"), { try db.forgetCredentials(for: id) }),
                        (coreText("siteLifecycle.connection-settings"), { try removeIfPresent(connectionFile) }),
                        (coreText("siteLifecycle.local-state"), { try removeIfPresent(store.stateFile) }),
                    ] {
                        do { try cleanup() }
                        catch { failures.append(label) }
                    }
                }
                var preserved: String?
                for created in createdFolders.reversed() {
                    do {
                        if created.path == folder.path {
                            if site.folderIdentity != nil, site.ownsFolder(folder) {
                                preserved = try preserveFailedFolder(folder, at: layout.backups.appending(path: "failed-\(id)-\(UUID())"))
                            }
                        } else {
                            try removeEmptyDirectory(created)
                        }
                    } catch { failures.append(coreText("siteLifecycle.newly-created-folder")) }
                }
                let detail = failures.isEmpty ? "" : coreText("mampSiteImport.cleanup-failed", String(describing: failures.joined(separator: Localization.listSeparator)))
                let message = redacted(error.localizedDescription) + detail + (preserved.map { coreText("siteLifecycle.partially-created-folder-was-archived-at", String(describing: $0)) } ?? "")
                if error is MariaDBRestartRequired { throw MariaDBRestartRequired(message) }
                throw LocalWebError(message)
            }
        }
    }

    public func siteDeletionPlan(id: String, deleteFolder: Bool = false, remember: Bool = false) throws -> SiteDeletionPlan {
        try locked {
            if remember { try requireReadableRecoveryRecords() }
            let plan = try deletion(id, deleteFolder: deleteFolder).plan
            if remember { return try self.remember(plan, at: layout.state.appending(path: ".delete-plan-\(id).json")) }
            return plan
        }
    }

    @discardableResult
    public func deleteSite(id: String, deleteFolder: Bool = false, confirmedPlan: SiteDeletionPlan? = nil,
                           planToken: UUID? = nil) throws -> String? {
        try deleteSite(id: id, deleteFolder: deleteFolder, confirmedPlan: confirmedPlan, planToken: planToken) { folder in
            var trashed: NSURL?
            try fs.trashItem(at: folder, resultingItemURL: &trashed)
            return trashed as URL?
        }
    }

    @discardableResult
    func deleteSite(id: String, deleteFolder: Bool, confirmedPlan: SiteDeletionPlan? = nil,
                    planToken: UUID? = nil,
                    trash: (URL) throws -> URL?) throws -> String? {
        try locked {
            try deleteSiteLocked(id: id, deleteFolder: deleteFolder, confirmedPlan: confirmedPlan,
                                 planToken: planToken, trash: trash)
        }
    }

    // Called with the local lock already held. The protected route also holds
    // the DB admin and vault locks until completeDeletion returns.
    func deleteSiteLocked(id: String, deleteFolder: Bool, confirmedPlan: SiteDeletionPlan?, planToken: UUID?,
                          fullBackup: PreDeleteBackup? = nil, pin: VaultGenerationPin? = nil,
                          validate: () throws -> Void = {},
                          trash: (URL) throws -> URL?) throws -> String? {
        let (settings, sites, original, plan) = try deletion(id, deleteFolder: deleteFolder)
        try requireDeletionServicesReady(original)
        if plan.conditions?.published == true { throw LocalWebError(StoredMessage("siteLifecycle.site-published-stop-it-before-deleting")) }
        if original.database != nil { try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: true) }
        let confirmation = layout.state.appending(path: ".delete-plan-\(id).json")
        try requireReadableRecoveryRecords()
        if let token = planToken ?? confirmedPlan?.token { try consume(plan, token: token, at: confirmation) }
        else if let expected = confirmedPlan, expected != plan {
            throw LocalWebError(StoredMessage("siteLifecycle.deletion-plan-changed-reopen-plan"))
        }
        let unfinished = try deletionRecords().filter {
            $0.siteID == id || (original.database != nil && $0.database == original.database)
        }
        let trashFolder = deleteFolder && plan.canTrashFolder
        let wordpressTrashReviewed = plan.isWordPress ? trashFolder : nil
        func notice(restartHtdocs: Bool, account: String?) -> String? {
            let messages = [plan.wordpressDeletionNotice, account, restartHtdocs ? Self.htdocsDeletionNotice : nil].compactMap { $0 }
            return messages.isEmpty ? nil : messages.joined(separator: "\n")
        }
        if !unfinished.isEmpty {
            guard fullBackup == nil, unfinished.count == 1, var retry = unfinished.first, retry.fullBackup == nil, retry.mayReviewAgain,
                  retry.registration == plan.registration, retry.folderIdentity == plan.folderIdentity,
                  retry.retainedFile == plan.retainedFile,
                  retry.siteID == id, retry.sharedRoot.path == settings.sharedRoot.path else {
                throw LocalWebError(StoredMessage("siteLifecycle.deletion-was-interrupted-choose-finish-deletion-resume"))
            }
            // A new review must never authorize a DROP using the failed attempt's SQL.
            // Rotate only a dump identified by this record. Leave unexpected files to the guard below.
            // A failed resume can have advanced the step. Reset it on disk first, so the
            // moved dump can still be found if this stops before the new record is saved.
            if retry.step != .backup {
                retry.step = .backup
                try encode(retry, to: retry.file(layout))
            }
            try retry.recoverRotatedDump(layout)
            if let hash = retry.backupHash {
                let backup = retry.backup(layout)
                let prior = entryIsMissing(backup) ? retry.work(layout).appending(path: "backup.sql") : backup
                let retained = layout.backups.appending(path: "deleted-\(id)-\(UUID().uuidString.lowercased()).sql")
                guard try fileDigest(prior).sha256 == hash,
                      renamex_np(prior.path, retained.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw LocalWebError(StoredMessage("deletionRecovery.pre-deletion-dump-has-changed-since-verification"))
                }
                retry.backupHash = nil
                #if DEBUG
                try deletionCheckpoint?("after-retry-rotation")
                #endif
            }
            retry.accountDigest = nil
            retry.trash = trashFolder
            retry.wordpressTrashReviewed = wordpressTrashReviewed
            retry.mayReviewAgain = false
            try encode(retry, to: retry.file(layout))
            let restart = try original.database != nil && apachePublishesHtdocs()
            let account = try completeDeletion(retry, initial: true, trash: trash)
            return notice(restartHtdocs: restart, account: account)
        }
        guard try restoreEntry(id: id) == nil else { throw LocalWebError(StoredMessage("siteLifecycle.database-restore-incomplete")) }
        let previous = GenerationStore(site: original, settings: settings, layout: layout)
        let pending = try previous.pendingDumpForDeletion()
        try previous.checkOwnership { try localDatabaseExists(original, in: settings) }
        let site = original
        let registry = try SiteRegistry.checked(settings, allowSharedDatabase: true)
        let index = try registry.requireRegistration(id, matching: plan.registration, rawDigest: plan.registrationDigest)
        let restartHtdocs = try site.database != nil && apachePublishesHtdocs()
        let schema = sites.contains { $0.id != id && $0.database == site.database } ? nil : site.database
        var record = try DeletionRecord(site: site, registration: plan.registration, index: index,
                                        settings: settings, layout: layout, folderIdentity: plan.folderIdentity,
                                        trash: trashFolder, schema: schema, pending: pending)
        record.wordpressTrashReviewed = wordpressTrashReviewed
        record.fullBackup = fullBackup
        record.retainedFile = plan.retainedFile
        record.step = .backup
        try validate()
        try encode(record, to: record.file(layout))
        let account = try completeDeletion(record, initial: true, pin: pin, trash: trash)
        return notice(restartHtdocs: restartHtdocs, account: account)
    }

    private static var htdocsDeletionNotice: String { coreText("siteLifecycle.stop-restart-htdocs-mode-remove-access-restrictions") }

    public func siteDatabaseConnection(id: String) throws -> SiteDatabaseConnection? {
        try locked {
            let site = try selectSites(readSites(settings(), selecting: id), id: id)[0]
            guard let database = site.database,
                  !entryIsMissing(siteConfig(id, layout: layout)),
                  !entryIsMissing(layout.account),
                  let password = try decode(Accounts.self, from: layout.account).sites[id] else { return nil }
            return SiteDatabaseConnection(database: database, user: database, password: password,
                                          socket: layout.socket("mariadb").path)
        }
    }

    private func apachePublishesHtdocs() throws -> Bool {
        guard owned(readRecord("apache", layout)) != nil else { return false }
        return try publicationState().currentMode != .site
    }

    func deletion(_ id: String, deleteFolder: Bool) throws -> (settings: Settings, sites: [Site], site: Site, plan: SiteDeletionPlan) {
        let settings = try settings()
        try requireNoBackupRestore(id)
        let registry = try SiteRegistry.checked(settings, allowSharedDatabase: true)
        try registry.requireSupportedID(id)
        let sites = registry.sites
        guard let index = sites.firstIndex(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("stack.site-not-found", String(describing: id)))
        }
        let site = sites[index]
        try requireNoResolution(site)
        let active = try publicationState()
        let published = owned(readRecord("apache", layout)) != nil &&
            (active.sites.contains(id) || (active.currentMode != .site && site.database == nil))
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let folder = settings.htdocs.appending(path: site.path)
        let identity = try? FolderIdentity(folder)
        let wordpressTrash = try site.kind == .wordpress
            ? checkWordPressTrash(site, in: settings, sites: sites, expectedIdentity: identity) : nil
        let conditions = SiteDeletionPlan.Conditions(
            sharedRoot: settings.sharedRoot, path: site.path, database: site.database,
            sharedDatabase: site.database.map { schema in sites.contains { $0.id != id && $0.database == schema } } ?? false,
            hasGenerations: !entryIsMissing(store.folder), folderMissing: entryIsMissing(folder),
            createdFolder: site.createdFolder == true, ownsFolder: site.ownsFolder(identity: identity),
            deleteFolder: deleteFolder, published: published, wordpressTrash: wordpressTrash)
        let plan = SiteDeletionPlan(token: nil, id: id, registration: try registry.registration(at: index),
                                    folderIdentity: identity, retainedFile: site.isSingleFile(in: settings) ? try BackupFileIdentity(folder) : nil,
                                    registrationDigest: registry.registrationDigest(at: index), conditions: conditions)
        return (settings, sites, site, plan)
    }
}
