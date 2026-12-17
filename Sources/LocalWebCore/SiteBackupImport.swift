import Darwin
import Foundation

package struct BackupImportTarget: Equatable, Sendable {
    package var id: String
    package var path: String
    package var schema: String?
    package var name: String?
    package var php: String?

    package init(id: String, path: String, schema: String? = nil, name: String? = nil, php: String? = nil) {
        self.id = id
        self.path = path
        self.schema = schema
        self.name = name
        self.php = php
    }
}

package struct BackupSource: Sendable {
    package let original: BackupImportTarget
    package let name: String
    package let kind: SiteKind
    package let singleFile: Bool
    package let port: UInt16?
    package let php: String?
    package let databaseVersion: String?
    package var hasDatabase: Bool { original.schema != nil }
    package struct Network: Sendable {
        package let url: String
        package let siteCount: Int
        package let subdomain: Bool
    }
    package let network: Network?

    init(_ site: Site, singleFile: Bool, port: UInt16?, databaseVersion: String? = nil, network: BackupMultisite? = nil) {
        original = .init(id: site.id, path: site.path, schema: site.database)
        name = site.name
        kind = site.kind
        php = site.php
        self.singleFile = singleFile
        self.port = port
        self.databaseVersion = databaseVersion
        self.network = network.map { Network(url: $0.networkURL, siteCount: $0.siteCount, subdomain: $0.mode == .subdomain) }
    }
}

// Retain only a proof of this write. The path or a matching site ID alone
// cannot authorize removal after a registration failure.
struct BackupImportWrite: Equatable {
    let identity: BackupFileIdentity
    let digest: String

    init(_ url: URL) throws {
        identity = try BackupFileIdentity(url)
        digest = try fileDigest(url).sha256
        guard try BackupFileIdentity(url) == identity else { throw CreationMismatch() }
    }

    static func matches(_ url: URL, _ expected: Self?) throws -> Bool {
        guard let expected else { return entryIsMissing(url) }
        return try Self(url) == expected
    }

    static func remove(_ url: URL, matching expected: Self?) throws {
        guard !entryIsMissing(url) else { return }
        guard let expected, try Self(url) == expected, unlink(url.path) == 0 else { throw CreationMismatch() }
    }
}

struct BackupFileIdentity: Codable, Equatable, Sendable {
    let realPath: String
    let stamp: BackupFileStamp
    let seconds: Int
    let nanoseconds: Int

