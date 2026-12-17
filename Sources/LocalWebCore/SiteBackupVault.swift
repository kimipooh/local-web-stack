import Darwin
import Foundation

struct BackupFileStamp: Codable, Equatable {
    let inode: UInt64
    let size: Int64
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw backupError("invalid") }
        inode = info.st_ino
        size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

public struct SiteBackupRecord: Codable {
    public let generation: UUID
    public let site: String
    public let creationId: UUID?
    public let createdAt: String
    public let purpose: String
    public let manifestSHA256: String
    public var verification: String
    public var pinned: Bool
    var checkedFile: BackupFileStamp? = nil
}

struct BackupVault {
    let folder: URL
    let marker: UUID
    let shared: Bool
    #if DEBUG
    var beforeGenerationRetirement: (() throws -> Void)?
    var afterGenerationRetirement: ((URL) throws -> Void)?
    #endif

    static func overlaps(_ a: URL, _ b: URL) -> Bool {
        mampFoldersOverlap(canonical(a), canonical(b))
    }

    static func overlapsLegacyStorage(_ url: URL, layout: Layout, settings: Settings) -> Bool {
        let locations = [layout.root.appending(path: "redmine"), layout.backups.appending(path: "redmine"),
                         layout.root.appending(path: "redmine-unregistration"), layout.root.appending(path: "redmine-import"),
                         settings.dumps.appending(path: ".redmine")]
        func comparisonPath(_ location: URL) -> String {
            SiteBackupArchive.noFollowPath(location.path.precomposedStringWithCanonicalMapping.lowercased())
        }
        let path = comparisonPath(url)
        return locations.contains { location in
            let other = comparisonPath(location)
            return path == other || path.hasPrefix(other + "/") || other.hasPrefix(path + "/")
        }
    }

    enum Mode { case automatic, openExisting, createNew }
    var identity: BackupVaultIdentity {
        .init(folder: URL(fileURLWithPath: folder.path, isDirectory: true), marker: marker, shared: shared)
    }

    static func destination(stack: LocalStack, settings: Settings, location: URL?, allowShared: Bool) throws -> (URL, Bool) {
        let root = stack.layout
        let url = (location ?? root.backups.appending(path: "full")).standardizedFileURL
        guard !Self.overlapsLegacyStorage(url, layout: root, settings: settings) else { throw backupError("vault", url.path) }
        let actual = canonical(url)
        let protected = [settings.htdocs, settings.dumps, settings.sites, settings.sharedRoot.appending(path: "config"),
                         root.data, root.config, root.run, root.logs, root.state, root.staging]
        let inShared = Self.overlaps(actual, settings.sharedRoot)
        let path = SiteBackupArchive.noFollowPath(actual)
        let sharedRoot = SiteBackupArchive.noFollowPath(settings.sharedRoot)
        guard SiteBackupArchive.noFollowPath(url) == path, path != "/", path != sharedRoot,
              !Self.overlaps(actual, root.root) ||
                  SiteBackupArchive.noFollowPath(actual.deletingLastPathComponent()) == SiteBackupArchive.noFollowPath(root.backups),
              !inShared || allowShared && path.hasPrefix(sharedRoot + "/"),
              !protected.contains(where: { Self.overlaps(actual, $0) }) else { throw backupError("vault", url.path) }
        if !allowShared { try checkLocalEnvironmentPath(actual) }
        return (actual, inShared || (try? checkLocalEnvironmentPath(actual)) == nil)
    }

    init(stack: LocalStack, settings: Settings, location: URL?, allowShared: Bool, mode: Mode = .automatic) throws {
        let (actual, shared) = try Self.destination(stack: stack, settings: settings, location: location, allowShared: allowShared)
        if entryIsMissing(actual) {
            guard mode != .openExisting, mkdir(actual.path, 0o700) == 0 else { throw backupError("vault", actual.path) }
        }
        try requirePrivateFile(actual, mode: 0o700, type: S_IFDIR)
        let identity = actual.appending(path: ".localweb-vault")
        if entryIsMissing(identity) {
            guard mode != .openExisting, try fs.contentsOfDirectory(atPath: actual.path).isEmpty else { throw backupError("vault", actual.path) }
            let handle = try SiteBackupArchive.output(identity)
            defer { try? handle.close() }
            try handle.write(contentsOf: backupJSON(UUID()))
        } else if mode == .createNew { throw backupError("vault", actual.path) }
        try requirePrivateFile(identity, mode: 0o600, type: S_IFREG)
        marker = try decode(UUID.self, from: identity)
        folder = actual
        self.shared = shared
    }

