import Darwin
import Foundation

// sites.json is a top-level array. Keep the JSON rows alongside their typed views.
struct SiteRegistry {
    enum Change {
        case identify(UUID, matching: Data)
        case add(Data)
        case setPHP(String, matching: Data)
        case remove(Data)
        case restore(Data, at: Int, undoing: DeletionRecord? = nil)
    }

    private let snapshot: Data
    private let htdocs: URL
    var digest: String { SiteBackupArchive.digest(snapshot) }

    static func checked(_ settings: Settings, allowSharedDatabase: Bool = false) throws -> SiteRegistry {
        let input = try SiteBackupArchive.input(settings.sites)
        defer { try? input.close() }
        let bytes = try input.readToEnd() ?? Data()
        try requireUniqueJSONKeys(bytes)
        return try SiteRegistry(settings, snapshot: bytes, allowSharedDatabase: allowSharedDatabase)
    }

    private var rows: [Data]
    let sites: [Site]

    private let supportedRows: [Int]
    private let unsupportedRows: [String: (kind: String, index: Int)]

    init(_ settings: Settings, allowSharedDatabase: Bool = false) throws {
        try self.init(settings, snapshot: Data(contentsOf: settings.sites), allowSharedDatabase: allowSharedDatabase)
    }

    // Read-only view for readmission. A symlink at one site must not prevent
    // checking the others. Keep normal registration and mutation reads strict.
    static func forPublication(_ settings: Settings, allowSharedDatabase: Bool = false) throws -> SiteRegistry {
        let data = try Data(contentsOf: settings.sites)
        try requireUniqueJSONKeys(data)
        return try SiteRegistry(settings, snapshot: data, allowSharedDatabase: allowSharedDatabase, omittingUnsafeRoots: true)
    }

    init(_ settings: Settings, snapshot: Data, allowSharedDatabase: Bool = false) throws {
        try self.init(settings, snapshot: snapshot, allowSharedDatabase: allowSharedDatabase, omittingUnsafeRoots: false)
    }

    private init(_ settings: Settings, snapshot: Data, allowSharedDatabase: Bool, omittingUnsafeRoots: Bool) throws {
        self.snapshot = snapshot
        htdocs = settings.htdocs
        let decoded = try Self.classify(snapshot, in: settings, allowSharedDatabase: allowSharedDatabase,
                                        omittingUnsafeRoots: omittingUnsafeRoots)
        sites = decoded.sites
        rows = decoded.rows
        supportedRows = decoded.supportedRows
        unsupportedRows = decoded.unsupportedRows
    }

    private struct RowHeader: Decodable {
        let id: String
        let kind: String
        let hasRedmineMetadata: Bool