    init(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw ImportReviewChanged() }
        stamp = try BackupFileStamp(file)
        realPath = canonical(file).path
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

extension VerifiedBackupFile {
    init(_ manifest: SiteBackupManifest, digest: String, file: URL, identity: BackupFileIdentity) {
        self.file = file
        self.identity = identity
        generation = manifest.generation
        site = manifest.siteID
        creationId = manifest.creationId
        createdAt = manifest.createdAt
        manifestSHA256 = digest
        let original = manifest.site(id: site, path: manifest.path, creation: creationId, schema: manifest.database?.schema)
        let port = URLComponents(string: manifest.originalURL)?.port.flatMap { UInt16(exactly: $0) }
        source = BackupSource(original, singleFile: manifest.members.first?.kind == .file, port: port,
                              databaseVersion: manifest.database?.version, network: manifest.multisite)
    }
}

package enum BackupImportConflict: String, Error, Sendable {
    case invalidName, unrecognized, invalidID, reservedID, invalidPath, singleFile, overlap, invalidSchema, schemaUsed
    case destination, parent, php, history, state, connection, networkURL
    case missingCLI, constants, rewrite, wordpressConfig, multisite, unregistered, sourceChanged, interrupted, resolution
    package enum Field: Sendable { case name, id, path, schema, destination, php, history, state, connection, multisiteURL, source }
    package var field: Field {
        switch self {
        case .invalidName: .name
        case .invalidID, .reservedID: .id
        case .invalidPath, .singleFile, .overlap: .path
        case .invalidSchema, .schemaUsed: .schema
        case .destination, .parent: .destination
        case .php: .php
        case .history: .history
        case .state: .state
        case .connection: .connection
        case .networkURL: .multisiteURL
        default: .source
        }
    }
    package var message: String { coreText(self == .resolution ? "resolution.pending" : "backupConflict." + rawValue) }
}

package enum BackupImportNotice: String, Sendable {
    case newSite, duplicate, temporary, phpConnection, wordpress, rewrite, subdomains
    package var message: String { coreText("backupNotice." + rawValue) }
}

package struct BackupImportPlan: Sendable {
    package let review: BackupImportReview
    package let registry: URL
    package let destination: URL
    package let url: String
    package let notices: [BackupImportNotice]
    package var source: BackupSource { review.file.source }
    package var target: BackupImportTarget { review.target }
}

package enum BackupImportDecision: Sendable {
    case ready(BackupImportPlan)
    case blocked([BackupImportConflict])
}

package struct BackupCreatedSite: Sendable {
    package let id: String
    package let creationId: UUID
    package let url: String
    package let notices: [BackupImportNotice]
}

struct ImportReviewChanged: Error {}

package struct BackupImportReview: Sendable {
    let file: VerifiedBackupFile
    let target: BackupImportTarget
    let session: BackupDuplicateSession?
    let settings: Settings
    let local: FolderIdentity
    let parent: FolderIdentity
    let registryDigest: String

    func check(_ stack: LocalStack, digest: String) throws {
        let folder = settings.htdocs.appending(path: target.path).deletingLastPathComponent()
        guard file.manifestSHA256 == digest, (try? BackupFileIdentity(file.file)) == file.identity,
              (try? stack.settings()) == settings, (try? FolderIdentity(stack.layout.root)) == local,
              (try? FolderIdentity(folder)) == parent, SiteBackupArchive.isCanonical(folder),
              (try? SiteRegistry.checked(settings).digest) == registryDigest
        else { throw ImportReviewChanged() }
        try file.pin?.check(stack, settings: settings)
        try session?.source.check(stack, settings: settings)
    }
}

// Confined to one locked plan or confirmation. CLI import never creates a transaction.
final class BackupImportTransaction {
    let review: BackupImportReview
    let run: BackupRun
    var notices: [BackupImportNotice]
    var conflicts: [BackupImportConflict] = []

    init(_ review: BackupImportReview, run: BackupRun) {
        self.review = review
        self.run = run
        notices = [review.session == nil ? .newSite : .duplicate]
        if review.file.source.network?.subdomain == true { notices.append(.subdomains) }
    }

    func block(_ issues: [BackupImportConflict], confirm: Bool) throws {
        if confirm { throw ImportReviewChanged() }
        conflicts = issues
    }
}

func importPathOverlaps(_ peer: Site, _ site: Site, settings: Settings) -> Bool {
    let path = site.path.lowercased(), other = peer.path.lowercased()
    return other == path || other.hasPrefix(path + "/") || path.hasPrefix(other + "/") ||
        BackupVault.overlaps(settings.htdocs.appending(path: peer.path), settings.htdocs.appending(path: site.path))
}

extension LocalStack {
    func requireImportVolume(_ destination: URL, switchingChildren: Bool = false) throws {
        let parent = switchingChildren ? destination : destination.deletingLastPathComponent()
        try requireRealDirectory(parent)
        var device = try FolderIdentity(layout.staging).device
        #if DEBUG
        if let importStagingDevice { device = importStagingDevice }
        #endif
        guard try device == FolderIdentity(parent).device else {
            throw backupError("volume", destination.path)
        }
    }