    func recheck(_ expected: UUID?) throws {
        try requirePrivateFile(folder, mode: 0o700, type: S_IFDIR)
        let file = folder.appending(path: ".localweb-vault")
        try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
        guard SiteBackupArchive.isCanonical(folder), expected == nil || expected == marker,
              try decode(UUID.self, from: file) == marker else { throw backupError("identity") }
    }

    func generation(_ id: UUID) -> URL { folder.appending(path: id.uuidString) }
    func archive(_ id: UUID) -> URL { generation(id).appending(path: "generation.lws") }
    func receipt(_ id: UUID) -> URL { generation(id).appending(path: "receipt.json") }

    struct Reservation: Codable, Equatable {
        let vault: UUID
        let directory: FolderIdentity
        var purpose: String? = nil
    }

    private func checkReservation(_ directory: URL, interrupted: Bool) throws {
        try requirePrivateFile(directory, mode: 0o700, type: S_IFDIR)
        let mark = try decodeUniqueRecord(Reservation.self, from: directory.appending(path: ".reservation"))
        // Published 1.1.0 generations predate purpose. Only an explicit operation
        // on a complete, identified generation may use such a reservation.
        // Sync creates a new directory on each Mac. Only complete generations
        // in a shared vault may outlive the publishing directory's identity.
        guard mark.vault == marker, mark.purpose == "site-capture" || (!interrupted && mark.purpose == nil)
        else { throw backupError("invalid") }
        if interrupted || !shared {
            guard mark.directory == (try FolderIdentity(directory)) else { throw backupError("invalid") }
        }
    }

    private func matches(_ row: SiteBackupRecord, _ id: UUID, _ manifest: SiteBackupManifest, _ digest: String) -> Bool {
        row.generation == id && manifest.generation == id && row.site == manifest.siteID &&
            row.creationId == manifest.creationId && row.manifestSHA256 == digest &&
            row.purpose == manifest.purpose && row.createdAt == manifest.createdAt
    }

    private func reclaimable(_ work: URL, id: UUID) throws -> Bool {
        try checkReservation(work, interrupted: true)
        let names = Set(try fs.contentsOfDirectory(atPath: work.path))
        if names == [".reservation"] { return true }
        guard names.isSubset(of: [".reservation", "generation.lws", "receipt.json"]) else { return false }
        let payload = work.appending(path: "generation.lws")
        try requirePrivateFile(payload, mode: 0o600, type: S_IFREG)
        let (manifest, digest) = try SiteBackupArchive.read(payload)
        guard manifest.generation == id else { return false }
        if names.contains("receipt.json") {
            let row = try decodeUniqueRecord(SiteBackupRecord.self, from: work.appending(path: "receipt.json"))
            return matches(row, id, manifest, digest)
        }
        return true
    }

    func cleanReservations() throws {
        for name in try fs.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(".capture-") {
            guard let id = UUID(uuidString: String(name.dropFirst(9))) else { continue }
            let work = folder.appending(path: name)
            guard (try? reclaimable(work, id: id)) == true else { continue }
            try fs.removeItem(at: work)
        }
    }

