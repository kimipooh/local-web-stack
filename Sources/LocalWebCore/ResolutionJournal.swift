import Darwin
import Foundation

package enum ResolutionChoice: String, Sendable, Codable {
    case archiveAndUseNew, deleteAndUseNew
}

package enum ResolutionPhase: String, Codable, CaseIterable, Sendable {
    case reviewed, archiving, archived, detaching, detached, restoring, restored, starting, started, removingCopy, complete
}

package enum ResolutionAction: String, Sendable, CaseIterable {
    case review, retry, closeRecord, restoreAndStart, confirmChangedHead, start, keepCopyAndClose, inspect
    package var label: String { coreText("resolution.action." + rawValue) }
}

package enum ResolutionFailureKind: String, Error, Codable, CaseIterable, Sendable {
    case busy, ineligible, reviewChanged, invalidHead, spaceUnknown, insufficientSpace, permissions
    case services, journal, archive, verification, detach, restore, start, removeCopy, interrupted
    case missingArchiveMembers
    package var message: String { coreText("resolution.failure." + rawValue) }
}

package struct ResolutionHead: Equatable, Codable, Sendable {
    package let id: String
    package let manifestSHA256: String
    package let manifestSize: UInt64
    package let dumpSHA256: String
    package let dumpSize: UInt64

    init(_ facts: RecreationToken.Facts) {
        id = facts.headID
        manifestSHA256 = facts.manifestSHA256
        manifestSize = facts.manifestSize
        dumpSHA256 = facts.dumpSHA256
        dumpSize = facts.dumpSize
    }

    init(_ store: GenerationStore) throws {
        let history = try store.scan()
        guard history.recreationBlockers.isEmpty, let id = history.heads.first,
              let head = history.records[id], head.creationId == store.site.creationId, head.product == "MariaDB"
        else { throw ResolutionFailureKind.invalidHead }
        let file = store.folder.appending(path: "\(id).json")
        let data = try SiteBackupArchive.input(file).readToEnd() ?? Data()
        try requireUniqueJSONKeys(data)
        guard try JSONDecoder().decode(Generation.self, from: data) == head else { throw ResolutionFailureKind.invalidHead }
        self.id = id
        manifestSHA256 = SiteBackupArchive.digest(data)
        manifestSize = UInt64(data.count)
        dumpSHA256 = head.sha256
        dumpSize = head.size
    }

    func matches(_ generation: Generation) -> Bool {
        generation.id == id && generation.size == dumpSize && generation.sha256 == dumpSHA256
    }
}

