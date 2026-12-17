import CryptoKit
import Darwin
import Foundation

package enum LocalArchiveKind: String, CaseIterable, Sendable {
    case detached, legacy, deletedSQL, interruptedRemoval
    package var label: String { coreText("archiveStore.kind." + rawValue) }
}

package enum LocalArchivePurpose: String, Codable, CaseIterable, Sendable {
    case archiveLocal, recreationResolution, temporaryRecovery, resolutionFailed
    package var label: String { coreText("archiveStore.purpose." + rawValue) }
}

package enum LocalArchiveIntegrity: String, CaseIterable, Sendable {
    case verified, legacy, trailerOnly, noSQL, mismatch
    package var label: String { coreText("archiveStore.integrity." + rawValue) }
}

package enum LocalArchiveError: String, LocalizedError, CaseIterable, Sendable {
    case busy, changed, invalid, noSQL, referenced, unreadableRecord, inUse, confirmation
    case destination, exists, cancelled, io
    package var errorDescription: String? { coreText("archiveStore.error." + rawValue) }
}

struct LocalArchiveManifest: Codable, Sendable, Equatable {
    struct Member: Codable, Sendable, Equatable {
        enum Role: String, Codable { case database, state, connection, pending, restore }
        let name: String
        let role: Role
        let bytes: UInt64
        let sha256: String
    }
    let formatVersion: Int
    let archiveID: UUID
    let operationID: UUID?
    var purpose: LocalArchivePurpose
    let createdAt: Date
    let siteID: String
    let creationId: UUID?
    let schema: String?
    let appliedGeneration: String?
    let unsaved: Bool?
    let pending: Bool?
    let members: [Member]
    let sealed: Bool

    // "archive" is also a valid site ID. Keep its state distinct from the new record.
    static func stateName(_ site: String) -> String { site == "archive" ? "state-archive.json" : "\(site).json" }

    static func role(_ name: String, site: String) -> Member.Role? {
        if name == "database.sql" { return .database }
        if name == stateName(site) { return .state }
        if name == "db-\(site).php" { return .connection }
        if name.hasSuffix(".sql.gz"), archiveUUID(name.dropLast(7)) != nil { return .pending }
        if name == ".restore.json" || (name.hasPrefix(".restore-") && name.hasSuffix(".json") &&
            archiveUUID(name.dropFirst(9).dropLast(5)) != nil) { return .restore }
        return nil
    }
}

private func archiveUUID(_ text: Substring) -> UUID? {
    guard text.utf8.count == 36, let id = UUID(uuidString: String(text)),
          text.uppercased() == id.uuidString else { return nil }
    return id
}

// Preserve provenance when the user explicitly closes a failed B journal,
// including after archive.json itself has already been unlinked.
private struct RetiringCopy: Codable, Equatable {
    let site: String
    let archive: UUID
    let operation: UUID
    let folder: FolderIdentity
    let members: [LocalArchiveManifest.Member]?

    init?(_ record: ResolutionJournal) {
        guard record.choice == .deleteAndUseNew, record.phase == .removingCopy,
              let identity = record.archiveFolder else { return nil }
        site = record.siteID
        archive = record.archiveID
        operation = record.operationID
        folder = identity
        members = record.archiveMembers
    }

    static func file(_ layout: Layout, _ id: UUID) -> URL {
        layout.state.appending(path: ".retained-copy-\(id).json")
    }
}

// Standalone deletion SQL has no manifest. Bind the retirement name to
// the original deletion ID, pinned parent, file identity and exact bytes.
private struct RetiringSQL: Codable, Equatable {
    let token: UUID
    let original: String
    let parent: ArchiveIdentity
    let identity: ArchiveIdentity
    let mode: mode_t
    let size: UInt64
    let sha256: String

    func file(_ layout: Layout) -> URL {
        Self.file(layout, token)
    }

    static func file(_ layout: Layout, _ token: UUID) -> URL {
        layout.state.appending(path: ".retiring-sql-\(token).json")
    }

    func install(_ layout: Layout) throws {
        if entryIsMissing(layout.state) { try directory(layout.state, privateAccess: true) }
        let temp = layout.state.appending(path: ".intent-\(UUID())")
        try writePrivateFile(backupJSON(self), to: temp)
        let url = file(layout)
        guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            unlink(temp.path)
            throw LocalArchiveError.io
        }
    }

    func syncAndVerify(_ layout: Layout) throws {
        let url = file(layout)
        try syncResolutionFile(url)
        try syncResolutionFile(layout.state)
        guard try decodeUniqueRecord(Self.self, from: url) == self else { throw LocalArchiveError.changed }
    }

    func remove(_ layout: Layout, in backups: ArchiveDirectory) throws {
        let url = file(layout)
        var info = stat()
        guard backups.identity == parent, try ArchiveDirectory(layout.backups).identity == parent,
              fstatat(backups.fd, ".retiring-\(token)", &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT,
              try decodeUniqueRecord(Self.self, from: url) == self else { throw LocalArchiveError.changed }
        guard unlink(url.path) == 0 else { throw LocalArchiveError.io }
        try syncResolutionFile(layout.state)
    }
}

private struct ArchiveName {
    let leaf: String
    let site: String
    let uuid: UUID
    let single: Bool
    let retiring: RetiringCopy?
    var retiredSQL: RetiringSQL?

    init(retiring copy: RetiringCopy) {
        leaf = ".retiring-\(copy.archive)"
        site = copy.site
        uuid = copy.archive
        single = false
        retiring = copy
    }

    init?(sql: RetiringSQL) {
        guard let original = ArchiveName(sql.original), original.single else { return nil }
        leaf = ".retiring-\(sql.token)"
        site = original.site
        uuid = original.uuid
        single = true
        retiring = nil
        retiredSQL = sql
    }

    init?(_ leaf: String) {
        retiring = nil
        let suffix: Substring
        if leaf.hasPrefix("detached-") {
            single = false
            suffix = leaf.dropFirst(9)
        } else if leaf.hasPrefix("deleted-"), leaf.hasSuffix(".sql") {
            single = true
            suffix = leaf.dropFirst(8).dropLast(4)
        } else { return nil }
        guard let id = archiveUUID(suffix.suffix(36)), suffix.dropLast(36).last == "-" else { return nil }
        site = String(suffix.dropLast(37))
        guard matches(site, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return nil }
        uuid = id
        self.leaf = leaf
    }
}