    func publish(_ manifest: SiteBackupManifest, source: URL, sql: URL?, checkingIn candidate: URL? = nil,
                 run: BackupRun? = nil, beforePublish: (SiteBackupRecord) throws -> Void = { _ in },
                 checkSource: () throws -> Void = {}) throws -> SiteBackupRecord {
        let id = manifest.generation
        let work = folder.appending(path: ".capture-" + id.uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw backupError("vault", work.path) }
        let record: SiteBackupRecord
        var original: FolderIdentity?
        do {
            let reservation = Reservation(vault: marker, directory: try FolderIdentity(work), purpose: "site-capture")
            original = reservation.directory
            try writePrivateFile(backupJSON(reservation), to: work.appending(path: ".reservation"))
            let payload = work.appending(path: "generation.lws")
            try SiteBackupArchive.write(manifest, source: source, sql: sql, to: payload, run: run)
            let stamp = try BackupFileStamp(payload)
            let (copy, digest) = try SiteBackupArchive.read(payload, into: candidate, run: run)
            guard copy.generation == id, try SiteBackupArchive.inventory(source, run: run) == manifest.members.filter({ $0.path != "database.sql" })
            else { throw backupError("changed", manifest.siteID) }
            run?.begin(.publishing)
            try checkReservation(work, interrupted: true)
            guard try FolderIdentity(work) == reservation.directory, try BackupFileStamp(payload) == stamp,
                  try Set(fs.contentsOfDirectory(atPath: work.path)) == [".reservation", "generation.lws"]
            else { throw CreationMismatch() }
            record = SiteBackupRecord(generation: id, site: manifest.siteID, creationId: manifest.creationId,
                                          createdAt: manifest.createdAt, purpose: manifest.purpose, manifestSHA256: digest,
                                          verification: "verified", pinned: manifest.purpose == "pre-delete", checkedFile: stamp)
            try writePrivateFile(backupJSON(record), to: work.appending(path: "receipt.json"))
            try checkSource()
            try beforePublish(record)
            guard try FolderIdentity(work) == reservation.directory,
                  try Set(fs.contentsOfDirectory(atPath: work.path)) == [".reservation", "generation.lws", "receipt.json"]
            else { throw CreationMismatch() }
            guard renamex_np(work.path, generation(id).path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("destination", id.uuidString) }
        } catch {
            run?.remember(error)
            try rethrowAfterCleanup(error) {
                do {
                    guard try FolderIdentity(work) == original, try reclaimable(work, id: id),
                          try FolderIdentity(work) == original else { throw CreationMismatch() }
                    try fs.removeItem(at: work)
                } catch {
                    run?.cleanup.keep(work, error)
                    throw error
                }
            }
        }
        // The old name is no longer ours after the exclusive rename.
        run?.published(record, in: self)
        return record
    }

    // Raw receipt, including for unsupported generations. Never use its stored
    // verification as a current result without checking the archive.
    func record(_ id: UUID) throws -> SiteBackupRecord {
        try requirePrivateFile(generation(id), mode: 0o700, type: S_IFDIR)
        let row = try decodeUniqueRecord(SiteBackupRecord.self, from: receipt(id))
        guard row.generation == id else { throw backupError("invalid") }
        return row
    }

    func currentVerification(_ stored: SiteBackupRecord) -> SiteBackupRecord {
        var row = stored
        if row.verification == "verified",
           row.checkedFile == nil || (try? BackupFileStamp(archive(row.generation))) != row.checkedFile {
            row.verification = "unverified"
        }
        return row
    }

    private func validatedRecord(_ id: UUID, at location: URL? = nil, manifest: SiteBackupManifest, digest: String) throws -> SiteBackupRecord {
        let directory = location ?? generation(id)
        do {
            try checkReservation(directory, interrupted: false)
            try requirePrivateFile(directory.appending(path: "generation.lws"), mode: 0o600, type: S_IFREG)
            let expected: Set<String> = [".reservation", "receipt.json", "generation.lws"]
            let row = try decodeUniqueRecord(SiteBackupRecord.self, from: directory.appending(path: "receipt.json"))
            guard Set(try fs.contentsOfDirectory(atPath: directory.path)) == expected,
                  matches(row, id, manifest, digest) else { throw backupError("invalid") }
            return row
        } catch { throw backupError("invalid") }
    }

    @discardableResult
    func requireSupported(_ id: UUID) throws -> SiteBackupRecord {
        currentVerification(try supportedReceipt(id))
    }

    private func supportedReceipt(_ id: UUID) throws -> SiteBackupRecord {
        var info = stat()
        if lstat(generation(id).path, &info) == -1, errno == ENOENT {
            throw backupError("generation-missing")
        }
        guard let header = try? SiteBackupArchive.supportedManifest(archive(id)) else { throw backupError("legacy-generation") }
        return try validatedRecord(id, manifest: header.manifest, digest: header.digest)
    }