// Only validated identifiers, digests, directory identities and typed facts go on disk.
// In particular, never encode the review, its registration, credentials or a URL.
package struct ResolutionJournal: Codable, Equatable, Sendable {
    let formatVersion: Int
    package let operationID: UUID
    package let siteID: String
    package let choice: ResolutionChoice
    package let oldCreationID: UUID
    package let newCreationID: UUID
    package let oldSchema: String
    package let newSchema: String
    var registrySHA256: String
    let rowSHA256: String
    let sharedRoot: FolderIdentity
    let localRoot: FolderIdentity
    let stateHash: String
    let connectionHash: String
    let pendingID: UUID?
    let pendingName: String?
    let pendingHash: String?
    var archiveMembers: [LocalArchiveManifest.Member]?
    package var head: ResolutionHead
    package let archiveID: UUID
    var archiveFolder: FolderIdentity?
    var archiveSQLHash: String?
    var accountDigest: String?
    var preparedConnectionHash: String?
    package var phase: ResolutionPhase = .reviewed
    package var failedPhase: ResolutionPhase?
    package var failure: ResolutionFailureKind?
    package var oldDBPresent: Bool?
    package var newDBRestored = false
    package var started = false

    init(_ facts: RecreationToken.Facts, choice: ResolutionChoice, layout: Layout) throws {
        guard let schema = facts.plan.database, let destination = facts.target.database,
              let state = facts.plan.stateHash, let connection = facts.plan.connectionHash else {
            throw ResolutionFailureKind.ineligible
        }
        formatVersion = 1
        operationID = UUID()
        siteID = facts.target.id
        self.choice = choice
        oldCreationID = facts.localCreationID
        newCreationID = facts.sharedCreationID
        oldSchema = schema
        newSchema = destination
        registrySHA256 = facts.registrySHA256
        rowSHA256 = facts.rowSHA256
        sharedRoot = facts.target.root
        localRoot = try FolderIdentity(layout.root)
        stateHash = state
        connectionHash = connection
        let local = try decode(GenerationStore.Ownership.self, from: layout.state.appending(path: "\(siteID).json"))
        pendingID = local.pending.flatMap { UUID(uuidString: $0.id) }
        pendingName = local.pending.map { "\($0.id).sql.gz" }
        pendingHash = facts.plan.pendingHash
        head = ResolutionHead(facts)
        archiveID = UUID()
    }

    var name: String { ".site-resolution-\(operationID).json" }
    var archiveName: String { "detached-\(siteID)-\(archiveID)" }
    func file(_ layout: Layout) -> URL { layout.state.appending(path: name) }

    func conflicts(_ id: String, _ schema: String?) -> Bool {
        siteID == id || schema == oldSchema || schema == newSchema
    }

    static func read(_ file: URL, layout: Layout) throws -> Self {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_nlink == 1, info.st_size < 65_536 else {
            throw ResolutionFailureKind.journal
        }
        let record = try decodeUniqueRecord(Self.self, from: file)
        let digests = [record.registrySHA256, record.rowSHA256, record.stateHash, record.connectionHash,
                       record.head.manifestSHA256, record.head.dumpSHA256, record.archiveSQLHash,
                       record.accountDigest, record.preparedConnectionHash, record.pendingHash]
        guard record.formatVersion == 1, record.name == file.lastPathComponent,
              record.localRoot == (try FolderIdentity(layout.root)),
              matches(record.siteID, #"^[a-z][a-z0-9_-]{0,31}\z"#),
              matches(record.head.id, #"^[A-Za-z0-9][A-Za-z0-9_-]{0,79}\z"#),
              digests.compactMap({ $0 }).allSatisfy({ matches($0, #"^[0-9a-f]{64}\z"#) }),
              validDatabase(record.oldSchema), validDatabase(record.newSchema),
              record.oldCreationID != record.newCreationID, record.head.dumpSize > 0, record.head.manifestSize > 0
        else { throw ResolutionFailureKind.journal }
        if let name = record.pendingName {
            guard let id = record.pendingID, record.pendingHash != nil, name.hasSuffix(".sql.gz"),
                  name.utf8.count == 43, UUID(uuidString: String(name.dropLast(7))) == id else {
                throw ResolutionFailureKind.journal
            }
        }
        return record
    }

    func owns(_ tx: RestoreTransaction) -> Bool {
        phase == .restoring && tx.resolutionID == operationID && tx.site == siteID &&
            tx.state.creationId == newCreationID && tx.state.database == newSchema && tx.state.generation == head.id &&
            (tx.inheritedJournals ?? []).isEmpty && (tx.inheritedOriginalJournals ?? []).isEmpty
    }

    func save(_ layout: Layout, replacing previous: Self?) throws {
        let url = file(layout)
        if let previous {
            guard try Self.read(url, layout: layout) == previous else { throw ResolutionFailureKind.journal }
            try writePrivateFile(JSONEncoder().encode(self), to: url)
        } else {
            let temp = layout.state.appending(path: ".intent-\(UUID())")
            try writePrivateFile(JSONEncoder().encode(self), to: temp)
            guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                unlink(temp.path)
                throw ResolutionFailureKind.journal
            }
        }
        try syncResolutionFile(url)
        try syncResolutionFile(layout.state)
        guard try Self.read(url, layout: layout) == self else { throw ResolutionFailureKind.journal }
    }

    func remove(_ layout: Layout) throws {
        guard try Self.read(file(layout), layout: layout) == self, unlink(file(layout).path) == 0 else {
            throw ResolutionFailureKind.journal
        }
        try syncResolutionFile(layout.state)
    }

    // A failed B retirement can already have renamed the directory. Never
    // follow an arbitrary path from the record, or report a replacement's SQL.
    func sqlLocation(_ layout: Layout) -> URL? {
        guard let archiveFolder else { return nil }
        for leaf in [archiveName, ".retiring-\(archiveID)"] {
            let folder = layout.backups.appending(path: leaf)
            let sql = folder.appending(path: "database.sql")
            if (try? FolderIdentity(folder)) == archiveFolder,
               (try? requirePrivateFile(sql, mode: 0o600, type: S_IFREG)) != nil { return sql }
        }
        return nil
    }

    func verifySQL(_ sql: URL?) -> Bool? {
        guard let sql else { return nil }
        guard let archiveSQLHash, let member = archiveMembers?.first(where: { $0.role == .database }),
              member.name == "database.sql", member.sha256 == archiveSQLHash,
              let digest = try? fileDigest(sql) else { return false }
        return digest.size == member.bytes && digest.sha256 == archiveSQLHash && (try? checkDumpTrailer(sql)) != nil
    }

    func store(_ stack: LocalStack) throws -> GenerationStore {
        let settings = try stack.settings()
        guard try FolderIdentity(settings.sharedRoot) == sharedRoot else { throw ResolutionFailureKind.reviewChanged }
        let data = try SiteBackupArchive.input(settings.sites).readToEnd() ?? Data()
        guard SiteBackupArchive.digest(data) == registrySHA256,
              (try? requireUniqueJSONKeys(data)) != nil,
              let registry = try? SiteRegistry(settings, snapshot: data),
              let index = registry.sites.firstIndex(where: { $0.id == siteID }),
              registry.unsupportedRegistrationBlocker(for: registry.sites[index], schemas: [oldSchema, newSchema]) == nil,
              try SiteBackupArchive.digest(registry.registration(at: index)) == rowSHA256,
              registry.sites[index].creationId == newCreationID, registry.sites[index].database == newSchema,
              !registry.sites[index].isLegacyCreation,
              !registry.sites.contains(where: { $0.id != siteID && conflicts($0.id, $0.database) })
        else { throw ResolutionFailureKind.reviewChanged }
        return GenerationStore(site: registry.sites[index], settings: settings, layout: stack.layout)
    }

    var nextAction: ResolutionAction {
        switch phase {
        case .reviewed, .archiving, .archived: return oldDBPresent == true ? .closeRecord : .inspect
        case .detaching: return oldDBPresent == true ? .closeRecord : .restoreAndStart
        case .detached, .restoring: return .restoreAndStart
        case .restored, .starting: return .start
        case .started, .removingCopy, .complete: return choice == .deleteAndUseNew ? .keepCopyAndClose : .closeRecord
        }
    }
}

func syncResolutionFile(_ url: URL) throws {
    let fd = open(SiteBackupArchive.noFollowPath(url), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw ResolutionFailureKind.journal }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw ResolutionFailureKind.journal }
}

package struct UnresolvedResolution: Sendable {
    package let record: ResolutionJournal
    package let archiveSQL: URL?
    package let nextAction: ResolutionAction
    package let currentHead: ResolutionHead?
    package let reviewedRegistry: String?
    package var registrationChanged: Bool { reviewedRegistry.map { $0 != record.registrySHA256 } ?? false }
    package let sqlVerified: Bool?
    package let inspectionReason: ResolutionFailureKind?
}

extension LocalStack {
    func resolutionRecords() throws -> [ResolutionJournal] {
        if entryIsMissing(layout.state) { return [] }
        try requireRealDirectory(layout.state)
        let names = try fs.contentsOfDirectory(atPath: layout.state.path).filter { $0.hasPrefix(".site-resolution-") }
        if names.isEmpty { return [] }
        try requirePrivateFile(layout.state, mode: 0o700, type: S_IFDIR)
        var records = [ResolutionJournal]()
        for name in names.sorted() {
            let record = try ResolutionJournal.read(layout.state.appending(path: name), layout: layout)
            guard !records.contains(where: { $0.conflicts(record.siteID, record.oldSchema) ||
                $0.conflicts(record.siteID, record.newSchema) || $0.archiveID == record.archiveID })
            else { throw ResolutionFailureKind.journal }
            records.append(record)
        }
        return records
    }

    func resolutionBlocks(_ site: Site, records: [ResolutionJournal]) -> Bool {
        guard !records.isEmpty else { return false }
        let state = layout.state.appending(path: "\(site.id).json")
        let local = try? decode(GenerationStore.Ownership.self, from: state)
        let connection = try? GenerationStore.connectionDatabase(siteConfig(site.id, layout: layout))
        return records.contains { record in
            [site.database, local?.database, local?.pending?.database, connection].contains { record.conflicts(site.id, $0) }
        }
    }

    func requireNoResolution(_ site: Site, allowing owner: ResolutionJournal? = nil) throws {
        guard let records = try? resolutionRecords(),
              owner.map(records.contains) ?? true,
              !resolutionBlocks(site, records: records.filter { $0 != owner || site.id != owner?.siteID })
        else { throw LocalWebError(StoredMessage("resolution.pending")) }
    }

    func requireNoResolutions() throws {
        guard (try? resolutionRecords().isEmpty) == true else { throw LocalWebError(StoredMessage("resolution.pending")) }
    }

    func resolutionStatus(_ record: ResolutionJournal) -> UnresolvedResolution {
        var action = record.nextAction
        var head: ResolutionHead?
        var registry: String?
        var reason: ResolutionFailureKind?
        if action == .restoreAndStart || action == .start || record.phase == .detaching {
            do {
                // Only this fresh review may use a new whole-file digest. The target
                // row, roots, owners and both schema reservations remain immutable.
                var reviewed = record
                reviewed.registrySHA256 = try fileDigest(settings().sites).sha256
                let store = try reviewed.store(self)
                guard try !store.otherLocalSiteUses(record.oldSchema), try !store.otherLocalSiteUses(record.newSchema)
                else { throw ResolutionFailureKind.reviewChanged }
                try checkResolutionJournals(record, store: store, allowOwnRestore: true)
                if reviewed.registrySHA256 != record.registrySHA256 || record.phase == .detaching {
                    _ = try resolutionArchive(record)
                }
                head = try ResolutionHead(store)
                registry = reviewed.registrySHA256
                if head != record.head {
                    if action == .restoreAndStart { action = .confirmChangedHead }
                    else if record.newDBRestored && !record.started { action = .closeRecord }
                    else if action != .closeRecord { throw ResolutionFailureKind.reviewChanged }
                }
            } catch {
                action = .inspect
                reason = error as? ResolutionFailureKind ?? .reviewChanged
            }
        }
        let sql = record.sqlLocation(layout)
        let verified = record.verifySQL(sql)
        if [.detaching, .detached, .restoring, .restored, .starting].contains(record.phase),
           verified != true || record.archiveMembers == nil {
            action = .inspect
            reason = .verification
        }
        if record.archiveSQLHash != nil && record.archiveMembers == nil {
            action = .inspect
            reason = .missingArchiveMembers
        } else if action == .keepCopyAndClose, (try? checkInterruptedCopy(record)) == nil {
            action = .inspect
            reason = .verification
        }
        return UnresolvedResolution(record: record, archiveSQL: sql, nextAction: action, currentHead: head,
                                    reviewedRegistry: registry, sqlVerified: verified, inspectionReason: reason)
    }

    func checkResolutionJournals(_ record: ResolutionJournal, store: GenerationStore, allowOwnRestore: Bool = false) throws {
        let journals = try StartJournals(self, allowing: record)
        var reasons = journals.blockers(for: store.site, local: record.oldSchema, reviewing: true)
        if allowOwnRestore, journals.restores.problemMessages.isEmpty, journals.restores.entries.count == 1,
           let entry = journals.restores.entries.first, record.owns(entry.record) {
            reasons.removeAll { $0 == .interruptedRestore }
        }
        if let reason = reasons.first { throw reason }
    }

    package func unresolvedResolutions() throws -> [UnresolvedResolution] {
        try withLocalLock(at: layout.root.appending(path: ".lock"), deadline: .now, existingOnly: true) {
            try resolutionRecords().map(resolutionStatus)
        }
    }
}