        private enum CodingKeys: String, CodingKey { case id, kind, redmine }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            kind = try fields.decode(String.self, forKey: .kind)
            hasRedmineMetadata = try fields.contains(.redmine) && !fields.decodeNil(forKey: .redmine)
        }
    }

    // Keep the original key for lookups and implicit database names.
    private static func displayID(_ id: String, index: Int) -> String {
        matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) ? id : "#\(index + 1)"
    }

    private static func classify(_ data: Data, in settings: Settings, allowSharedDatabase: Bool, omittingUnsafeRoots: Bool = false) throws
        -> (sites: [Site], rows: [Data], supportedRows: [Int], unsupportedRows: [String: (kind: String, index: Int)]) {
        let decoder = JSONDecoder()
        let headers = try decoder.decode([RowHeader].self, from: data)
        let rows = try rawRows(data)
        guard headers.count == rows.count else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
        }
        var sites: [Site] = []
        var supportedRows: [Int] = []
        var unsupportedRows: [String: (kind: String, index: Int)] = [:]
        var ids = Set<String>()
        for (index, header) in headers.enumerated() {
            guard !header.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !header.kind.isEmpty else {
                throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
            }
            guard ids.insert(header.id).inserted else {
                throw LocalWebError(StoredMessage("siteRegistry.duplicate-site-id", displayID(header.id, index: index)))
            }
            if SiteKind(rawValue: header.kind) != nil {
                guard !header.hasRedmineMetadata else {
                    throw LocalWebError(StoredMessage("model.invalid-site-definition", header.id))
                }
                sites.append(try decoder.decode(Site.self, from: rows[index]))
                supportedRows.append(index)
            } else {
                unsupportedRows[header.id] = (header.kind, index)
            }
        }
        let valid = try checkedSites(sites, in: settings, allowSharedDatabase: allowSharedDatabase,
                                     omittingUnsafeRoots: omittingUnsafeRoots)
        if valid.count != sites.count {
            let ids = Set(valid.map(\.id))
            supportedRows = supportedRows.filter { ids.contains(headers[$0].id) }
        }
        return (valid, rows, supportedRows, unsupportedRows)
    }

    // JSONDecoder validates the array. Preserve the original objects so writes
    // never round unmodeled numbers or re-encode a registration from another app.
    private static func rawRows(_ data: Data) throws -> [Data] {
        var utf8 = data
        if let first = data.first, first == 0 || first == 0xFF || first == 0xFE || data.dropFirst().first == 0 {
            let encoding: String.Encoding
            if data.starts(with: [0xFF, 0xFE, 0, 0]) || data.starts(with: [0, 0, 0xFE, 0xFF]) { encoding = .utf32 }
            else if first == 0xFF || first == 0xFE { encoding = .utf16 }
            else if first == 0 { encoding = data.dropFirst().first == 0 ? .utf32BigEndian : .utf16BigEndian }
            else { encoding = data.dropFirst(2).prefix(2).elementsEqual([0, 0]) ? .utf32LittleEndian : .utf16LittleEndian }
            guard let decoded = String(data: data, encoding: encoding) else {
                throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
            }
            utf8 = Data(decoded.utf8)
        }
        var rows: [Data] = []
        var depth = 0
        var rowStart = utf8.startIndex
        var stringStart: Data.Index?
        var escaped = false
        var expectingKey = false
        var headerKeys = Set<String>()
        for index in utf8.indices {
            let byte = utf8[index]
            if let start = stringStart {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 {
                    stringStart = nil
                    if expectingKey && depth == 2 {
                        let key = try JSONDecoder().decode(String.self, from: utf8[start...index])
                        if key == "id" || key == "kind", !headerKeys.insert(key).inserted {
                            throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
                        }
                        expectingKey = false
                    }
                }
                continue
            }
            switch byte {
            case 0x22: stringStart = index
            case 0x7B, 0x5B: // object or array
                if depth == 1 {
                    rowStart = index
                    headerKeys.removeAll()
                    expectingKey = true
                }
                depth += 1
            case 0x7D, 0x5D:
                depth -= 1
                if depth == 1 { rows.append(Data(utf8[rowStart...index])) }
            case 0x2C where depth == 2: expectingKey = true
            default: break
            }
        }
        return rows
    }

    private func serialized() -> Data {
        var data = Data("[\n".utf8)
        for (index, row) in rows.enumerated() {
            if index > 0 { data.append(contentsOf: ",\n".utf8) }
            data.append(row)
        }
        data.append(contentsOf: "\n]".utf8)
        return data
    }

    private static func admittedRow(_ data: Data, id: String) throws -> Data {
        let header = try JSONDecoder().decode(RowHeader.self, from: data)
        guard header.id == id, SiteKind(rawValue: header.kind) != nil else { throw CreationMismatch() }
        return data
    }

    func unsupportedRegistrationBlocker(for site: Site, schemas: Set<String>, duplicating: Bool = false) -> StartBlocker? {
        guard !unsupportedRows.isEmpty else { return nil }
        func referencesSchema(_ value: Any) -> Bool {
            if let text = value as? String { return schemas.contains(text.lowercased()) }
            if let array = value as? [Any] { return array.contains(where: referencesSchema) }
            if let object = value as? [String: Any] { return object.values.contains(where: referencesSchema) }
            return false
        }

        // Compare ancestors only if their remaining components also overlap.
        // Sharing an ordinary parent (for example group/a and group/b) is fine.
        func ancestors(_ parts: [Substring]) -> [(dev_t, ino_t, String)]? {
            var result: [(dev_t, ino_t, String)] = []
            var location = htdocs
            for (index, part) in ([htdocs.lastPathComponent[...]] + parts).enumerated() {
                if index > 0 { location.append(path: String(part)) }
                var info = stat()
                if lstat(location.path, &info) != 0 {
                    if errno == ENOENT && index > 0 { break }
                    return nil
                }
                let directory = info.st_mode & S_IFMT == S_IFDIR
                guard directory || (index == parts.count && info.st_mode & S_IFMT == S_IFREG),
                      access(location.path, directory ? R_OK | X_OK : R_OK) == 0 else { return nil }
                if index > 0 { result.append((info.st_dev, info.st_ino, parts.dropFirst(index).joined(separator: "/"))) }
            }
            return result
        }
        let target = ancestors(site.path.split(separator: "/"))
        for (id, entry) in unsupportedRows.sorted(by: { $0.value.index < $1.value.index }) {
            let label = Self.displayID(id, index: entry.index)
            guard let row = try? Self.row(from: rows[entry.index]) else { return .unrecognizedRegistration(label) }
            if referencesSchema(row) || referencesSchema("lw_\(id)") { return .sharedDatabase }
            // Local duplication also supports legacy ID reservations with no resource fields.
            // requireUnusedID and the schema check above still apply to those rows.
            if duplicating, row["path"] == nil, row["database"] == nil,
               !row.values.contains(where: { $0 is [String: Any] || $0 is [Any] }) { continue }
            guard let path = row["path"] as? String else { return .unrecognizedRegistration(label) }
            let parts = path.split(separator: "/").filter { $0 != "." }
            guard !path.hasPrefix("/"), !path.utf8.contains(0), !parts.isEmpty, !parts.contains(".."),
                  let target, let peer = ancestors(parts) else { return .unrecognizedRegistration(label) }
            if deletionPathsOverlap(parts.joined(separator: "/"), site.path, caseSensitive: false) ||
                peer.contains(where: { a in target.contains { b in
                    a.0 == b.0 && a.1 == b.1 && (a.2.isEmpty || b.2.isEmpty ||
                        deletionPathsOverlap(a.2, b.2, caseSensitive: false))
                } }) {
                return .sharedFolder(label)
            }
            guard row["database"] is String || row["database"] is NSNull else { return .unrecognizedRegistration(label) }
        }
        return nil
    }

    func isReserved(_ id: String) -> Bool { unsupportedRows[id] != nil }

    func requireSupportedID(_ id: String) throws {
        guard let entry = unsupportedRows[id] else { return }
        let key = entry.kind == "redmine" ? "siteRegistry.legacy-redmine-id" : "siteRegistry.unsupported-id"
        throw LocalWebError(StoredMessage(key, Self.displayID(id, index: entry.index)))
    }

    // An interrupted legacy import can own an ID before it publishes a row.
    // Do not use this for lookup, identification, editing or removal.
    static func requireNoLegacyData(_ id: String, in settings: Settings, layout: Layout?) throws {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else {
            throw LocalWebError(StoredMessage("model.invalid-site-definition", id))
        }
        var paths = [settings.dumps.appending(path: ".redmine/" + id)]
        if let layout {
            paths += ["redmine/" + id, "redmine-import/" + id, "redmine-unregistration/" + id + ".json"]
                .map { layout.root.appending(path: $0) }
        }
        guard paths.allSatisfy(entryIsMissing) else {
            throw LocalWebError(StoredMessage("siteRegistry.legacy-redmine-id", id))
        }
    }

    func requireUnusedID(_ id: String) throws {
        try requireSupportedID(id)
        guard !sites.contains(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("siteRegistry.duplicate-site-id", id))
        }
    }

    static func initialize(in settings: Settings) throws {
        let root = settings.sharedRoot
        for name in try fs.contentsOfDirectory(atPath: root.path) where name != ".DS_Store" {
            if name == "sites.json" { _ = try SiteRegistry(settings); return }
            if ["htdocs", "db-dumps"].contains(name) {
                let folder = root.appending(path: name)
                try requireRealDirectory(folder)
                if try fs.contentsOfDirectory(atPath: folder.path).allSatisfy({ $0 == ".DS_Store" }) { continue }
            }
            throw LocalWebError(StoredMessage("siteRegistry.sites-json-missing-from-data-folder-already", String(describing: root.path)))
        }
        let temporary = settings.sharedRoot.appending(path: ".sites-\(UUID())")
        try Data("[]".utf8).write(to: temporary, options: .withoutOverwriting)
        defer { try? fs.removeItem(at: temporary) }
        guard renamex_np(temporary.path, settings.sites.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { _ = try SiteRegistry(settings); return }
            throw LocalWebError(StoredMessage("siteRegistry.cannot-initialize-sites-json"))
        }
    }

    static func registration(for site: Site) throws -> Data {
        try JSONSerialization.data(withJSONObject: row(from: JSONEncoder().encode(site)), options: [.sortedKeys])
    }

    func registrationDigest(at index: Int) -> String {
        SiteBackupArchive.digest(rows[supportedRows[index]])
    }

    func registration(at index: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: Self.row(from: rows[supportedRows[index]]), options: [.sortedKeys])
    }

    func requireRegistration(_ id: String, matching expected: Data, rawDigest: String? = nil) throws -> Int {
        try requireSupportedID(id)
        guard let index = sites.firstIndex(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-find-requested-site-registration", String(describing: id)))
        }
        guard try registration(at: index) == expected, rawDigest == nil || registrationDigest(at: index) == rawDigest else {
            throw LocalWebError(StoredMessage("siteRegistry.requested-site-registration-changed-during-operation", String(describing: id)))
        }
        return supportedRows[index]
    }

    @discardableResult
    static func apply(_ change: Change, id: String, in settings: Settings, layout: Layout? = nil,
                      allowSharedDatabase: Bool = false) throws -> Int {
        try Writer().apply(change, id: id, in: settings, layout: layout, allowSharedDatabase: allowSharedDatabase)
    }

    struct Writer {
        var checkImport: (() throws -> Void)?
        var checkRemoval: ((SiteRegistry) throws -> Void)?
        var checkRemovalPin: ((UInt64) throws -> Void)?
        #if DEBUG
        var beforeWrite: (() throws -> Void)?
        var beforeSwap: (() throws -> Void)?
        var beforeRollback: (() throws -> Void)?
        #endif

        @discardableResult
        func apply(_ change: Change, id: String, in settings: Settings, layout: Layout? = nil,
                   allowSharedDatabase: Bool = false) throws -> Int {
            for _ in 0..<5 {
                let revision = try SiteRegistry.revision(of: settings.sites)
                var current = try checkImport != nil || checkRemoval != nil
                    ? SiteRegistry.checked(settings, allowSharedDatabase: allowSharedDatabase)
                    : SiteRegistry(settings, allowSharedDatabase: allowSharedDatabase)
                try current.requireSupportedID(id)
                let index: Int
                switch change {
                case let .identify(identity, expected):
                    guard let i = current.sites.firstIndex(where: { $0.id == id }) else {
                        throw LocalWebError(StoredMessage("siteRegistry.site-registration-not-found", String(describing: id)))
                    }
                    if current.sites[i].creationId != nil {
                        var original = try SiteRegistry.row(from: current.rows[current.supportedRows[i]])
                        original.removeValue(forKey: "creationId")
                        original.removeValue(forKey: "creationOrigin")
                        guard current.sites[i].creationOrigin == "legacy",
                              try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys]) == expected else {
                            throw LocalWebError(StoredMessage("siteRegistry.requested-site-registration-changed", String(describing: id)))
                        }
                        return current.supportedRows[i]
                    }
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows[index] = try SiteRegistry.legacyRegistration(expected, identity: identity)
                case let .add(registration):
                    try current.requireUnusedID(id)
                    index = current.rows.endIndex
                    current.rows.append(try SiteRegistry.admittedRow(registration, id: id))
                case let .setPHP(series, expected):
                    index = try current.requireRegistration(id, matching: expected)
                    var row = try SiteRegistry.row(from: expected)
                    row["php"] = series
                    current.rows[index] = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                case let .remove(expected):
                    try checkRemoval?(current)
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows.remove(at: index)
                case let .restore(registration, previousIndex, _):
                    if let existing = current.sites.firstIndex(where: { $0.id == id }) {
                        guard try current.registration(at: existing) == registration else {
                            throw LocalWebError(StoredMessage("siteRegistry.conflict-registration-same-id", String(describing: id)))
                        }
                        return current.supportedRows[existing]
                    }
                    guard previousIndex >= 0 else { throw CreationMismatch() }
                    index = min(previousIndex, current.rows.endIndex)
                    current.rows.insert(try SiteRegistry.admittedRow(registration, id: id), at: index)
                }
                let data = current.serialized()
                _ = try SiteRegistry.classify(data, in: settings, allowSharedDatabase: allowSharedDatabase)
                #if DEBUG
                try beforeWrite?()
                #endif
                let committed = try replace(settings.sites, revision: revision, snapshot: current.snapshot, with: data) {
                    switch change {
                    case let .restore(row, index, record?):
                        // Only the synchronous undo of this exact removal may
                        // recover an existing ID despite older import traces.
                        guard let layout, record.siteID == id, record.registration == row, record.index == index,
                              record.step == .backup, record.registrationNotStarted == false,
                              try record.validatedSite(in: settings).creationId == record.creationId,
                              try backupJSON(decode(DeletionRecord.self, from: record.file(layout))) == backupJSON(record)
                        else { throw CreationMismatch() }
                        let folder = settings.htdocs.appending(path: record.path)
                        guard record.matchesDeletionTarget(folder)
                        else { throw CreationMismatch() }
                    case .add, .restore:
                        try SiteRegistry.requireNoLegacyData(id, in: settings, layout: layout)
                        try checkImport?()
                    case .remove:
                        try checkRemovalPin?(revision)
                    default: break
                    }
                }
                if committed { return index }
            }
            throw LocalWebError(StoredMessage("siteRegistry.shared-site-registry-changed-after-it-was"))
        }

        private func replace(_ file: URL, revision: UInt64, snapshot: Data, with data: Data,
                             checkAdmission: () throws -> Void) throws -> Bool {
            let folder = file.deletingLastPathComponent()
            let tmp = folder.appending(path: ".sites-\(UUID())")
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_ino == revision else { return false }
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var removeCandidate = true
            defer { if removeCandidate { unlink(tmp.path) } }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            guard fchmod(fd, info.st_mode & 0o777) == 0 else { throw POSIXError(.EIO) }
            try handle.close()
            let candidate = try SiteRegistry.revision(of: tmp)
            func unchanged() throws -> Bool {
                try SiteRegistry.revision(of: file) == revision && Data(contentsOf: file) == snapshot
            }
            guard try unchanged() else { return false }
            #if DEBUG
            try beforeSwap?()
            #endif
            try checkAdmission()
            if checkRemoval != nil || checkImport != nil {
                guard try unchanged() else { return false }
            }
            guard renamex_np(tmp.path, file.path, UInt32(RENAME_SWAP)) == 0 else {
                let code = errno
                guard [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(code) else {
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                // Providers without atomic exchange retain the old compare + atomic
                // write behavior, including its small window for an external race.
                guard try unchanged() else { return false }
                try data.write(to: file, options: .atomic)
                return true
            }
            // From here the temporary name may hold somebody else's only copy.
            removeCandidate = false
            let displaced = try? SiteRegistry.revision(of: tmp)
            let previous = displaced == nil ? nil : try? Data(contentsOf: tmp)
            if displaced == revision, previous == snapshot {
                unlink(tmp.path)
                return true
            }
            #if DEBUG
            try beforeRollback?()
            #endif
            let restored = renamex_np(tmp.path, file.path, UInt32(RENAME_SWAP)) == 0
            if restored, let displaced, let previous,
               (try? SiteRegistry.revision(of: file)) == displaced, (try? Data(contentsOf: file)) == previous,
               (try? SiteRegistry.revision(of: tmp)) == candidate, (try? Data(contentsOf: tmp)) == data {
                removeCandidate = true
                return false
            }

            // A third writer may have replaced the candidate during rollback.
            // Retain the actual displaced entry as well as both known versions.
            func conflict() -> URL { folder.appending(path: "sites.conflict-\(UUID()).json") }
            let retained = conflict()
            let moved = renamex_np(tmp.path, retained.path, UInt32(RENAME_EXCL)) == 0
            let held = moved && (try? SiteRegistry.revision(of: retained)) != nil ? try? Data(contentsOf: retained) : nil
            for version in [data, previous].compactMap({ $0 }) where version != held {
                try version.write(to: conflict(), options: .withoutOverwriting)
            }
            throw LocalWebError(StoredMessage("siteRegistry.shared-site-registry-changed-after-it-was"))
        }
    }

    static func revision(of file: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-verify-sites-json"))
        }
        return info.st_ino
    }

    static func identified(_ expected: Site, in settings: Settings, sharedDB: Bool = false) throws -> Site {
        let registry = try SiteRegistry(settings, allowSharedDatabase: sharedDB)
        try registry.requireSupportedID(expected.id)
        guard let i = registry.sites.firstIndex(where: { $0.id == expected.id }) else {
            throw LocalWebError(StoredMessage("siteRegistry.site-registration-not-found", String(describing: expected.id)))
        }
        let site = registry.sites[i]
        var comparison = site
        if expected.creationId == nil && site.creationOrigin == "legacy" {
            comparison.creationId = nil
            comparison.creationOrigin = nil
        }
        guard expected == comparison else { throw CreationMismatch() }
        if site.creationId != nil { return site }
        let registration = try registry.registration(at: i)
        let tagged = try identify(registration, id: site.id, proposed: UUID(), in: settings, sharedDB: sharedDB)
        return try JSONDecoder().decode(Site.self, from: tagged)
    }

    static func legacyRegistration(_ original: Data, identity: UUID) throws -> Data {
        var tagged = try row(from: original)
        tagged["creationId"] = identity.uuidString
        tagged["creationOrigin"] = "legacy"
        return try JSONSerialization.data(withJSONObject: tagged, options: [.sortedKeys])
    }

    static func identify(_ original: Data, id: String, proposed: UUID, in settings: Settings, sharedDB: Bool) throws -> Data {
        try apply(.identify(proposed, matching: original), id: id, in: settings, allowSharedDatabase: sharedDB)
        let reread = try SiteRegistry(settings, allowSharedDatabase: sharedDB)
        guard let i = reread.sites.firstIndex(where: { $0.id == id }),
              let winner = reread.sites[i].creationId else { throw CreationMismatch() }
        let registration = try reread.registration(at: i)
        guard try legacyRegistration(original, identity: winner) == registration else { throw CreationMismatch() }
        return registration
    }

    private static func row(from registration: Data) throws -> [String: Any] {
        guard let row = try JSONSerialization.jsonObject(with: registration) as? [String: Any] else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
        }
        return row
    }
}