    func list(run: BackupRun? = nil) throws -> [SiteBackupRecord] {
        let ids = try fs.contentsOfDirectory(atPath: folder.path).compactMap { name -> UUID? in
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            return id
        }
        run?.begin(.listing, count: 0, totalCount: ids.count)
        return ids.map { id -> SiteBackupRecord in
            defer { run?.advance(count: 1) }
            let header = try? SiteBackupArchive.supportedManifest(archive(id))
            guard let header, let row = try? validatedRecord(id, manifest: header.manifest, digest: header.digest) else {
                var fallback = (try? record(id)) ?? SiteBackupRecord(generation: id, site: header?.manifest.siteID ?? "", creationId: nil,
                    createdAt: "", purpose: "", manifestSHA256: "", verification: "suspect", pinned: true)
                fallback.verification = header == nil ? "unsupported" : "suspect"
                return fallback
            }
            run?.siteNames[id] = header.manifest.name
            if let run, let port = URLComponents(string: header.manifest.originalURL)?.port.flatMap({ UInt16(exactly: $0) }) {
                let source = header.manifest
                let expected = "http://localhost:\(port)/\(source.path)" + (source.members.first?.kind == .file ? "" : "/")
                if source.originalURL == expected, source.site(id: source.siteID, path: source.path,
                    creation: source.creationId, schema: source.database?.schema).folderPathComponents != nil {
                    run.originalURLs[id] = expected
                }
            }
            return currentVerification(row)
        }.sorted { ($0.createdAt, $0.generation.uuidString) > ($1.createdAt, $1.generation.uuidString) }
    }

    func read(_ id: UUID, into work: URL? = nil, run: BackupRun? = nil, readOnly: Bool = false) throws -> SiteBackupManifest {
        let originalStamp = try BackupFileStamp(archive(id))
        var row = try supportedReceipt(id)
        let receiptStamp = try BackupFileStamp(receipt(id))
        let manifest: SiteBackupManifest
        let hash: String
        do {
            (manifest, hash) = try SiteBackupArchive.read(archive(id), into: work, run: run)
        } catch {
            guard !readOnly, (error as? LocalWebError)?.message == backupError("invalid").message else { throw error }
            // Only damage to an identified generation can change its diagnosis.
            guard try BackupFileStamp(archive(id)) == originalStamp,
                  try BackupFileStamp(receipt(id)) == receiptStamp,
                  try requireSupported(id).manifestSHA256 == row.manifestSHA256 else { throw error }
            row.verification = "suspect"
            try writePrivateFile(backupJSON(row), to: receipt(id))
            throw error
        }
        guard matches(row, id, manifest, hash), try BackupFileStamp(archive(id)) == originalStamp,
              try BackupFileStamp(receipt(id)) == receiptStamp else { throw backupError("changed", row.site) }
        if !readOnly && (row.verification != "verified" || originalStamp != row.checkedFile) {
            row.checkedFile = originalStamp
            row.verification = "verified"
            try writePrivateFile(backupJSON(row), to: receipt(id))
        }
        return manifest
    }

    func frozen(_ row: SiteBackupRecord) -> URL {
        folder.appending(path: ".freeze-" + SiteBackupArchive.digest(Data((row.site + ":" + (row.creationId?.uuidString ?? "")).utf8)))
    }

    private func freezeStatus(_ row: SiteBackupRecord) throws -> BackupRow.Freeze {
        let file = frozen(row)
        if entryIsMissing(file) { return .unfrozen }
        guard (try? requirePrivateFile(file, mode: 0o600, type: S_IFREG)) != nil,
              let target = try? decode(UUID.self, from: file) else {
            throw LocalWebError(StoredMessage("backupFailure.freezeUnavailable"))
        }
        guard let owner = try? requireSupported(target),
              owner.site == row.site, owner.creationId == row.creationId else {
            throw LocalWebError(.localized("siteBackup.freeze-unavailable",
                [.text(target.uuidString), StoredMessage("backupFailure.freezeUnavailable")]))
        }
        return .frozen(target)
    }