    func importConflicts(_ target: BackupImportTarget, source: BackupSource, settings: Settings,
                         registry: SiteRegistry, checkPHP: Bool = true, duplicating: Bool = false) throws -> [BackupImportConflict] {
        var issues: [BackupImportConflict] = []
        let site = Site(id: target.id, name: target.name ?? source.name, path: target.path, kind: source.kind,
                        database: target.schema, php: target.php ?? source.php)
        if site.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            (target.name?.rangeOfCharacter(from: .controlCharacters) != nil) { issues.append(.invalidName) }
        let validID = matches(site.id, #"^[a-z][a-z0-9_-]{0,31}\z"#)
        if !validID { issues.append(.invalidID) }
        else {
            do {
                try registry.requireUnusedID(site.id)
                try SiteRegistry.requireNoLegacyData(site.id, in: settings, layout: layout)
            } catch { issues.append(.reservedID) }
        }
        if source.hasDatabase != (site.database != nil) || site.database.map(validDatabase) == false {
            issues.append(.invalidSchema)
        } else if let schema = site.database, registry.sites.contains(where: { $0.database == schema }) {
            issues.append(.schemaUsed)
        }
        if site.folderPathComponents != nil {
            let schemas = Set([site.database].compactMap { $0 })
            switch registry.unsupportedRegistrationBlocker(for: site, schemas: schemas, duplicating: duplicating) {
            case .sharedDatabase?: if !issues.contains(.schemaUsed) { issues.append(.schemaUsed) }
            case .sharedFolder?: issues.append(.overlap)
            case nil: break
            default: issues.append(.unrecognized)
            }
        }
        if source.singleFile && (site.path.contains("/") || !site.path.hasSuffix(".php")) { issues.append(.singleFile) }
        if let network = source.network, network.url != "http://localhost:\(settings.sitePort)/\(site.path)/" {
            issues.append(.networkURL)
        }
        if site.folderPathComponents == nil { issues.append(.invalidPath) }
        else {
            let destination = settings.htdocs.appending(path: site.path)
            let parent = destination.deletingLastPathComponent()
            if registry.sites.contains(where: { importPathOverlaps($0, site, settings: settings) }) { issues.append(.overlap) }
            if !entryIsMissing(destination) { issues.append(.destination) }
            if (try? requireRealDirectory(parent)) == nil || !SiteBackupArchive.isCanonical(parent) { issues.append(.parent) }
        }
        if validID {
            if (try? requireNoResolution(site)) == nil { issues.append(.resolution) }
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            if !entryIsMissing(store.folder) { issues.append(.history) }
            if !entryIsMissing(store.stateFile) || (try? requireNoBackupRestore(site.id)) == nil { issues.append(.state) }
            let registrations = try databaseSaveRegistrations()
            let accountExists = try !entryIsMissing(layout.account) && decode(Accounts.self, from: layout.account).sites[site.id] != nil
            if !entryIsMissing(siteConfig(site.id, layout: layout)) ||
                registrations.values.contains(where: { $0.hasPrefix(site.id + ":") }) ||
                accountExists {
                issues.append(.connection)
            }
            if let schema = site.database, !issues.contains(.schemaUsed), validDatabase(schema),
               try registrations[schema] != nil || store.otherLocalSiteUses(schema) { issues.append(.schemaUsed) }
        }
        if checkPHP {
            if site.kind == .staticSite {
                if site.php != nil { issues.append(.php) }
            } else if site.php.flatMap({ installations(settings)[$0] }) == nil { issues.append(.php) }
        }
        return issues
    }

    func copyCandidate(for source: BackupSource, settings: Settings, registry: SiteRegistry,
                       duplicating: Bool = true, run: BackupRun? = nil) throws -> BackupImportTarget {
        run?.begin(.preflight, cancellable: true)
        try run?.checkCancellation()
        let required = [settings.htdocs, settings.dumps, layout.config, layout.state]
        let legacy = [settings.dumps.appending(path: ".redmine")] +
            ["redmine", "redmine-import", "redmine-unregistration"].map { layout.root.appending(path: $0) }
        for parent in required + legacy where required.contains(parent) || !entryIsMissing(parent) {
            let path = SiteBackupArchive.noFollowPath(parent)
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw BackupFailure.Kind.candidateParent }
            defer { close(fd) }
            guard access(path, R_OK | X_OK) == 0 else { throw BackupFailure.Kind.candidateParent }
        }
        for index in 1...256 {
            try run?.checkCancellation()
            let suffix = index == 1 ? "_copy" : "_copy\(index)"
            let id = String(source.original.id.prefix(32 - suffix.count)) + suffix
            let target = BackupImportTarget(id: id, path: id + (source.singleFile ? ".php" : ""),
                                            schema: source.hasDatabase ? "lw_" + id : nil)
            let conflicts = try importConflicts(target, source: source, settings: settings, registry: registry,
                                                checkPHP: false, duplicating: duplicating)
            if conflicts.contains(.unrecognized) || conflicts.allSatisfy({ $0 == .networkURL }) { return target }
        }
        throw BackupFailure.Kind.candidateLimit
    }

