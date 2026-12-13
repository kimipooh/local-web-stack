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
        let path = url.path.precomposedStringWithCanonicalMapping.lowercased()
        return locations.contains { location in
            let other = location.path.precomposedStringWithCanonicalMapping.lowercased()
            return path == other || path.hasPrefix(other + "/") || other.hasPrefix(path + "/")
        }
    }

    init(stack: LocalStack, settings: Settings, location: URL?, allowShared: Bool) throws {
        let root = stack.layout
        let url = (location ?? root.backups.appending(path: "full")).standardizedFileURL
        guard !Self.overlapsLegacyStorage(url, layout: root, settings: settings) else { throw backupError("vault", url.path) }
        let actual = canonical(url)
        let protected = [settings.htdocs, settings.dumps, settings.sites, settings.sharedRoot.appending(path: "config"),
                         root.data, root.config, root.run, root.logs, root.state, root.staging]
        let inShared = Self.overlaps(actual, settings.sharedRoot)
        guard url.path == actual.path, actual.path != "/", actual != settings.sharedRoot,
              !Self.overlaps(actual, root.root) || actual.deletingLastPathComponent().path == root.backups.path,
              !inShared || allowShared && inside(actual, settings.sharedRoot),
              !protected.contains(where: { Self.overlaps(actual, $0) }) else { throw backupError("vault", url.path) }
        if !allowShared { try checkLocalEnvironmentPath(actual) }
        if entryIsMissing(actual) {
            guard mkdir(actual.path, 0o700) == 0 else { throw backupError("vault", url.path) }
        }
        try requirePrivateFile(actual, mode: 0o700, type: S_IFDIR)
        let identity = actual.appending(path: ".localweb-vault")
        if entryIsMissing(identity) {
            guard try fs.contentsOfDirectory(atPath: actual.path).isEmpty else { throw backupError("vault", url.path) }
            let handle = try SiteBackupArchive.output(identity)
            defer { try? handle.close() }
            try handle.write(contentsOf: backupJSON(UUID()))
        }
        try requirePrivateFile(identity, mode: 0o600, type: S_IFREG)
        marker = try decode(UUID.self, from: identity)
        folder = actual
        shared = inShared || (try? checkLocalEnvironmentPath(actual)) == nil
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

    func publish(_ manifest: SiteBackupManifest, source: URL, sql: URL?, checkingIn candidate: URL? = nil) throws -> SiteBackupRecord {
        let id = manifest.generation
        let work = folder.appending(path: ".capture-" + id.uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw backupError("vault", work.path) }
        defer { try? removeIfPresent(work) }
        let reservation = Reservation(vault: marker, directory: try FolderIdentity(work), purpose: "site-capture")
        try writePrivateFile(backupJSON(reservation), to: work.appending(path: ".reservation"))
        let payload = work.appending(path: "generation.lws")
        try SiteBackupArchive.write(manifest, source: source, sql: sql, to: payload)
        let (copy, digest) = try SiteBackupArchive.read(payload, into: candidate)
        guard copy.generation == id, try SiteBackupArchive.inventory(source) == manifest.members.filter({ $0.path != "database.sql" })
        else { throw backupError("changed", manifest.siteID) }
        let record = SiteBackupRecord(generation: id, site: manifest.siteID, creationId: manifest.creationId,
                                      createdAt: manifest.createdAt, purpose: manifest.purpose, manifestSHA256: digest,
                                      verification: "verified", pinned: false, checkedFile: try BackupFileStamp(payload))
        try writePrivateFile(backupJSON(record), to: work.appending(path: "receipt.json"))
        guard renamex_np(work.path, generation(id).path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("destination", id.uuidString) }
        return record
    }

    func record(_ id: UUID) throws -> SiteBackupRecord {
        try requirePrivateFile(generation(id), mode: 0o700, type: S_IFDIR)
        let row = try decodeUniqueRecord(SiteBackupRecord.self, from: receipt(id))
        guard row.generation == id else { throw backupError("invalid") }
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
        guard let header = try? SiteBackupArchive.supportedManifest(archive(id)) else { throw backupError("legacy-generation") }
        return try validatedRecord(id, manifest: header.manifest, digest: header.digest)
    }

    func list() throws -> [SiteBackupRecord] {
        try fs.contentsOfDirectory(atPath: folder.path).compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            let header = try? SiteBackupArchive.supportedManifest(archive(id))
            guard let header, var row = try? validatedRecord(id, manifest: header.manifest, digest: header.digest) else {
                var fallback = (try? record(id)) ?? SiteBackupRecord(generation: id, site: header?.manifest.siteID ?? "", creationId: nil,
                    createdAt: "", purpose: "", manifestSHA256: "", verification: "suspect", pinned: true)
                fallback.verification = header == nil ? "unsupported" : "suspect"
                return fallback
            }
            if row.verification == "verified" {
                if let stamp = try? BackupFileStamp(archive(id)) {
                    if stamp != row.checkedFile { row.verification = "unverified" }
                } else { row.verification = "suspect" }
            }
            return row
        }.sorted { ($0.createdAt, $0.generation.uuidString) > ($1.createdAt, $1.generation.uuidString) }
    }

    func read(_ id: UUID, into work: URL? = nil) throws -> SiteBackupManifest {
        let originalStamp = try BackupFileStamp(archive(id))
        var row = try requireSupported(id)
        let receiptStamp = try BackupFileStamp(receipt(id))
        let manifest: SiteBackupManifest
        let hash: String
        do {
            (manifest, hash) = try SiteBackupArchive.read(archive(id), into: work)
        } catch {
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
        if row.verification != "verified" || originalStamp != row.checkedFile {
            row.checkedFile = originalStamp
            row.verification = "verified"
            try writePrivateFile(backupJSON(row), to: receipt(id))
        }
        return manifest
    }

    func frozen(_ row: SiteBackupRecord) -> URL {
        folder.appending(path: ".freeze-" + SiteBackupArchive.digest(Data((row.site + ":" + (row.creationId?.uuidString ?? "")).utf8)))
    }

    private func delete(_ id: UUID) throws -> SiteBackupRecord {
        let original = generation(id)
        let identity = try FolderIdentity(original)
        let row = try requireSupported(id)
        guard !row.pinned, entryIsMissing(frozen(row)) else { throw backupError("protected", row.site) }
        let reservation = try Data(contentsOf: original.appending(path: ".reservation"))
        let retired = folder.appending(path: ".deleting-" + UUID().uuidString)
        guard try SiteBackupArchive.read(archive(id)).1 == row.manifestSHA256 else { throw backupError("invalid") }
        #if DEBUG
        try beforeGenerationRetirement?()
        #endif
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
            let (manifest, digest) = try SiteBackupArchive.read(payload)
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
                throw backupError("delete-retained", retired.path)
            }
            throw error
        }
        return row
    }

    func change(_ id: UUID, action: String) throws -> SiteBackupRecord {
        if action == "delete" { return try delete(id) }
        var row = try requireSupported(id)
        switch action {
        case "pin", "unpin":
            row.pinned = action == "pin"
            try writePrivateFile(backupJSON(row), to: receipt(id))
        case "freeze", "unfreeze":
            // Freezes cover a site's lineage. A restore freezes its pre-restore
            // generation, which can differ from the one selected to unfreeze.
            let file = frozen(row)
            if !entryIsMissing(file) {
                try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
                guard let target = try? decode(UUID.self, from: file),
                      let owner = try? requireSupported(target),
                      owner.site == row.site, owner.creationId == row.creationId else { throw backupError("invalid") }
            }
            if action == "freeze" { try writePrivateFile(backupJSON(id), to: file) }
            else { try removeIfPresent(file) }
        default: throw backupError("invalid")
        }
        return row
    }
}
