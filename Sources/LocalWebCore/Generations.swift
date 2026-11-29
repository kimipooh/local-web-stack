import CryptoKit
import Darwin
import Foundation

struct Generation: Codable {
    let site: String
    let database: String
    let id: String
    let parent: String?
    let sha256: String
    let size: UInt64
    let createdAt: Date
    let host: String
    let product: String
    let version: String
    let appVersion: String
    let complete: Bool
    var collation: String?
    var supersedes: [String]?

    var creationId: UUID?

    var predecessors: [String] {
        [parent].compactMap { $0 } + (supersedes ?? [])
    }

    func matchesPublication(_ other: Generation) -> Bool {
        site == other.site && database == other.database && id == other.id && size == other.size
            && sha256 == other.sha256 && parent == other.parent && supersedes == other.supersedes
    }
}

struct GenerationState: Codable {
    var generation: String?
    var unsaved = false
    var selectedHistory: String?
    var pending: Generation?
    var pendingWhilePublished: Bool?
    var creationId: UUID?
    var database: String?
}

private struct ForeignGeneration: MessageError {
    let message = StoredMessage("generations.generation-belongs-another-creation-id")
}

struct GenerationHistory {
    var hasForeignGenerations = false
    var records: [String: Generation] = [:]
    var issueMessages: [StoredMessage] = []
    var issues: [String] { issueMessages.map(\.display) }

    var heads: [String] {
        Set(records.keys).subtracting(records.values.flatMap(\.predecessors)).sorted()
    }

    var fingerprint: String {
        let values = records.keys.sorted().compactMap { id in
            records[id].map { record in
                let superseded = record.supersedes ?? []
                let suffix = superseded.isEmpty ? "" : ":" + superseded.sorted().joined(separator: ",")
                return "\(id):\(record.parent ?? ""):\(record.sha256)\(suffix)"
            }
        }
        return SHA256.hash(data: Data(values.joined(separator: "\n").utf8)).description
    }

    mutating func checkAncestry() {
        for id in records.keys.sorted() {
            var visited: Set<String> = []
            var next: String? = id
            while let current = next {
                guard let record = records[current], visited.insert(current).inserted else {
                    issueMessages.append(StoredMessage("generations.parent-generation-missing-or-history-contains-cycle", String(describing: id)))
                    break
                }
                next = record.parent
            }
            for target in records[id]?.supersedes ?? [] {
                if records[target] == nil || visited.contains(target) {
                    issueMessages.append(StoredMessage("generations.invalid-supersedes-reference", String(describing: id), String(describing: target)))
                }
            }
        }
        guard issues.isEmpty else { return }

        // Remove heads successively. A cycle across parent and supersedes links has no removable head.
        var references = [String: Int]()
        for target in records.values.flatMap(\.predecessors) {
            references[target, default: 0] += 1
        }
        var remainingHeads = heads
        var removed = 0
        while let id = remainingHeads.popLast(), let record = records[id] {
            removed += 1
            for target in record.predecessors {
                references[target, default: 0] -= 1
                if references[target] == 0 { remainingHeads.append(target) }
            }
        }
        if removed != records.count { issueMessages.append(StoredMessage("generations.history-contains-cycle-involving-supersedes")) }
    }

    func supersededHeads(for state: GenerationState) -> [String] {
        guard issues.isEmpty, heads.count > 1,
              let selected = state.generation, records[selected] != nil,
              state.selectedHistory == fingerprint else { return [] }
        return heads.filter { $0 != selected }
    }

    func checkSnapshot(state: GenerationState, supersedes: [String]) throws {
        guard issues.isEmpty else { throw LocalWebError(issueMessages.joinedForDisplay) }
        if let local = state.generation, records[local] == nil {
            throw LocalWebError(StoredMessage("generations.local-generation-missing-from-shared-history"))
        }
        let otherHeads = heads.filter { $0 != state.generation }
        guard otherHeads.isEmpty || (state.generation != nil && Set(otherHeads) == Set(supersedes)) else {
            throw LocalWebError(StoredMessage(heads.count > 1 ? "generations.generation-history-has-branched" : "generations.newer-generation-from-another-mac-available"))
        }
    }