package enum ArchiveFactSource: String, Sendable {
    case deletionRecord, generationManifests, noRecord, unavailable, inconsistent, missingCreation
    package var label: String { coreText("archiveFact." + rawValue) }
}

package struct LegacySQLFacts: Sendable {
    package let schema: String?
    package let creationId: UUID?
    package let schemaSource: ArchiveFactSource
    package let creationSource: ArchiveFactSource
    package let fileCreatedAt: Date?
}

package struct LocalArchiveEntry: Identifiable, Sendable {
    package fileprivate(set) var legacySQL: LegacySQLFacts?
    package let location: URL
    package var id: String { location.lastPathComponent }
    package let archiveID: UUID
    package let siteID: String
    package let kind: LocalArchiveKind
    package let integrity: LocalArchiveIntegrity
    package let protection: LocalArchiveError?
    package let sqlBytes: UInt64?
    package var totalBytes: UInt64 { snapshot.files.values.reduce(0) { $0 + $1.size } }
    package var operationID: UUID? { manifest?.operationID }
    package var purpose: LocalArchivePurpose? { manifest?.purpose }
    package var createdAt: Date? { manifest?.createdAt }
    package var creationId: UUID? { manifest?.creationId ?? legacySQL?.creationId }
    package var schema: String? { manifest?.schema ?? legacySQL?.schema }
    package var appliedGeneration: String? { manifest?.appliedGeneration }
    package var unsaved: Bool? { manifest?.unsaved }
    package var pending: Bool? { manifest?.pending }
    // Present the inspected snapshot, including legacy files and the record
    // itself. Only a verified manifest can supply roles and original hashes.
    package var members: [(name: String, bytes: UInt64, role: String?, sha256: String?)] {
        snapshot.files.sorted { $0.key < $1.key }.map { name, stamp in
            let member = manifest?.members.first { $0.name == name }
            return (name, stamp.size, member?.role.rawValue, member?.sha256)
        }
    }
    package var formatVersion: Int? { manifest?.formatVersion }
    package var sealed: Bool? { manifest?.sealed }
    let manifest: LocalArchiveManifest?
    fileprivate let snapshot: ArchiveSnapshot
}

package enum LocalArchiveDeletion: Sendable {
    case deleted
    // nil means the current contents could not be established safely.
    case stopped(LocalArchiveError, location: URL, removed: [String], remaining: [String]?)
}

// An export destination is selected before dispatching the worker. A URL alone
// cannot detect replacement of the selected directory while the worker waits.
package struct LocalArchiveDestination: Sendable {
    package let url: URL
    fileprivate let parent: ArchiveIdentity

    package init(_ url: URL) throws {
        guard url.isFileURL, (url.host ?? "").isEmpty, !url.hasDirectoryPath, url.query == nil, url.fragment == nil,
              !url.lastPathComponent.contains("/"), url.path.hasSuffix("/" + url.lastPathComponent),
              !url.path.utf8.contains(0), !url.pathComponents.contains(".."),
              !url.pathComponents.contains("."), url.pathExtension.lowercased() == "sql",
              url.lastPathComponent != ".sql" else { throw LocalArchiveError.destination }
        self.url = url
        guard let selected = try? ArchiveDirectory(url.deletingLastPathComponent(), owned: false) else {
            throw LocalArchiveError.destination
        }
        parent = selected.identity
    }
}

private struct ArchiveIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let seconds: Int
    let nanos: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_birthtimespec.tv_sec
        nanos = info.st_birthtimespec.tv_nsec
    }
}

private struct ArchiveStamp: Equatable, Sendable {
    let identity: ArchiveIdentity
    let size: UInt64
    let seconds: Int
    let nanos: Int
    let mode: mode_t

    init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size >= 0 else { throw LocalArchiveError.changed }
        identity = ArchiveIdentity(info)
        size = UInt64(info.st_size)
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        mode = info.st_mode & 0o777
    }

    init(fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw LocalArchiveError.io }
        try self.init(info)
    }
}

private struct ArchiveSnapshot: Equatable, Sendable {
    let parent: ArchiveIdentity
    let folder: ArchiveIdentity?
    var files: [String: ArchiveStamp]
}

private final class ArchiveDirectory {
    let fd: Int32
    let identity: ArchiveIdentity

    convenience init(_ url: URL, owned: Bool = true) throws {
        try self.init(open(SiteBackupArchive.noFollowPath(url), O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY), owned: owned)
    }

    init(_ descriptor: Int32, owned: Bool = true) throws {
        var info = stat()
        guard descriptor >= 0 else { throw LocalArchiveError.changed }
        guard fstat(descriptor, &info) == 0, !owned || (info.st_uid == geteuid() && info.st_mode & 0o022 == 0) else {
            close(descriptor)
            throw LocalArchiveError.changed
        }
        fd = descriptor
        identity = ArchiveIdentity(info)
    }

    deinit { close(fd) }

    func child(_ name: String) throws -> ArchiveDirectory {
        let result = try ArchiveDirectory(openat(fd, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW))
        guard result.identity.device == identity.device else { throw LocalArchiveError.changed }
        return result
    }

    func names() throws -> [String] {
        // dup would share the enumeration offset with earlier passes.
        let copy = openat(fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard copy >= 0 else { throw LocalArchiveError.io }
        guard let stream = fdopendir(copy) else { close(copy); throw LocalArchiveError.io }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw LocalArchiveError.io }
                return names
            }
            let count = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name else { throw LocalArchiveError.changed }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    func stamp(_ name: String) throws -> ArchiveStamp {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == identity.device else { throw LocalArchiveError.changed }
        return try ArchiveStamp(info)
    }

    func input(_ name: String, expected: ArchiveStamp) throws -> FileHandle {
        let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { throw LocalArchiveError.changed }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard try ArchiveStamp(fd: file) == expected else { throw LocalArchiveError.changed }
        return handle
    }