    func withImportLocks<T>(_ run: BackupRun, _ body: (Settings) throws -> T) throws -> T {
        run.begin(.locking)
        return try withDatabaseAdminLock(deadline: .now) {
            try locked(deadline: .now) {
                run.begin(.preflight)
                return try body(settings())
            }
        }
    }

    func reviewedImport(_ file: VerifiedBackupFile, target: BackupImportTarget, session: BackupDuplicateSession? = nil,
                        confirming expected: BackupImportReview? = nil, run: BackupRun) throws -> BackupImportDecision {
        try withImportLocks(run) { settings in
            func perform() throws -> BackupImportDecision {
                try expected?.check(self, digest: file.manifestSHA256)
                guard (try? BackupFileIdentity(file.file)) == file.identity else { throw ImportReviewChanged() }
                guard !BackupVault.overlapsLegacyStorage(file.file, layout: layout, settings: settings) else {
                    throw backupError("legacy-generation")
                }
                try session?.source.check(self, settings: settings)
                let registry = try SiteRegistry.checked(settings)
                let issues = try importConflicts(target, source: file.source, settings: settings, registry: registry,
                                                 duplicating: session != nil)
                if !issues.isEmpty {
                    if expected != nil { throw ImportReviewChanged() }
                    return .blocked(issues)
                }
                let destination = settings.htdocs.appending(path: target.path)
                let review = try expected ?? BackupImportReview(file: file, target: target, session: session, settings: settings,
                    local: FolderIdentity(layout.root), parent: FolderIdentity(destination.deletingLastPathComponent()),
                    registryDigest: registry.digest)
                try review.check(self, digest: file.manifestSHA256)
                let transaction = BackupImportTransaction(review, run: run)
                let result = try importFullBackup(file.file, settings: settings, id: target.id, path: target.path,
                                                  schema: target.schema, confirm: expected != nil, transaction: transaction)
                if !transaction.conflicts.isEmpty { return .blocked(transaction.conflicts) }
                guard let url = result.url, result.conflicts == nil else { throw ImportReviewChanged() }
                if expected == nil { try review.check(self, digest: file.manifestSHA256) }
                return .ready(BackupImportPlan(review: review, registry: settings.sites, destination: canonical(destination),
                                               url: url, notices: transaction.notices))
            }
            if let pin = file.pin {
                let identity = pin.receipt.vault
                let selected = BackupVaultSelection(location: identity.folder, allowShared: identity.shared, marker: identity.marker)
                try pin.check(self, settings: settings)
                return try withReadOnlyVault(selected, settings: settings) { vault in
                    try pin.check(vault)
                    return try perform()
                }
            }
            guard let session else { return try perform() }
            return try session.job.locked(self, settings: settings, run: run) { vault in
                try session.validate(in: vault)
                return try perform()
            }
        }
    }
}

extension LocalStack {
    // Static, advisory only. Never evaluate the application or return matched text.
    func phpNeedsReview(_ root: URL, schema: String?) -> Bool {
        func inspect(_ file: URL) -> Bool {
            guard let handle = try? SiteBackupArchive.input(file) else { return true }
            defer { try? handle.close() }
            let bytes: Data
            do { bytes = try handle.read(upToCount: 2_097_153) ?? Data() }
            catch { return true }
            guard bytes.count <= 2_097_152 else { return true }
            let text = String(decoding: bytes, as: UTF8.self).lowercased()
            if let schema, text.contains(schema) { return true }
            if matches(text, #"(?:db_|database_)(?:pass(?:word)?|user(?:name)?|name|host)|(?:mysql|pgsql):|(?:password|passwd|dbpass)\s*['"]?\s*=(?:>)?\s*['"]|db-[a-z][a-z0-9_-]*\.php"#) {
                return true
            }
            // A mention of the managed configuration does not establish
            // the origin of the arguments to a separate connection.
            return matches(text, #"\b(?:(?:mysqli?|pg)_(?:real_|p)?connect|new\s+\\?(?:mysqli|pdo)|(?:mysqli|pdo)::connect)\s*\("#)
        }
        if (try? FolderIdentity(root)) == nil { return inspect(root) }
        var failed = false
        guard let files = fs.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            failed = true
            return false
        }) else { return true }
        for case let file as URL in files {
            let name = file.lastPathComponent.lowercased()
            if (matches(name, #"\.(?:php[0-9]*|inc|phtml|ini|env|config|yml|yaml|json)\z"#) || name.hasPrefix(".env.")),
               inspect(file) { return true }
        }
        return failed
    }

    // A nil return means no rewrite. An unprovable move is a refusal, not a warning.
    func wordpressMove(_ original: Site, folder: URL, settings: Settings, destination: URL, path: String) throws -> Data? {
        guard let schema = original.database, let config = try? MAMPWordPressConfig(folder: folder, managedSchema: schema)
        else { throw BackupImportConflict.wordpressConfig }
        guard !config.site.multisite else { throw BackupImportConflict.multisite }
        guard let php = original.php.flatMap({ installations(settings)[$0]?.cli }),
              let cli = try? WordPressCLI(settings: settings, layout: layout, site: original, php: php),
              cli.hasWorkingVersion else { throw BackupImportConflict.missingCLI }
        guard let wp = try? backupWordPressConfiguration(original, folder: folder, settings: settings, placingAt: destination)
        else { throw BackupImportConflict.constants }
        let target = "http://localhost:\(settings.sitePort)/\(path)"
        for key in ["WP_HOME", "WP_SITEURL"] {
            if let value = wp.definitions[key], value != "'\(target)'", value != "\"\(target)\"" {
                throw BackupImportConflict.constants
            }
        }
        let file = folder.appending(path: ".htaccess")
        guard !entryIsMissing(file) else { return nil }
        guard let input = try? SiteBackupArchive.input(file) else { throw BackupImportConflict.rewrite }
        defer { try? input.close() }
        let data: Data
        do { data = try input.readToEnd() ?? Data() }
        catch { throw BackupImportConflict.rewrite }
        let bom = Data([0xef, 0xbb, 0xbf])
        let prefix = data.starts(with: bom) ? bom : Data()
        guard let text = String(data: data.dropFirst(prefix.count), encoding: .utf8) else { throw BackupImportConflict.rewrite }
        let from = "/\(original.path)/", to = "/\(path)/"
        guard from != to else { return nil }
        let conversion = rewriteMAMPRules(text, from: from, to: to)
        guard conversion.warnings.isEmpty else { throw BackupImportConflict.rewrite }
        // The converter only knows RewriteBase and RewriteRule within WordPress
        // blocks. Reject other absolute targets, conditions and continued rules.
        let old = NSRegularExpression.escapedPattern(for: String(from.dropLast()))
        for line in conversion.text.components(separatedBy: .newlines) {
            let rule = line.trimmingCharacters(in: .whitespaces)
            if rule.isEmpty || rule.hasPrefix("#") { continue }
            let check = rule.replacingOccurrences(of: to, with: "")
            if rule.hasSuffix("\\") || matches(check, #"(?i)(?:^|[\s"'])/(?!/)|https?://|\b(?:Redirect|RedirectMatch)\b"#) ||
                matches(check, "(?i)" + old + #"(?=[^A-Za-z0-9_.%~-]|$)"#) {
                throw BackupImportConflict.rewrite
            }
        }
        guard !conversion.changes.isEmpty else { return nil }
        return prefix + Data(conversion.text.utf8)
    }
}

extension BackupImportTransaction {
    static func stagedMembers(_ members: [BackupMember], at folder: URL, rewrite: Data?) throws -> [BackupMember] {
        guard let rewrite else { return members }
        var expected = members
        guard let index = members.firstIndex(where: { $0.path == "site/.htaccess" && $0.kind == .file }) else {
            throw ImportReviewChanged()
        }
        let entry = members[index]
        let file = folder.appending(path: ".htaccess")
        guard try fileDigest(file).sha256 == entry.sha256 else { throw ImportReviewChanged() }
        try rewrite.write(to: file, options: .atomic)
        guard chmod(file.path, 0o600 | entry.executeBits) == 0 else { throw backupError("permission") }
        expected[index] = BackupMember(path: entry.path, kind: .file, size: UInt64(rewrite.count),
                                       sha256: SiteBackupArchive.digest(rewrite), executeBits: entry.executeBits)
        guard try SiteBackupArchive.inventory(folder) == expected else { throw ImportReviewChanged() }
        return expected
    }
}