    enum Decision: Equatable {
        case local, restore(String), blocked(StoredMessage)
    }

    func decision(_ state: GenerationState, databaseExists: Bool) -> Decision {
        if !issues.isEmpty { return .blocked(issueMessages.joinedForDisplay) }
        if let local = state.generation, records[local] != nil, databaseExists,
           state.selectedHistory == fingerprint { return .local }
        if heads.count > 1 { return .blocked(StoredMessage("generations.generation-history-has-branched")) }
        if let local = state.generation, records[local] == nil {
            return .blocked(StoredMessage("generations.local-generation-missing-from-shared-history"))
        }
        guard let head = heads.first else { return .local }
        if state.generation == head, databaseExists { return .local }
        if state.unsaved {
            return .blocked(StoredMessage("generations.there-are-unsaved-local-changes"))
        }
        if databaseExists, state.generation == nil {
            return .blocked(StoredMessage("generations.generation-existing-local-database-unknown"))
        }
        // A valid history with one head connects every saved generation through its predecessors.
        return .restore(head)
    }
}

func fileDigest(_ url: URL) throws -> (size: UInt64, sha256: String) {
    let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard flags.isRegularFile == true, flags.isSymbolicLink != true else {
        throw LocalWebError(StoredMessage("generations.cannot-read-regular-file"))
    }
    let file = try FileHandle(forReadingFrom: url)
    var sha = SHA256()
    var size: UInt64 = 0
    while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
        size += UInt64(data.count)
        sha.update(data: data)
    }
    return (size, sha.finalize().map { String(format: "%02x", $0) }.joined())
}

struct GenerationStore {
    let site: Site
    let settings: Settings
    let layout: Layout

    var folder: URL { settings.dumps.appending(path: site.id) }
    var stateFile: URL { layout.state.appending(path: "\(site.id).json") }

    func state() throws -> GenerationState {
        guard fs.fileExists(atPath: stateFile.path) else { return GenerationState() }
        return try decode(GenerationState.self, from: stateFile)
    }

    func write(_ state: GenerationState) throws {
        var tagged = state
        tagged.creationId = site.creationId
        tagged.database = site.database
        if tagged.pending?.creationId == nil { tagged.pending?.creationId = site.creationId }
        try encode(tagged, to: stateFile)
    }

    func requireCurrentRegistration() throws {
        let registry = try SiteRegistry(settings, allowSharedDatabase: true)
        guard let current = registry.sites.first(where: { $0.id == site.id }),
              current.creationId == site.creationId, current.database == site.database,
              current.path == site.path else { throw CreationMismatch() }
    }

    // Read just the ownership fields, including older pending references without a digest.
    struct Ownership: Decodable {
        struct Pending: Decodable {
            let id: String
            let site: String
            let database: String
            let creationId: UUID?
            let parent: String?
        }
        let creationId: UUID?
        let generation: String?
        let database: String?
        let pending: Pending?
    }

    static func connectionDatabase(_ url: URL) throws -> String {
        _ = try fileDigest(url)
        let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func field(_ key: String) -> String? {
            let prefix = "'\(key)' => '"
            let names = lines.filter { $0.hasPrefix(prefix) && $0.hasSuffix("',") }
            return names.count == 1 ? String(names[0].dropFirst(prefix.count).dropLast(2)) : nil
        }
        guard let name = field("database"), validDatabase(name), field("user") == name else {
            throw LocalWebError(StoredMessage("generations.cannot-verify-database-account-connection-settings", String(describing: url.path)))
        }
        return name
    }

    func otherLocalSiteUses(_ database: String) throws -> Bool {
        for name in try fs.contentsOfDirectory(atPath: layout.state.path)
            where name != stateFile.lastPathComponent && matches(name, #"^[a-z][a-z0-9_-]{0,31}\.json\z"#) {
            let owner = try decode(Ownership.self, from: layout.state.appending(path: name))
            if owner.database == database || owner.pending?.database == database { return true }
        }
        for name in try fs.contentsOfDirectory(atPath: layout.config.path)
            where name.hasPrefix("db-") && name.hasSuffix(".php") && name != siteConfig(site.id, layout: layout).lastPathComponent {
            if try Self.connectionDatabase(layout.config.appending(path: name)) == database { return true }
        }
        return false
    }