    func data(_ name: String, limit: UInt64) throws -> Data {
        let before = try stamp(name)
        guard before.size <= limit else { throw LocalArchiveError.invalid }
        let handle = try input(name, expected: before)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Int(before.size) + 1) ?? Data()
        guard data.count == before.size, try stamp(name) == before else { throw LocalArchiveError.changed }
        try requireUniqueJSONKeys(data)
        return data
    }

    func output(_ name: String) throws -> FileHandle {
        let file = openat(fd, name, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard file >= 0 else { throw LocalArchiveError.io }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
}

private func archiveDigest(_ handle: FileHandle, copyingTo output: FileHandle? = nil,
                           progress: (UInt64) -> Void = { _ in }, cancel: () -> Bool = { false }) throws -> (UInt64, String) {
    var hash = SHA256()
    var size: UInt64 = 0
    while true {
        if cancel() { throw LocalArchiveError.cancelled }
        guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
        try output?.write(contentsOf: chunk)
        hash.update(data: chunk)
        size += UInt64(chunk.count)
        progress(size)
    }
    return (size, hash.finalize().map { String(format: "%02x", $0) }.joined())
}

extension DeletionRecord {
    // The previous attempt may have moved the SQL and stopped before clearing its hash.
    // A matching archive permits a fresh dump, never a drop based on the old one.
    mutating func recoverRotatedDump(_ layout: Layout) throws {
        guard step == .backup, fullBackup == nil, let hash = backupHash,
              entryIsMissing(backup(layout)), entryIsMissing(work(layout).appending(path: "backup.sql")) else { return }
        let parent = try ArchiveDirectory(layout.backups)
        for leaf in try parent.names() {
            guard let name = ArchiveName(leaf), name.single, name.site == siteID, name.uuid != transaction,
                  let stamp = try? parent.stamp(leaf), let file = try? parent.input(leaf, expected: stamp) else { continue }
            defer { try? file.close() }
            guard (try? archiveDigest(file).1) == hash, (try? parent.stamp(leaf)) == stamp,
                  try ArchiveDirectory(layout.backups).identity == parent.identity else { continue }
            backupHash = nil
            accountDigest = nil
            return
        }
    }
}

// All member lookup, enumeration and removal is relative to these pinned descriptors.
private struct ArchiveFiles {
    let parent: ArchiveDirectory
    let directory: ArchiveDirectory
    let name: ArchiveName
    let snapshot: ArchiveSnapshot
    var sql: String { name.single ? name.leaf : "database.sql" }

    init(parent: ArchiveDirectory, name: ArchiveName) throws {
        self.parent = parent
        self.name = name
        directory = name.single ? parent : try parent.child(name.leaf)
        let members = name.single ? [name.leaf] : try directory.names()
        var files = [String: ArchiveStamp]()
        var seen = Set<String>()
        for member in members {
            if !name.single, name.retiring == nil, member != "archive.json" {
                guard LocalArchiveManifest.role(member, site: name.site) != nil,
                      seen.insert(member.lowercased()).inserted else { throw LocalArchiveError.invalid }
                if name.site == "archive", member == "state-archive.json", !members.contains("archive.json") {
                    throw LocalArchiveError.invalid
                }
            }
            files[member] = try directory.stamp(member)
        }
        if let intent = name.retiredSQL {
            guard intent.parent == parent.identity, let stamp = files[name.leaf],
                  stamp.identity == intent.identity, stamp.size == intent.size, stamp.mode == intent.mode,
                  try archiveDigest(parent.input(name.leaf, expected: stamp)) == (intent.size, intent.sha256)
            else { throw LocalArchiveError.changed }
        }
        snapshot = ArchiveSnapshot(parent: parent.identity, folder: name.single ? nil : directory.identity, files: files)
    }

    func recheck(_ layout: Layout, leaf: String, expected: ArchiveSnapshot) throws {
        guard try ArchiveDirectory(layout.backups).identity == expected.parent else { throw LocalArchiveError.changed }
        if let folder = expected.folder {
            guard try parent.child(leaf).identity == folder,
                  try directory.names().sorted() == expected.files.keys.sorted() else { throw LocalArchiveError.changed }
        }
        for (member, stamp) in expected.files {
            guard try directory.stamp(member) == stamp else { throw LocalArchiveError.changed }
        }
    }

    private func verifiedManifest(cancel: () -> Bool) throws -> LocalArchiveManifest {
        let data = try directory.data("archive.json", limit: 65_536)
        let record = try JSONDecoder().decode(LocalArchiveManifest.self, from: data)
        guard record.formatVersion == 1, record.sealed, record.siteID == name.site, record.archiveID == name.uuid,
              Set(record.members.map(\.role)).count == record.members.count,
              record.schema.map(validDatabase) ?? true,
              record.appliedGeneration.map(validGenerationID) ?? true,
              record.members.map(\.name).sorted() == snapshot.files.keys.filter({ $0 != "archive.json" }).sorted()
        else { throw LocalArchiveError.invalid }
        for member in record.members {
            guard LocalArchiveManifest.role(member.name, site: name.site) == member.role,
                  let stamp = snapshot.files[member.name], stamp.size == member.bytes else { throw LocalArchiveError.invalid }
            let handle = try directory.input(member.name, expected: stamp)
            defer { try? handle.close() }
            let digest = try archiveDigest(handle, cancel: cancel)
            guard digest == (member.bytes, member.sha256) else { throw LocalArchiveError.invalid }
        }
        if let copy = name.retiring {
            guard record.operationID == copy.operation, record.members == copy.members,
                  record.purpose == .temporaryRecovery || record.purpose == .resolutionFailed,
                  record.members.contains(where: { $0.role == .database }) else { throw LocalArchiveError.invalid }
        }
        return record
    }

    // Before manifests, a site named "archive" used archive.json for its state.
    // Require the complete state shape, including the required Bool and no extra keys.
    private func isLegacyArchiveState() -> Bool {
        guard name.site == "archive", snapshot.files["state-archive.json"] == nil,
              let data = try? directory.data("archive.json", limit: 65_536),
              let fields = try? configurationObject(data),
              Set(fields.keys).isSubset(of: ["generation", "unsaved", "selectedHistory", "pending",
                                            "pendingWhilePublished", "creationId", "database"]),
              let state = try? JSONDecoder().decode(GenerationState.self, from: data),
              state.generation.map(validGenerationID) ?? true, state.database.map(validDatabase) ?? true,
              state.pending.map({ $0.belongs(to: name.site, state: state) }) ?? true else { return false }
        return true
    }

    func entry(_ layout: Layout, protection: LocalArchiveError?, cancel: () -> Bool = { false }) throws -> LocalArchiveEntry {
        let kind: LocalArchiveKind = name.retiring != nil ? .interruptedRemoval : name.single ? .deletedSQL :
            (snapshot.files["archive.json"] == nil || isLegacyArchiveState()) ? .legacy : .detached
        var manifest: LocalArchiveManifest?
        var integrity = LocalArchiveIntegrity.noSQL
        do {
            if kind == .detached || kind == .interruptedRemoval {
                manifest = try verifiedManifest(cancel: cancel)
                integrity = .verified
            } else if let stamp = snapshot.files[sql] {
                let handle = try directory.input(sql, expected: stamp)
                defer { try? handle.close() }
                try handle.seek(toOffset: stamp.size > 4096 ? stamp.size - 4096 : 0)
                let tail = String(decoding: try handle.read(upToCount: 4096) ?? Data(), as: UTF8.self)
                guard tail.split(whereSeparator: \.isNewline).last?.hasPrefix("-- Dump completed") == true else {
                    throw LocalArchiveError.invalid
                }
                integrity = kind == .legacy ? .legacy : .trailerOnly
            }
        } catch LocalArchiveError.cancelled { throw LocalArchiveError.cancelled }
        catch { integrity = .mismatch }
        try recheck(layout, leaf: name.leaf, expected: snapshot)
        return LocalArchiveEntry(location: layout.backups.appending(path: name.leaf), archiveID: name.uuid,
                                 siteID: name.site, kind: kind, integrity: integrity, protection: protection,
                                 sqlBytes: snapshot.files[sql]?.size, manifest: manifest, snapshot: snapshot)
    }
}

// Claims are shared by all LocalStack values. Stage 3 can hold one across its
// locked operation and release it before the final guarded removal.
private final class ArchiveUse: @unchecked Sendable {
    static let shared = ArchiveUse()
    private let lock = NSLock()
    private var ids = Set<UUID>()

    func contains(_ id: UUID) -> Bool { lock.withLock { ids.contains(id) } }

    func claim<T>(_ id: UUID, _ body: () throws -> T) throws -> T {
        guard lock.withLock({ ids.insert(id).inserted }) else { throw LocalArchiveError.inUse }
        defer { _ = lock.withLock { ids.remove(id) } }
        return try body()
    }
}

// Resolve references without following any path supplied by a journal. Inspect
// decoded strings (including escaped keys/values), not raw JSON spellings.
private struct ArchiveReferences {
    private var ids = Set<UUID>()
    private var inodes = Set<UInt64>()
    private var plans = Set<String>()
    private var missingSQL = Set<String>()
    private var unreadable = false

    init(_ layout: Layout, removing owner: ResolutionJournal? = nil) {
        do {
            if entryIsMissing(layout.state) { return }
            let state = try ArchiveDirectory(layout.state)
            for name in try state.names() {
                if let owner, name == owner.name {
                    guard try ResolutionJournal.read(owner.file(layout), layout: layout) == owner else {
                        throw LocalArchiveError.changed
                    }
                    continue
                }
                if name.hasPrefix(".delete-"), !name.hasSuffix(".json") {
                    collectIDs(name)
                    let work = try state.child(name)
                    for child in try work.names() {
                        collectIDs(child)
                        if child.hasSuffix(".json") { try inspect(work, child) }
                        else { _ = try work.stamp(child) }
                    }
                } else if name.hasSuffix(".json"), [".site-resolution-", ".deletion-", ".delete-plan-", ".restore",
                                                     ".full-restore-", ".archive-plan-"].contains(where: name.hasPrefix) {
                    collectIDs(name)
                    if name.hasPrefix(".archive-plan-") {
                        plans.insert(String(name.dropFirst(".archive-plan-".count).dropLast(5)))
                    }
                    try inspect(state, name, layout: layout)
                }
            }
        } catch { unreadable = true }
    }

    private mutating func collectIDs(_ string: String) {
        for match in string.matches(of: /[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}/) {
            if let id = UUID(uuidString: String(match.output)) { ids.insert(id) }
        }
    }

    private mutating func inspect(_ directory: ArchiveDirectory, _ file: String, layout: Layout? = nil) throws {
        let object = try configurationObject(directory.data(file, limit: 16 * 1024 * 1024))
        // A retry can stop after rotating the SQL but before clearing its recorded hash.
        // Derive the original leaf from validated IDs, never from a journal path.
        if let layout, file.hasPrefix(".deletion-"), let hash = object["backupHash"] as? String,
           let site = object["siteID"] as? String, let id = object["transaction"] as? String,
           let name = ArchiveName("deleted-\(site)-\(id.lowercased()).sql") {
            let parent = try ArchiveDirectory(layout.backups)
            if let stamp = try? parent.stamp(name.leaf), let input = try? parent.input(name.leaf, expected: stamp) {
                defer { try? input.close() }
                if (try? archiveDigest(input).1) != hash || (try? parent.stamp(name.leaf)) != stamp {
                    missingSQL.insert(site)
                }
            } else { missingSQL.insert(site) }
        }
        func visit(_ value: Any) {
            if let fields = value as? [String: Any] {
                for (key, item) in fields {
                    collectIDs(key)
                    if key.lowercased().hasSuffix("inode"), let n = item as? NSNumber { inodes.insert(n.uint64Value) }
                    visit(item)
                }
            } else if let items = value as? [Any] {
                for item in items { visit(item) }
            } else if let string = value as? String { collectIDs(string) }
        }
        visit(object)
    }

    func protection(_ files: ArchiveFiles) -> LocalArchiveError? {
        if unreadable { return .unreadableRecord }
        if files.name.single && missingSQL.contains(files.name.site) { return .referenced }
        if ids.contains(files.name.uuid) || plans.contains(files.name.site) ||
            files.snapshot.folder.map({ inodes.contains($0.inode) }) == true ||
            files.snapshot.files.values.contains(where: { inodes.contains($0.identity.inode) }) { return .referenced }
        return nil
    }
}

extension LocalStack {
    func withLocalArchiveInUse<T>(_ id: UUID, _ body: () throws -> T) throws -> T {
        try ArchiveUse.shared.claim(id, body)
    }

    private func withArchiveLock<T>(mutating: Bool = false, _ body: () throws -> T) throws -> T {
        do {
            if mutating {
                return try withDatabaseAdminLock(deadline: .now) { try locked(deadline: .now, body) }
            }
            return try withLocalLock(at: layout.root.appending(path: ".lock"), deadline: .now, existingOnly: true, body)
        } catch is LocalLockTimeout { throw LocalArchiveError.busy }
        catch let error as LocalArchiveError { throw error }
        catch { throw LocalArchiveError.io }
    }

    // Do not lose the last record of a copy that cannot be listed safely.
    func checkInterruptedCopy(_ record: ResolutionJournal) throws {
        guard let copy = RetiringCopy(record) else { return }
        for leaf in [record.archiveName, ArchiveName(retiring: copy).leaf] {
            let folder = layout.backups.appending(path: leaf)
            if entryIsMissing(folder) { continue }
            guard try FolderIdentity(folder) == copy.folder, let name = archiveName(leaf) else {
                throw LocalArchiveError.changed
            }
            let files = try ArchiveFiles(parent: ArchiveDirectory(layout.backups), name: name)
            try files.recheck(layout, leaf: leaf, expected: files.snapshot)
        }
    }

    func retainInterruptedCopy(_ record: ResolutionJournal) throws {
        try checkInterruptedCopy(record)
        guard let copy = RetiringCopy(record) else { return }
        let folder = layout.backups.appending(path: ArchiveName(retiring: copy).leaf)
        guard !entryIsMissing(folder) else { return }
        guard try FolderIdentity(folder) == copy.folder else { throw LocalArchiveError.changed }
        let file = RetiringCopy.file(layout, copy.archive)
        if entryIsMissing(file) {
            try writePrivateFile(backupJSON(copy), to: file)
        }
        guard try decodeUniqueRecord(RetiringCopy.self, from: file) == copy else { throw LocalArchiveError.changed }
        try syncResolutionFile(file)
        try syncResolutionFile(layout.state)
        try checkInterruptedCopy(record)
    }

    private func archiveName(_ leaf: String) -> ArchiveName? {
        if let name = ArchiveName(leaf) { return name }
        guard leaf.hasPrefix(".retiring-"), let id = archiveUUID(leaf.dropFirst(10)) else { return nil }
        if let sql = try? decodeUniqueRecord(RetiringSQL.self, from: RetiringSQL.file(layout, id)),
           let name = ArchiveName(sql: sql), name.leaf == leaf { return name }
        guard let copy = (try? resolutionRecords().first { $0.archiveID == id }.flatMap(RetiringCopy.init))
                ?? (try? decodeUniqueRecord(RetiringCopy.self, from: RetiringCopy.file(layout, id))),
              copy.archive == id, matches(copy.site, #"^[a-z][a-z0-9_-]{0,31}\z"#),
              (try? FolderIdentity(layout.backups.appending(path: leaf))) == copy.folder else { return nil }
        let name = ArchiveName(retiring: copy)
        return leaf == name.leaf ? name : nil
    }

    package func listLocalArchives() throws -> [LocalArchiveEntry] {
        try withArchiveLock {
            if entryIsMissing(layout.backups) { return [] }
            let parent = try ArchiveDirectory(layout.backups)
            let references = ArchiveReferences(layout)
            var entries = [LocalArchiveEntry]()
            for leaf in try parent.names() {
                guard let name = archiveName(leaf), let files = try? ArchiveFiles(parent: parent, name: name) else { continue }
                let protection = ArchiveUse.shared.contains(name.uuid) ? .inUse : references.protection(files)
                entries.append(try archiveDetails(files, protection: protection))
            }
            return entries.sorted {
                if $0.createdAt == $1.createdAt { return $0.id < $1.id }
                return ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast)
            }
        }
    }

    private func reopen(_ entry: LocalArchiveEntry) throws -> ArchiveFiles {
        guard entry.location.path == layout.backups.appending(path: entry.id).path,
              let name = archiveName(entry.id),
              let files = try? ArchiveFiles(parent: ArchiveDirectory(layout.backups), name: name),
              name.uuid == entry.archiveID, name.site == entry.siteID,
              entry.snapshot == files.snapshot else { throw LocalArchiveError.changed }
        return files
    }

    package func inspectLocalArchive(_ entry: LocalArchiveEntry) throws -> LocalArchiveEntry {
        try withArchiveLock {
            let files = try reopen(entry)
            let protection = ArchiveUse.shared.contains(entry.archiveID) ? .inUse : ArchiveReferences(layout).protection(files)
            return try archiveDetails(files, protection: protection)
        }
    }

    private func archiveDetails(_ files: ArchiveFiles, protection: LocalArchiveError?) throws -> LocalArchiveEntry {
        var entry = try files.entry(layout, protection: protection)
        guard entry.kind == .deletedSQL, let stamp = entry.snapshot.files.values.first else { return entry }
        let birth = stamp.identity
        let created = birth.seconds > 0 ? Date(timeIntervalSince1970: Double(birth.seconds) + Double(birth.nanos) / 1e9) : nil
        func facts(_ source: ArchiveFactSource, schema: String? = nil, creation: UUID? = nil) -> LegacySQLFacts {
            LegacySQLFacts(schema: schema, creationId: creation, schemaSource: source,
                           creationSource: schema != nil && creation == nil ? .missingCreation : source, fileCreatedAt: created)
        }
        func resolve() throws -> LegacySQLFacts {
            guard entry.integrity == .trailerOnly else { return facts(.inconsistent) }
            guard let settings = try? settings() else { return facts(.unavailable) }
            let id = entry.archiveID
            let journal = layout.state.appending(path: ".deletion-\(id).json")
            if !entryIsMissing(journal) {
                let data = try ArchiveDirectory(layout.state).data(journal.lastPathComponent, limit: 4_194_304)
                let record = try JSONDecoder().decode(DeletionRecord.self, from: data)
                guard record.transaction == id, record.siteID == entry.siteID,
                      let schema = record.database, try record.validatedSite(in: settings).database == schema,
                      try record.backupHash == nil || record.backupHash == fileDigest(entry.location).sha256
                else { return facts(.inconsistent) }
                return facts(.deletionRecord, schema: schema, creation: record.creationId)
            }

            // No inference from the current registration, file age or SQL text.
            let parent = settings.sharedRoot.appending(path: "deleted-site-generations")
            if entryIsMissing(parent) { return facts(.noRecord) }
            let root = try ArchiveDirectory(parent, owned: false)
            let suffix = entry.siteID + "-" + id.uuidString.lowercased()
            let candidates = try root.names().filter { $0.lowercased() == suffix }
            guard let leaf = candidates.first else { return facts(.noRecord) }
            guard candidates.count == 1, leaf.hasPrefix(entry.siteID + "-") else { return facts(.inconsistent) }
            let folder = try root.child(leaf)
            let names = try folder.names().filter { $0.hasSuffix(".json") }.sorted()
            guard !names.isEmpty else { return facts(.noRecord) }
            var first: Generation?
            var stamps = [String: ArchiveStamp]()
            for name in names {
                stamps[name] = try folder.stamp(name)
                let generation = try JSONDecoder().decode(Generation.self, from: folder.data(name, limit: 1_048_576))
                guard generation.site == entry.siteID, generation.complete, validDatabase(generation.database),
                      validGenerationID(generation.id), name == generation.id + ".json", generation.size > 0,
                      matches(generation.sha256, #"^[0-9a-f]{64}\z"#),
                      first == nil || (first?.database == generation.database && first?.creationId == generation.creationId)
                else { return facts(.inconsistent) }
                first = generation
            }
            guard let first, try root.child(leaf).identity == folder.identity,
                  try folder.names().filter({ $0.hasSuffix(".json") }).sorted() == names,
                  try names.allSatisfy({ try folder.stamp($0) == stamps[$0] }) else { return facts(.inconsistent) }
            return facts(.generationManifests, schema: first.database, creation: first.creationId)
        }
        entry.legacySQL = (try? resolve()) ?? facts(.unavailable)
        try files.recheck(layout, leaf: entry.id, expected: entry.snapshot)
        return entry
    }
}

extension LocalStack {
    private func exportParent(_ selection: LocalArchiveDestination) throws -> ArchiveDirectory {
        let url = selection.url
        let folder = url.deletingLastPathComponent()
        guard let parent = try? ArchiveDirectory(folder, owned: false), parent.identity == selection.parent,
              SiteBackupArchive.isCanonical(folder) else { throw LocalArchiveError.destination }
        var roots = [layout.root]
        if !entryIsMissing(layout.settings) {
            guard let config = try? ArchiveDirectory(layout.config),
                  let data = try? config.data("local.json", limit: 1_048_576),
                  let settings = try? JSONDecoder().decode(Settings.self, from: data),
                  settings.sharedRoot.isFileURL else { throw LocalArchiveError.destination }
            roots.append(settings.sharedRoot)
        }
        // Also compare directory identities, including on case-insensitive volumes.
        let forbidden = try roots.compactMap { root -> ArchiveIdentity? in
            if entryIsMissing(root) { return nil }
            guard let folder = try? ArchiveDirectory(canonical(root), owned: false) else { throw LocalArchiveError.destination }
            return folder.identity
        }
        var ancestor = folder
        while true {
            var info = stat()
            guard lstat(ancestor.path, &info) == 0, !forbidden.contains(ArchiveIdentity(info)),
                  entryIsMissing(ancestor.appending(path: ".localweb-vault")) else { throw LocalArchiveError.destination }
            if ancestor.path == "/" { break }
            ancestor.deleteLastPathComponent()
        }
        var info = stat()
        if fstatat(parent.fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw LocalArchiveError.exists }
        guard errno == ENOENT else { throw LocalArchiveError.destination }
        return parent
    }

    package func exportArchiveSQL(_ entry: LocalArchiveEntry, to selection: LocalArchiveDestination,
                                  progress: (UInt64, UInt64) -> Void = { _, _ in },
                                  cancel: () -> Bool = { false }) throws {
        try withArchiveLock(mutating: true) {
            try withLocalArchiveInUse(entry.archiveID) {
                let parent = try exportParent(selection)
                let files = try reopen(entry)
                guard let stamp = files.snapshot.files[files.sql] else { throw LocalArchiveError.noSQL }
                let checked = try files.entry(layout, protection: nil, cancel: cancel)
                guard checked.integrity != .mismatch, checked.manifest == entry.manifest else { throw LocalArchiveError.invalid }
                let input = try files.directory.input(files.sql, expected: stamp)
                defer { try? input.close() }
                let temp = ".export-\(UUID()).partial"
                let output = try parent.output(temp)
                let identity = try ArchiveStamp(fd: output.fileDescriptor).identity
                var committed = false
                defer {
                    if !committed, (try? parent.stamp(temp).identity) == identity { unlinkat(parent.fd, temp, 0) }
                }
                progress(0, stamp.size)
                let digest = try archiveDigest(input, copyingTo: output, progress: { progress($0, stamp.size) }, cancel: cancel)
                guard digest.0 == stamp.size, fsync(output.fileDescriptor) == 0 else { throw LocalArchiveError.io }
                try output.close()
                let written = try parent.stamp(temp)
                guard written.identity == identity, written.size == stamp.size else { throw LocalArchiveError.changed }
                let copy = try parent.input(temp, expected: written)
                defer { try? copy.close() }
                guard try archiveDigest(copy, cancel: cancel) == digest else { throw LocalArchiveError.invalid }
                if cancel() { throw LocalArchiveError.cancelled }
                try files.recheck(layout, leaf: entry.id, expected: files.snapshot)
                _ = try exportParent(selection)
                guard try parent.stamp(temp) == written else { throw LocalArchiveError.changed }
                guard renameatx_np(parent.fd, temp, parent.fd, selection.url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                    throw errno == EEXIST ? LocalArchiveError.exists : LocalArchiveError.io
                }
                committed = true
            }
        }
    }

    package func deleteLocalArchive(_ entry: LocalArchiveEntry, confirmed: Bool) -> LocalArchiveDeletion {
        do {
            guard confirmed else { throw LocalArchiveError.confirmation }
            return try withArchiveLock(mutating: true) { deleteLocalArchiveLocked(entry) }
        } catch {
            return .stopped(error as? LocalArchiveError ?? .io, location: entry.location, removed: [], remaining: nil)
        }
    }

    // Re-open by our own generated name. A matching UUID alone is not
    // sufficient authority to re-label or retire a recovery copy.
    func resolutionArchive(_ owner: ResolutionJournal, keeping: Bool = false) throws -> LocalArchiveEntry {
        guard let name = ArchiveName(owner.archiveName),
              let identity = owner.archiveFolder,
              try FolderIdentity(layout.backups.appending(path: name.leaf)) == identity else { throw LocalArchiveError.changed }
        let files = try ArchiveFiles(parent: ArchiveDirectory(layout.backups), name: name)
        let entry = try files.entry(layout, protection: nil)
        guard var manifest = entry.manifest, manifest.operationID == owner.operationID,
              manifest.creationId == owner.oldCreationID, manifest.schema == owner.oldSchema,
              let sql = manifest.members.first(where: { $0.role == .database }),
              owner.archiveSQLHash == nil || (sql.sha256 == owner.archiveSQLHash && owner.archiveMembers == manifest.members),
              manifest.members.first(where: { $0.role == .state })?.sha256 == owner.stateHash,
              manifest.members.first(where: { $0.role == .connection })?.sha256 == owner.connectionHash,
              manifest.members.first(where: { $0.role == .pending })?.name == owner.pendingName,
              manifest.members.first(where: { $0.role == .pending })?.sha256 == owner.pendingHash,
              (owner.pendingID == nil) == (owner.pendingName == nil),
              owner.choice == .archiveAndUseNew ? manifest.purpose == .recreationResolution :
                  [.temporaryRecovery, .resolutionFailed].contains(manifest.purpose),
              try FolderIdentity(entry.location) == identity else { throw LocalArchiveError.invalid }
        if keeping, owner.choice == .deleteAndUseNew, manifest.purpose == .temporaryRecovery {
            try files.recheck(layout, leaf: name.leaf, expected: files.snapshot)
            manifest.purpose = .resolutionFailed
            let file = entry.location.appending(path: "archive.json")
            try writePrivateFile(backupJSON(manifest), to: file)
            try syncResolutionFile(file)
            try syncResolutionFile(entry.location)
            return try resolutionArchive(owner)
        }
        return entry
    }

    func deleteLocalArchiveLocked(_ entry: LocalArchiveEntry, removing owner: ResolutionJournal? = nil) -> LocalArchiveDeletion {
        var leaf = entry.id
        var removed = [String]()
        do {
            return try withLocalArchiveInUse(entry.archiveID) {
                let files = try reopen(entry)
                let current = try files.entry(layout, protection: nil)
                guard current.integrity != .mismatch, entry.manifest == current.manifest else { throw LocalArchiveError.invalid }
                var expected = files.snapshot
                func recheck() throws {
                    if let owner {
                        guard owner.choice == .deleteAndUseNew, owner.phase == .removingCopy, owner.started,
                              owner.newDBRestored, owner.failure == nil, entry.purpose == .temporaryRecovery,
                              entry.operationID == owner.operationID, entry.archiveID == owner.archiveID,
                              entry.siteID == owner.siteID, let identity = owner.archiveFolder,
                              try FolderIdentity(layout.backups.appending(path: leaf)) == identity,
                              try ResolutionJournal.read(owner.file(layout), layout: layout) == owner
                        else { throw LocalArchiveError.referenced }
                    }
                    if let reason = ArchiveReferences(layout, removing: owner).protection(files) { throw reason }
                    try files.recheck(layout, leaf: leaf, expected: expected)
                }
                try recheck()
                var intent = files.name.retiredSQL
                if files.name.retiring == nil && intent == nil {
                    let token = owner?.archiveID ?? UUID()
                    let retiring = ".retiring-\(token)"
                    let original = expected.files[leaf]
                    let digest = try original.map { try archiveDigest(files.parent.input(leaf, expected: $0)) }
                    if files.name.single, let original, let digest {
                        intent = RetiringSQL(token: token, original: leaf, parent: expected.parent,
                                             identity: original.identity, mode: original.mode, size: original.size, sha256: digest.1)
                        try intent?.install(layout)
                    }
                    do {
                        if let intent {
                            try intent.syncAndVerify(layout)
                            #if DEBUG
                            backupCheckpoint?("archiveIntentSaved")
                            #endif
                        }
                        try recheck()
                        guard renameatx_np(files.parent.fd, leaf, files.parent.fd, retiring, UInt32(RENAME_EXCL)) == 0 else {
                            throw LocalArchiveError.io
                        }
                    } catch {
                        try intent?.remove(layout, in: files.parent)
                        throw error
                    }
                    leaf = retiring
                    #if DEBUG
                    backupCheckpoint?("archiveRetired")
                    #endif
                    if files.name.single {
                        // Rename may update ctime. Re-bind only the same inode, mode and bytes.
                        let moved = try files.parent.stamp(leaf)
                        guard let original, let digest, moved.identity == original.identity, moved.mode == original.mode,
                              moved.size == original.size,
                              try archiveDigest(files.parent.input(leaf, expected: moved)) == digest
                        else { throw LocalArchiveError.changed }
                        expected.files = [leaf: moved]
                    }
                    try recheck()
                }
                let order = expected.files.keys.sorted {
                    func rank(_ name: String) -> Int { name == files.sql ? 2 : name == "archive.json" ? 1 : 0 }
                    return (rank($0), $0) < (rank($1), $1)
                }
                for member in order {
                    try recheck()
                    guard try files.directory.stamp(member) == expected.files[member],
                          unlinkat(files.directory.fd, member, 0) == 0 else { throw LocalArchiveError.io }
                    removed.append(member)
                    expected.files[member] = nil
                    #if DEBUG
                    backupCheckpoint?("archiveMemberRemoved")
                    #endif
                }
                if let intent {
                    try syncResolutionFile(layout.backups)
                    try intent.remove(layout, in: files.parent)
                }
                if !files.name.single {
                    try recheck()
                    guard unlinkat(files.parent.fd, leaf, AT_REMOVEDIR) == 0 else { throw LocalArchiveError.io }
                    if let copy = files.name.retiring {
                        let file = RetiringCopy.file(layout, copy.archive)
                        if (try? decodeUniqueRecord(RetiringCopy.self, from: file)) == copy { unlink(file.path) }
                    }
                }
                return .deleted
            }
        } catch {
            var remaining: [String]?
            // Even a changed member set can be reported if the original
            // directory is still there. Never enumerate a replacement.
            if let parent = try? ArchiveDirectory(layout.backups), parent.identity == entry.snapshot.parent {
                if let expected = entry.snapshot.folder {
                    if let folder = try? parent.child(leaf), folder.identity == expected {
                        remaining = try? folder.names().sorted()
                    }
                } else if (try? parent.stamp(leaf).identity) == entry.snapshot.files[entry.id]?.identity {
                    remaining = [leaf]
                }
            }
            return .stopped(error as? LocalArchiveError ?? .io, location: layout.backups.appending(path: leaf),
                            removed: removed, remaining: remaining)
        }
    }
}

// Used only under the local operation lock. Reserve archive.json up front so
// an interrupted new archive cannot be mistaken for a complete legacy copy.
final class LocalArchiveWriter {
    private let name: ArchiveName
    private let layout: Layout
    private let parent: ArchiveDirectory
    private let directory: ArchiveDirectory
    private let record: FileHandle
    private var members = [LocalArchiveManifest.Member]()
    private var verified: ArchiveFiles?
    let url: URL

    init(layout: Layout, site: String, id: UUID) throws {
        guard let name = ArchiveName("detached-\(site)-\(id)") else { throw LocalArchiveError.invalid }
        self.name = name
        self.layout = layout
        parent = try ArchiveDirectory(layout.backups)
        url = layout.backups.appending(path: name.leaf)
        guard mkdirat(parent.fd, name.leaf, 0o700) == 0 else { throw LocalArchiveError.io }
        directory = try parent.child(name.leaf)
        try requirePrivateFile(url, mode: 0o700, type: S_IFDIR)
        record = try directory.output("archive.json")
    }

    func dump(_ site: Site, with db: Database) throws -> URL {
        let partial = ".database.sql.partial"
        let temporary = url.appending(path: partial)
        try db.dump(site, to: temporary, live: true, asAdministrator: true)
        let stamp = try directory.stamp(partial)
        defer {
            if (try? directory.stamp(partial)) == stamp { unlinkat(directory.fd, partial, 0) }
        }
        try checkDumpTrailer(temporary)
        let file = try directory.input(partial, expected: stamp)
        defer { try? file.close() }
        guard fsync(file.fileDescriptor) == 0 else { throw LocalArchiveError.io }
        let digest = try archiveDigest(file)
        guard digest.0 == stamp.size, try directory.stamp(partial) == stamp,
              renameatx_np(directory.fd, partial, directory.fd, "database.sql", UInt32(RENAME_EXCL)) == 0 else {
            throw LocalArchiveError.invalid
        }
        members.append(.init(name: "database.sql", role: .database, bytes: digest.0, sha256: digest.1))
        return url.appending(path: "database.sql")
    }

    func copy(_ source: URL, expectedHash: String) throws {
        let leaf = source.lastPathComponent == "archive.json" ? LocalArchiveManifest.stateName(name.site) : source.lastPathComponent
        guard let role = LocalArchiveManifest.role(leaf, site: name.site) else { throw LocalArchiveError.invalid }
        let input = try SiteBackupArchive.input(source)
        defer { try? input.close() }
        let output = try directory.output(leaf)
        let digest = try archiveDigest(input, copyingTo: output)
        guard digest.1 == expectedHash, fsync(output.fileDescriptor) == 0 else {
            throw LocalWebError(StoredMessage("localArchive.cannot-verify-archived-files"))
        }
        try output.close()
        members.append(.init(name: leaf, role: role, bytes: digest.0, sha256: digest.1))
    }

    func seal(purpose: LocalArchivePurpose, operationID: UUID?, creationId: UUID?, schema: String?,
              generation: String?, unsaved: Bool?, pending: Bool?) throws {
        let manifest = LocalArchiveManifest(formatVersion: 1, archiveID: name.uuid, operationID: operationID,
            purpose: purpose, createdAt: Date(), siteID: name.site, creationId: creationId,
            schema: schema.flatMap { validDatabase($0) ? $0 : nil },
            appliedGeneration: generation.flatMap { validGenerationID($0) ? $0 : nil },
            unsaved: unsaved, pending: pending, members: members, sealed: true)
        try record.write(contentsOf: backupJSON(manifest))
        guard fsync(record.fileDescriptor) == 0 else { throw LocalArchiveError.io }
        try record.close()
        let files = try ArchiveFiles(parent: parent, name: name)
        // Re-read all final names, including the SQL after its exclusive move.
        guard files.directory.identity == directory.identity, files.snapshot.files.values.allSatisfy({ $0.mode == 0o600 }),
              try files.entry(layout, protection: nil).manifest == manifest,
              fsync(directory.fd) == 0, fsync(parent.fd) == 0 else { throw LocalArchiveError.invalid }
        verified = files
    }

    func recheck() throws {
        guard let verified else { throw LocalArchiveError.invalid }
        try verified.recheck(layout, leaf: name.leaf, expected: verified.snapshot)
    }
}
