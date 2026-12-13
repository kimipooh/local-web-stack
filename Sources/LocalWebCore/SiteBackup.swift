import Darwin
import Foundation

public struct SiteBackupResult: Codable {
    public var generations: [SiteBackupRecord] = []
    public var registry: String?
    public var site: String?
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

extension LocalStack {
    public func siteBackup(action: String, site id: String? = nil, generation: UUID? = nil,
                           vault location: URL? = nil, allowSharedVault: Bool = false, file: URL? = nil,
                           path: String? = nil, schema: String? = nil, confirm: Bool = false,
                           confirmSharedFiles: Bool = false, recovery: String? = nil,
                           retryCommand: String = "localweb") throws -> SiteBackupResult {
        var captured = try withDatabaseAdminLock {
            try locked {
                let settings = try settings()
                if let file, action != "export", action != "create", BackupVault.overlapsLegacyStorage(
                    file.standardizedFileURL, layout: layout, settings: settings
                ) { throw backupError("legacy-generation") }
                if ["verify", "check"].contains(action), let file {
                    _ = try SiteBackupArchive.read(file.standardizedFileURL)
                    return SiteBackupResult()
                }
                if action == "import", let file {
                    return try importFullBackup(file, settings: settings, id: id, path: path, schema: schema, confirm: confirm)
                }
                if action != "list", let id {
                    let registry = try SiteRegistry(settings)
                    try registry.requireSupportedID(id)
                    if action == "restore", !registry.sites.contains(where: { $0.id == id }) {
                        try SiteRegistry.requireNoLegacyData(id, in: settings, layout: layout)
                    }
                }
                let vault = try BackupVault(stack: self, settings: settings, location: location, allowShared: allowSharedVault)
                return try withLocalLock(at: vault.folder.appending(path: ".lock")) {
                    if let generation, action != "list" { try vault.requireSupported(generation) }
                    try reconcileFullBackupWork(settings)
                    try vault.cleanReservations()
                    var result = SiteBackupResult()
                    if vault.shared { result.notice = coreText("siteBackup.shared-vault") }
                    switch action {
                    case "list":
                        result.vault = vault.folder.path
                        result.generations = try vault.list().filter { id == nil || $0.site == id }
                        if result.generations.contains(where: { $0.verification == "unsupported" }) {
                            result.addNotes([coreText("siteBackup.legacy-generation-label"), coreText("siteBackup.legacy-generation")])
                        }
                    case "create", "restore":
                        guard let id, let site = try SiteRegistry(settings).sites.first(where: { $0.id == id }) else {
                            throw backupError("site", id ?? "")
                        }
                        if action == "create", let file {
                            _ = try exportDestination(file, vault: vault, settings: settings)
                        }
                        result.site = id
                        try recordingFullBackupFailure(operation: action, site: id) {
                            if action == "restore", !confirmSharedFiles { throw backupError("shared-files", site.path) }
                            try backupGuards(site, settings: settings, recovering: recovery != nil)
                            let row = try withBackupMaintenance(site, settings: settings, begin: {
                                if action == "restore" {
                                    try beginBackupRestore(site, settings: settings, vault: vault, id: generation, recovery: recovery)
                                }
                            }) {
                                try withBackupDatabase(site, settings: settings) { db in
                                    if action == "restore" {
                                        return try restoreFullBackup(site, settings: settings, vault: vault,
                                                                     recovery: recovery, db: db) { result.beforeGeneration = $0 }
                                    }
                                    return try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "manual") { result.describeNetwork($0) }
                                }
                            }
                            result.generations = [row]
                            if action == "create" {
                                result.vault = vault.folder.path
                                result.archivePath = vault.archive(row.generation).path
                            }
                        }
                    default:
                        guard let generation else { throw backupError("generation") }
                        switch action {
                        case "verify", "check":
                            _ = try vault.read(generation)
                            result.generations = [try vault.record(generation)]
                        case "export":
                            guard let file else { throw backupError("destination", "") }
                            let output = try exportDestination(file, vault: vault, settings: settings)
                            let shared = inside(canonical(output), settings.sharedRoot)
                            let tmp = output.deletingLastPathComponent().appending(path: ".export-" + UUID().uuidString)
                            let manifest = try vault.read(generation)
                            defer { try? removeIfPresent(tmp) }
                            try SiteBackupArchive.copy(vault.archive(generation), to: tmp)
                            let (_, digest) = try SiteBackupArchive.read(tmp)
                            let row = try vault.record(generation)
                            guard digest == row.manifestSHA256 else { throw backupError("invalid") }
                            guard renamex_np(tmp.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
                                throw backupOutputError(errno, output)
                            }
                            result.site = row.site
                            result.vault = vault.folder.path
                            result.archivePath = vault.archive(generation).path
                            result.fileName = output.lastPathComponent
                            result.generations = [row]
                            result.destination = output.path
                            let knownSync = shared || (try? checkLocalEnvironmentPath(canonical(output))) == nil
                            result.notice = coreText(knownSync ? "siteBackup.export-shared" : "siteBackup.export", manifest.secretTypes.joined(separator: ", "))
                        case "pin", "unpin", "delete", "freeze", "unfreeze":
                            if ["delete", "unfreeze"].contains(action) { try requireNoBackupRestore(vault.record(generation).site) }
                            result.generations = [try vault.change(generation, action: action)]
                        default: throw backupError("invalid")
                        }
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
            let exported = try siteBackup(action: "export", generation: row.generation, vault: location,
                                          allowSharedVault: allowSharedVault, file: file)
            captured.destination = exported.destination
            captured.fileName = exported.fileName
            if let notice = exported.notice { captured.addNotes([notice]) }
            return captured
        } catch {
            func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            var retry = "\(retryCommand) site-backup export --generation \(row.generation.uuidString) --output " + quoted(file.path)
            if let location { retry += " --vault " + quoted(location.path) }
            if allowSharedVault { retry += " --allow-shared-vault" }
            throw LocalWebError(StoredMessage("siteBackup.export-failed", row.generation.uuidString, error.localizedDescription, retry))
        }
    }

    private func exportDestination(_ file: URL, vault: BackupVault, settings: Settings) throws -> URL {
        let output = file.standardizedFileURL
        var info = stat()
        if lstat(output.path, &info) == 0 {
            throw backupError(info.st_mode & S_IFMT == S_IFDIR ? "output-directory" : "output-exists", output.path)
        }
        guard errno == ENOENT else { throw backupOutputError(errno, output) }
        guard !file.hasDirectoryPath else { throw backupError("output-directory", output.path) }
        let protected = [vault.folder, settings.htdocs, settings.dumps, settings.sharedRoot.appending(path: "config"), layout.root]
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
    private func recordingFullBackupFailure<T>(operation: String, site: String, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch {
            let reason = redacted(error.localizedDescription)
            let failure = FullBackupFailure(operation: operation, site: site, reason: reason,
                                            time: ISO8601DateFormatter().string(from: Date()))
            try writePrivateFile(backupJSON(failure), to: layout.state.appending(path: ".full-backup-last-failure-" + site + ".json"))
            throw LocalWebError(reason)
        }
    }

    private func importFullBackup(_ file: URL, settings: Settings, id: String?, path: String?, schema: String?,
                                  confirm: Bool) throws -> SiteBackupResult {
        let manifest = try SiteBackupArchive.supportedManifest(file.standardizedFileURL).manifest
        let target = id ?? manifest.siteID
        try SiteRegistry(settings).requireSupportedID(target)
        try SiteRegistry.requireNoLegacyData(target, in: settings, layout: layout)
        let work = try backupWork()
        return try Result {
            try importFullBackup(file, work: work, settings: settings, id: id, path: path, schema: schema, confirm: confirm)
        }.finishing { try removeIfPresent(work) }
    }

    private func importFullBackup(_ file: URL, work: URL, settings: Settings, id: String?, path: String?, schema: String?,
                                  confirm: Bool) throws -> SiteBackupResult {
        let content = work.appending(path: "content")
        try directory(content, privateAccess: true)
        let (manifest, _) = try SiteBackupArchive.read(file.standardizedFileURL, into: content)
        let newID = id ?? manifest.siteID
        try SiteRegistry.requireNoLegacyData(newID, in: settings, layout: layout)
        try reconcileFullBackupWork(settings, keeping: work)
        let site = manifest.site(id: newID, path: path ?? manifest.path, creation: UUID(), schema: schema ?? manifest.database?.schema)
        guard (site.database != nil) == manifest.hasDatabase else { throw backupError("unsupported", newID) }
        try manifest.multisite?.requireDestination(port: settings.sitePort, path: site.path)
        try site.validate(in: settings)
        let registry = try SiteRegistry(settings)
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
        guard !(try databaseSaveRegistrations()).values.contains(where: { $0.hasPrefix(newID + ":") }),
              try entryIsMissing(layout.account) || decode(Accounts.self, from: layout.account).sites[newID] == nil
        else { throw backupError("destination", destination.path) }
        try requireNoDeletion(site)
        let wordpress = try backupWordPressConfiguration(site, folder: staged, settings: settings, placingAt: destination)
        guard wordpress?.mode == manifest.multisite?.mode else { throw backupError("network-config", site.id) }
        let apache = owned(try verifiedStopRecord("apache"))
        if apache != nil, try publicationState().currentMode != .site { throw backupError("htdocs") }
        let sql = content.appending(path: "database.sql")
        if let meta = manifest.database {
            try checkDumpTrailer(sql)
            let source = manifest.site(id: manifest.siteID, path: manifest.path, creation: manifest.creationId, schema: meta.schema)
            let verifier = Database(settings: settings, layout: layout)
            let archivedWP = try backupWordPressConfiguration(source, folder: staged, settings: settings, placingAt: destination)
            try verifier.verifyRestoreCandidate(source, sql: sql, expected: meta) { candidate in
                guard try archivedWP?.networkMetadata(in: candidate) == manifest.multisite else { throw backupError("network-config", site.id) }
            }
            if site.database != source.database {
                // Keep object definers unchanged. Prove this exact schema/user can
                // reload the dump before creating anything in the destination database.
                try verifier.verifyRestoreCandidate(site, sql: sql, expected: meta)
            }
        }
        if !confirm, !entryIsMissing(layout.data), entryIsMissing(layout.data.appending(path: "mysql")) {
            guard try fs.contentsOfDirectory(atPath: layout.data.path).isEmpty else { throw backupError("database", newID) }
            return result
        }
        try withBackupDatabase(site, settings: settings, creating: true) { db in
            if let db, let schema = site.database, let meta = manifest.database {
                try db.requireUnusedSchema(schema)
                let version = try db.serverValue("SELECT VERSION()")
                guard version.split(separator: ".").prefix(2) == meta.version.split(separator: ".").prefix(2) else {
                    throw backupError("database", schema)
                }
            }
            guard confirm else { return }
            var allocated = false
            var placed = false
            do {
                if let db, let meta = manifest.database, let schema = site.database {
                    allocated = true
                    try db.prepare([site])
                    try db.replace(site, sql: sql, collation: meta.collation)
                    guard try db.backupMetadata(schema).inventory == meta.inventory else { throw backupError("database", schema) }
                }
                guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw backupError("volume", destination.path)
                }
                placed = true
                guard try SiteBackupArchive.inventory(destination) == manifest.members.filter({ $0.path != "database.sql" }) else {
                    throw backupError("changed", destination.path)
                }
                if let db, let network = manifest.multisite {
                    guard try wordpress?.networkMetadata(in: db) == network else { throw backupError("network-config", site.id) }
                } else if let db, site.kind == .wordpress {
                    let source = try backupWordPress(site, folder: destination)
                    let urls = try wordpressURLs(source, db: db)
                    let cli = try WordPressCLI(settings: settings, layout: layout, site: site, php: site.php.flatMap { installations(settings)[$0]?.cli })
                    let target = MAMPWordPressDatabaseTarget(site: source, layout: layout)
                    try target.verify(cli)
                    try replaceMAMPURLs(cli: cli, target: target, originals: [urls.home, urls.site], url: URL(string: url)!, job: work)
                    let after = try wordpressURLs(source, db: db)
                    guard after.home == url, after.site == url else { throw backupError("wordpress", site.id) }
                }
                var registered = site
                if site.kind == .wordpress {
                    registered.createdFolder = true
                    registered.folderIdentity = try FolderIdentity(destination)
                }
                if db != nil { try store.write(GenerationState(unsaved: true)) }
                _ = try SiteRegistry.apply(.add(SiteRegistry.registration(for: registered)), id: site.id, in: settings, layout: layout)
            } catch {
                try rethrowAfterCleanup(error) {
                    // A concurrently registered destination is never ours to remove.
                    let latest = try SiteRegistry(settings)
                    try latest.requireUnusedID(site.id)
                    guard !latest.sites.contains(where: {
                        $0.path == site.path || (site.database != nil && $0.database == site.database)
                    }) else { throw backupError("changed", site.id) }
                    if placed {
                        guard try SiteBackupArchive.inventory(destination) == manifest.members.filter({ $0.path != "database.sql" }),
                              renamex_np(destination.path, staged.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("changed", destination.path) }
                    }
                    if allocated, let schema = site.database, let db {
                        try db.dropSchema(schema)
                        try db.forgetCredentials(for: site.id)
                        try removeIfPresent(siteConfig(site.id, layout: layout))
                        try removeIfPresent(store.stateFile)
                    }
                }
            }
        }
        return result
    }
}