    func checkOwnership(databaseExists: () throws -> Bool) throws {
        if site.database == nil, !entryIsMissing(stateFile) || !entryIsMissing(siteConfig(site.id, layout: layout)) {
            throw CreationMismatch()
        }
        let metadata: Ownership?
        if entryIsMissing(stateFile) { metadata = nil }
        else {
            guard let decoded = try? decode(Ownership.self, from: stateFile) else { throw CreationMismatch() }
            metadata = decoded
        }
        if let db = metadata?.database, db != site.database { throw CreationMismatch() }
        if let id = metadata?.creationId, id != site.creationId { throw CreationMismatch() }
        if let pending = metadata?.pending {
            try requireExclusivePending(pending.id, excludingOwnState: true)
            guard pending.site == site.id, pending.database == site.database,
                  UUID(uuidString: pending.id) != nil,
                  pending.creationId == nil || pending.creationId == site.creationId else { throw CreationMismatch() }
        }
        if let metadata, metadata.creationId != nil,
           metadata.pending == nil || metadata.pending?.creationId != nil { return }
        if metadata == nil, try !databaseExists(), entryIsMissing(siteConfig(site.id, layout: layout)) { return }

        let history = try scan(resuming: (try? state())?.pending)
        if let draft = (try? state())?.pending, let published = history.records[draft.id],
           published.matchesPublication(draft), metadata?.generation == draft.parent,
           let digest = try? fileDigest(staged(draft.id)), digest.size == draft.size, digest.sha256 == draft.sha256 {
            return
        }
        func hasOrigin(_ generation: String?) -> Bool {
            generation.flatMap { history.records[$0] } != nil
        }
        guard (metadata?.creationId != nil || hasOrigin(metadata?.generation)),
              metadata?.pending == nil || metadata?.pending?.creationId != nil || hasOrigin(metadata?.pending?.parent)
        else { throw CreationMismatch() }
    }

    func ownedState(databaseExists: () throws -> Bool) throws -> GenerationState {
        try requireCurrentRegistration()
        try checkOwnership(databaseExists: databaseExists)
        var value = try state()
        if !entryIsMissing(stateFile), value.creationId == nil || (value.pending != nil && value.pending?.creationId == nil) {
            value.creationId = site.creationId
            value.database = site.database
            value.pending?.creationId = site.creationId
            try requireCurrentRegistration()
            try write(value)
        }
        return value
    }

    func archive(_ id: String) -> URL { folder.appending(path: "\(id).sql.gz") }

    func isFinderMetadata(_ name: String) throws -> Bool {
        guard [".DS_Store", ".localized", "Icon\r"].contains(name) || name.hasPrefix("._") else { return false }
        let url = folder.appending(path: name)
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { return false }
        guard name.hasPrefix("._") else { return true }
        // An AppleDouble sidecar can arrive even when its data fork has moved.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 4) == Data([0, 5, 0x16, 7])
    }