    func summary(_ stored: SiteBackupRecord) -> BackupRow {
        let row = currentVerification(stored)
        let state = BackupRow.Verification(rawValue: row.verification) ?? .suspect
        let known = state == .verified || state == .unverified
        var freeze = BackupRow.Freeze.unknown
        var guidance: String?
        if known {
            do { freeze = try freezeStatus(row) }
            catch { guidance = BackupFailure.safeMessage(error)?.display }
        }
        return BackupRow(receipt: BackupReceipt(row, in: self), createdAt: row.createdAt, purpose: row.purpose,
                         size: try? BackupFileStamp(archive(row.generation)).size, verification: state,
                         pinned: known ? row.pinned : nil, freeze: freeze, freezeGuidance: guidance)
    }

    private func delete(_ id: UUID, run: BackupRun?) throws -> SiteBackupRecord {
        let original = generation(id)
        let identity = try FolderIdentity(original)
        let row = try requireSupported(id)
        guard !row.pinned, entryIsMissing(frozen(row)) else { throw backupError("protected", row.site) }
        let reservation = try Data(contentsOf: original.appending(path: ".reservation"))
        let retired = folder.appending(path: ".deleting-" + UUID().uuidString)
        guard try SiteBackupArchive.read(archive(id), run: run).1 == row.manifestSHA256 else { throw backupError("invalid") }
        #if DEBUG
        try beforeGenerationRetirement?()
        #endif
        run?.begin(.deleting)
        guard renamex_np(original.path, retired.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("invalid") }
        do {
            #if DEBUG
            try afterGenerationRetirement?(retired)
            #endif
            // Anchor removal to this directory even if sync replaces its name again.
            let fd = open(retired.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw backupError("invalid") }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode,
                  try FolderIdentity(retired) == identity else { throw backupError("invalid") }
            let payload = retired.appending(path: "generation.lws")
            let stamp = try BackupFileStamp(payload)
            let (manifest, digest) = try SiteBackupArchive.read(payload, run: run)
            run?.begin(.deleting)
            let current = try validatedRecord(id, at: retired, manifest: manifest, digest: digest)
            guard digest == row.manifestSHA256, try BackupFileStamp(payload) == stamp,
                  try Data(contentsOf: retired.appending(path: ".reservation")) == reservation,
                  try FolderIdentity(retired) == identity else { throw backupError("invalid") }
            guard !current.pinned, entryIsMissing(frozen(current)) else { throw backupError("protected", current.site) }
            for name in ["generation.lws", "receipt.json", ".reservation"] {
                guard unlinkat(fd, name, 0) == 0 else { throw backupError("invalid") }
            }
            guard try FolderIdentity(retired) == identity, rmdir(retired.path) == 0 else { throw backupError("invalid") }
        } catch {
            guard renamex_np(retired.path, original.path, UInt32(RENAME_EXCL)) == 0 else {
                run?.cleanup.retained = retired
                throw backupError("delete-retained", retired.path)
            }
            throw error
        }
        return currentVerification(row)
    }

    func change(_ id: UUID, action: String, run: BackupRun? = nil) throws -> SiteBackupRecord {
        if action == "delete" { return try delete(id, run: run) }
        // Alter only the requested protection bit. The displayed verification
        // is computed locally and must not be written back by a pin change.
        var row = try supportedReceipt(id)
        switch action {
        case "pin", "unpin":
            row.pinned = action == "pin"
            try writePrivateFile(backupJSON(row), to: receipt(id))
        case "freeze", "unfreeze":
            // Freezes cover a site's lineage. A restore freezes its pre-restore
            // generation, which can differ from the one selected to unfreeze.
            let file = frozen(row)
            let current = try freezeStatus(row)
            if action == "unfreeze", let run {
                guard let expected = run.representative, current == .frozen(expected) else {
                    throw BackupFailure.Kind.freezeChanged
                }
            }
            if action == "freeze" { try writePrivateFile(backupJSON(id), to: file) }
            else { try removeIfPresent(file) }
        default: throw backupError("invalid")
        }
        return currentVerification(row)
    }
}