    func scan(resuming pending: Generation? = nil) throws -> GenerationHistory {
        try requireRealDirectory(settings.dumps, mayBeMissing: true)
        try requireRealDirectory(folder, mayBeMissing: true)
        guard fs.fileExists(atPath: folder.path) else { return GenerationHistory() }
        let names = try fs.contentsOfDirectory(atPath: folder.path).filter { try !isFinderMetadata($0) }
        let manifests = Set(names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) })
        let archives = Set(names.filter { $0.hasSuffix(".sql.gz") }.map { String($0.dropLast(7)) })
        var history = GenerationHistory()
        for id in archives.union(manifests).sorted() {
            if let pending, id == pending.id, !manifests.contains(id), archives.contains(id),
               let digest = try? fileDigest(archive(id)), digest.size == pending.size, digest.sha256 == pending.sha256 {
                continue
            }
            guard archives.contains(id), manifests.contains(id) else {
                history.issueMessages.append(StoredMessage("generations.sync-incomplete", String(describing: id)))
                continue
            }
            do { history.records[id] = try verified(id) }
            catch is ForeignGeneration { history.hasForeignGenerations = true }
            catch { history.issueMessages.append(.joined([.text(id), StoredMessage(error)], separator: ": ")) }
        }
        history.checkAncestry()
        return history
    }

    func verified(_ id: String, copy: URL? = nil, in archivedFolder: URL? = nil) throws -> Generation {
        let folder = archivedFolder ?? self.folder
        guard matches(id, #"^[A-Za-z0-9][A-Za-z0-9_-]{0,79}\z"#) else {
            throw LocalWebError(StoredMessage("generations.invalid-generation-id"))
        }
        try requireRealDirectory(settings.dumps)
        try requireRealDirectory(folder)
        let manifest = folder.appending(path: "\(id).json")
        let info = try manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let generation = try? decode(Generation.self, from: manifest),
              generation.id == id, generation.site == site.id else { throw LocalWebError(StoredMessage("generations.inconsistent-manifest")) }
        guard site.accepts(generation.creationId) else { throw ForeignGeneration() }
        guard generation.database == site.database, generation.complete, generation.parent != id, generation.size > 0,
              matches(generation.sha256, #"^[0-9a-f]{64}\z"#),
              generation.collation.map({ matches($0, #"^[a-zA-Z0-9_]+\z"#) }) ?? true else {
            throw LocalWebError(StoredMessage("generations.inconsistent-manifest"))
        }
        let source = folder.appending(path: "\(id).sql.gz")
        if let copy { try fs.copyItem(at: source, to: copy) }
        let digest = try fileDigest(copy ?? source)
        guard digest.size == generation.size, digest.sha256 == generation.sha256 else {
            throw LocalWebError(StoredMessage("generations.dump-s-size-or-sha-256-does"))
        }
        return generation
    }

    func draft(_ sql: URL, parent: String?, supersedes: [String], database: Database) throws -> Generation {
        guard let schema = site.database else { throw LocalWebError(StoredMessage("generations.specify-site-that-uses-database")) }
        let id = UUID().uuidString.lowercased()
        let packed = staged(id)
        try checkDumpTrailer(sql)
        let gzip = URL(fileURLWithPath: "/usr/bin/gzip")
        do {
            guard command(gzip, ["-c", sql.path], timeout: 120, outputFile: packed).ok,
                  command(gzip, ["-t", packed.path], timeout: 120).ok else {
                throw LocalWebError(StoredMessage("generations.cannot-compress-or-verify-gzip-dump"))
            }
            let digest = try fileDigest(packed)
            return Generation(site: site.id, database: schema, id: id, parent: parent,
                              sha256: digest.sha256, size: digest.size, createdAt: Date(),
                              host: Host.current().localizedName ?? "Mac",
                              product: "MariaDB", version: try database.serverValue("SELECT VERSION()"),
                              appVersion: LocalStack.version, complete: true,
                              collation: try database.serverValue("""
                                  SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA
                                  WHERE SCHEMA_NAME = '\(schema)'
                                  """),
                              supersedes: supersedes.isEmpty ? nil : supersedes, creationId: site.creationId)
        } catch {
            try? removeIfPresent(packed)
            throw error
        }
    }

    func staged(_ id: String) -> URL { layout.staging.appending(path: "\(id).sql.gz") }

    // Deletion can also encounter older local state with no recorded digest.
    // Published manifests and the save/restore path retain their full validation.
    func pendingDumpForDeletion() throws -> URL? {
        struct Reference: Decodable {
            let id: String
            let site: String
            let database: String
            let size: UInt64?
            let sha256: String?
        }
        struct State: Decodable { let pending: Reference? }
        guard !entryIsMissing(stateFile),
              let pending = try decode(State.self, from: stateFile).pending else { return nil }
        guard pending.site == site.id, pending.database == site.database,
              let uuid = UUID(uuidString: pending.id) else {
            throw LocalWebError(StoredMessage("generations.pending-dump-s-site-database-name-or"))
        }
        try requireExclusivePending(uuid.uuidString, excludingOwnState: true)
        let dump = staged(pending.id)
        var info = stat()
        guard lstat(dump.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              pending.size.map({ $0 == UInt64(info.st_size) }) ?? true else {
            throw LocalWebError(StoredMessage("generations.pending-dump-s-format-or-size-does"))
        }
        if let sha = pending.sha256, try fileDigest(dump).sha256 != sha {
            throw LocalWebError(StoredMessage("generations.pending-dump-s-sha-256-does-not"))
        }
        return dump
    }

    func requireExclusivePending(_ id: String, excludingOwnState: Bool) throws {
        if try pendingIsReferenced(id, excludingOwnState: excludingOwnState) {
            throw CreationMismatch(StoredMessage("generations.another-site-references-same-pending-dump"))
        }
    }

    func pendingIsReferenced(_ id: String, excludingOwnState: Bool) throws -> Bool {
        struct Ref: Decodable { let id: String }
        struct State: Decodable { let pending: Ref? }
        guard let uuid = UUID(uuidString: id) else { throw CreationMismatch() }
        for name in try fs.contentsOfDirectory(atPath: layout.state.path)
            where matches(name, #"^[a-z][a-z0-9_-]{0,31}\.json\z"#) {
            if excludingOwnState && name == stateFile.lastPathComponent { continue }
            if let ref = try decode(State.self, from: layout.state.appending(path: name)).pending,
               UUID(uuidString: ref.id) == uuid {
                return true
            }
        }
        return false
    }

    func publish(_ pending: Generation) throws {
        let id = pending.id
        try requireCurrentRegistration()
        guard site.accepts(pending.creationId), matches(id, #"^[a-f0-9-]{36}\z"#), pending.site == site.id, pending.database == site.database else {
            throw LocalWebError(StoredMessage("generations.local-state-pending-generation-invalid"))
        }
        let history = try scan(resuming: pending)
        guard history.issues.isEmpty else { throw LocalWebError(history.issueMessages.joinedForDisplay) }
        guard pending.predecessors.allSatisfy({ history.records[$0] != nil }) else {
            throw LocalWebError(StoredMessage("generations.source-generation-missing-from-shared-history-this"))
        }
        try requireRealDirectory(settings.dumps)
        try requireRealDirectory(folder, mayBeMissing: true)
        try directory(folder)
        let final = archive(id)
        let manifest = folder.appending(path: "\(id).json")
        if fs.fileExists(atPath: manifest.path) {
            let existing = try verified(id)
            guard existing.matchesPublication(pending) else {
                throw LocalWebError(StoredMessage("generations.different-generation-exists-at-publish-destination"))
            }
            return
        }
        func check(_ url: URL) throws {
            let digest = try fileDigest(url)
            guard digest.size == pending.size, digest.sha256 == pending.sha256 else {
                throw LocalWebError(StoredMessage("generations.dump-verification-failed-before-publishing"))
            }
        }
        if !fs.fileExists(atPath: final.path) {
            let temporary = folder.appending(path: ".\(id)-\(UUID().uuidString).upload")
            defer { try? removeIfPresent(temporary) }
            try fs.copyItem(at: staged(id), to: temporary)
            try check(temporary)
            try fs.moveItem(at: temporary, to: final)
        }
        try check(final)
        try requireCurrentRegistration()
        try encode(pending, to: manifest)
    }
}

func checkDumpTrailer(_ sql: URL) throws {
    let file = try FileHandle(forReadingFrom: sql)
    let size = try file.seekToEnd()
    try file.seek(toOffset: size > 4096 ? size - 4096 : 0)
    let tail = String(decoding: try file.readToEnd() ?? Data(), as: UTF8.self)
    guard tail.split(whereSeparator: \.isNewline).last?.hasPrefix("-- Dump completed") == true else {
        throw LocalWebError(StoredMessage("generations.dump-missing-its-completion-line"))
    }
}
