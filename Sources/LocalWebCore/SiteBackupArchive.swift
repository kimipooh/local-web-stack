import CryptoKit
import Darwin
import Foundation

func backupError(_ key: String, _ detail: String = "") -> LocalWebError {
    LocalWebError(StoredMessage("siteBackup." + key, detail))
}

func backupOutputError(_ code: Int32, _ url: URL) -> LocalWebError {
    switch code {
    case EEXIST: return backupError("output-exists", url.path)
    case EISDIR: return backupError("output-directory", url.path)
    case ELOOP: return backupError("output-symlink", url.path)
    case ENOENT, ENOTDIR: return backupError("output-parent", url.deletingLastPathComponent().path)
    case EACCES, EPERM, EROFS: return backupError("permission", url.path)
    case ENOSPC: return backupError("space", url.path)
    default: return backupError("destination", url.path)
    }
}

func backupJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}

struct BackupMember: Codable, Equatable {
    enum Kind: String, Codable { case directory, file }
    let path: String
    let kind: Kind
    let size: UInt64
    let sha256: String
    let executeBits: UInt16
}

struct BackupDatabase: Codable, Equatable {
    let schema: String
    let charset: String
    let collation: String
    let version: String
    let inventory: String
}

struct SiteBackupManifest: Codable {
    let formatVersion: Int
    let generation: UUID
    let createdAt: String
    let appVersion: String
    let siteID: String
    let creationId: UUID?
    let name: String
    let kind: SiteKind
    let originalURL: String
    let path: String
    let php: String?
    let hasDatabase: Bool
    let database: BackupDatabase?
    let members: [BackupMember]
    let exclusions: [String: String]
    let acquisition: String
    let checks: [String]
    let secretTypes: [String]
    let purpose: String
    var multisite: BackupMultisite? = nil

    func site(id: String, path: String, creation: UUID?, schema: String?, target: BackupImportTarget? = nil) -> Site {
        Site(id: id, name: target?.name ?? name, path: path, kind: kind, database: schema, php: target?.php ?? php,
             multisiteDomain: multisite?.domain, creationId: creation)
    }
}

// LWSB1, a big-endian manifest length, the exact JSON bytes and their SHA-256,
// followed by regular file bodies in manifest order. No archive-supplied permissions
// other than the three execute bits are applied.

enum SiteBackupArchive {
    static let signature = Data("LWSB1\n".utf8)
    static let payloadLimit: UInt64 = 16 * 1024 * 1024 * 1024
    static let maxManifest = 64 * 1024 * 1024
    static let emptyHash = digest(Data())

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Darwin also returns /var and /tmp for its own per-user temporary
    // directories. Keep O_NOFOLLOW_ANY on every user-supplied component.
    static func noFollowPath(_ url: URL) -> String {
        noFollowPath(url.path)
    }

    static func noFollowPath(_ path: String) -> String {
        if ["/var", "/tmp", "/etc"].contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return "/private" + path
        }
        return path
    }

    // Foundation can spell /private/tmp as /tmp after resolving a path.
    // Normalize only the fixed system aliases on both sides of the check.
    static func isCanonical(_ url: URL) -> Bool {
        noFollowPath(canonical(url)) == noFollowPath(url)
    }

    static func input(_ url: URL) throws -> FileHandle {
        let fd = open(noFollowPath(url), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw backupError("input-missing", url.path)
            case EACCES, EPERM: throw backupError("permission", url.path)
            case ELOOP, ENXIO: throw backupError("input-type", url.path)
            default: throw backupError("file", url.lastPathComponent)
            }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw backupError("input-type", url.path)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func output(_ url: URL) throws -> FileHandle {
        let fd = open(noFollowPath(url), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw backupOutputError(errno, url) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func exact(_ handle: FileHandle, _ size: Int) throws -> Data {
        var data = Data()
        while data.count < size {
            guard let chunk = try handle.read(upToCount: size - data.count), !chunk.isEmpty else { throw backupError("invalid") }
            data.append(chunk)
        }
        return data
    }

    private static func transfer(_ handle: FileHandle, size: UInt64, into destination: FileHandle?, run: BackupRun?) throws -> String {
        var left = size
        var hash = SHA256()
        while left > 0 {
            let data = try exact(handle, Int(min(left, 1024 * 1024)))
            hash.update(data: data)
            try destination?.write(contentsOf: data)
            left -= UInt64(data.count)
            run?.advance(bytes: data.count)
            try run?.checkCancellation()
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func inventory(_ source: URL, named name: String = "site", run: BackupRun? = nil,
                          observe: ((stat) -> Void)? = nil) throws -> [BackupMember] {
        run?.begin(.inventory, count: 0, bytes: 0, cancellable: observe != nil && run?.progress.cancellable == true)
        var result: [BackupMember] = []
        var total: UInt64 = 0
        func visit(_ url: URL, _ path: String) throws {
            try run?.checkCancellation()
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw backupError("file", path) }
            guard result.count < 249_998 else { throw backupError("count-limit", path) }
            guard path.utf8.count <= 4096, validMemberPath(path) else {
                throw backupError("member-path", path)
            }
            observe?(info)
            let mode = info.st_mode & S_IFMT
            let bits = info.st_mode & 0o111
            if mode == S_IFDIR {
                guard isCanonical(url) else { throw backupError("file", path) }
                result.append(.init(path: path, kind: .directory, size: 0, sha256: emptyHash, executeBits: bits))
                run?.advance(count: 1)
                for child in try fs.contentsOfDirectory(atPath: url.path).sorted() {
                    let childPath = path + "/" + child
                    try visit(url.appending(path: child), childPath)
                }
            } else {
                guard mode == S_IFREG, info.st_nlink == 1 else { throw backupError("member-type", path) }
                guard info.st_size >= 0, UInt64(info.st_size) <= payloadLimit - total else {
                    throw backupError("size-limit", path)
                }
                total += UInt64(info.st_size)
                let file = try input(url)
                defer { try? file.close() }
                let hash = try transfer(file, size: UInt64(info.st_size), into: nil, run: run)
                result.append(.init(path: path, kind: .file, size: UInt64(info.st_size), sha256: hash, executeBits: bits))
                run?.advance(count: 1)
            }
        }
        try visit(source, name)
        return result
    }

    static func validate(_ m: SiteBackupManifest) throws {
        guard m.formatVersion == 1, m.hasDatabase == (m.database != nil),
              matches(m.siteID, #"^[a-z][a-z0-9_-]{0,31}\z"#),
              !m.members.isEmpty, m.members.count <= 250_000,
              m.members.first?.path == "site",
              m.members.first?.kind != .file || (m.kind == .php && !m.path.contains("/") && m.path.hasSuffix(".php")),
              m.kind != .staticSite || (!m.hasDatabase && m.php == nil),
              m.kind != .wordpress || m.hasDatabase,
              m.kind == .staticSite || m.php.map(validSeries) == true,
              m.database.map({ validDatabase($0.schema) && matches($0.collation, #"^[a-zA-Z0-9_]+\z"#) }) ?? true
        else { throw backupError("invalid") }
        if let network = m.multisite { try network.validate(manifest: m) }
        var paths = Set<String>()
        var directories = Set<String>()
        var size: UInt64 = 0
        for entry in m.members {
            let path = entry.path
            guard path.utf8.count <= 4096, validMemberPath(path),
                  path == "site" || path.hasPrefix("site/") || (path == "database.sql" && m.hasDatabase),
                  paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  entry.executeBits & ~0o111 == 0, matches(entry.sha256, #"^[0-9a-f]{64}\z"#),
                  entry.size <= payloadLimit - size else { throw backupError("invalid") }
            if let slash = path.lastIndex(of: "/"), !directories.contains(String(path[..<slash])) { throw backupError("invalid") }
            if entry.kind == .directory {
                guard entry.size == 0, entry.sha256 == emptyHash, path != "database.sql",
                      entry.executeBits & 0o100 != 0 else { throw backupError("file", path) }
                directories.insert(path)
            }
            size += entry.size
        }
        guard paths.contains("database.sql") == m.hasDatabase else { throw backupError("invalid") }
    }

    static func write(_ manifest: SiteBackupManifest, source: URL, sql: URL?, to url: URL, run: BackupRun? = nil) throws {
        try validate(manifest)
        run?.startTransfer(.writing, manifest)
        let data = try backupJSON(manifest)
        guard data.count <= maxManifest else { throw backupError("file", "manifest.json") }
        let file = try output(url)
        defer { try? file.close() }
        var length = UInt64(data.count).bigEndian
        try file.write(contentsOf: signature + withUnsafeBytes(of: &length) { Data($0) } + data + Data(SHA256.hash(data: data)))
        for entry in manifest.members where entry.kind != .directory {
            let path: URL
            if entry.path == "database.sql", let sql { path = sql }
            else if entry.path == "site" { path = source }
            else { path = source.appending(path: String(entry.path.dropFirst(5))) }
            let content = try input(path)
            defer { try? content.close() }
            guard try transfer(content, size: entry.size, into: file, run: run) == entry.sha256,
                  (try content.read(upToCount: 1) ?? Data()).isEmpty else { throw backupError("changed", entry.path) }
            run?.advance(count: 1)
        }
        try file.synchronize()
    }

    private static func validMemberPath(_ path: String) -> Bool {
        !path.contains("\\") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func copy(_ source: URL, to destination: URL, run: BackupRun? = nil,
                     created: (FileHandle) -> Void) throws {
        let source = try input(source)
        defer { try? source.close() }
        let size = try source.seekToEnd()
        guard size <= payloadLimit + UInt64(maxManifest) + 64 else { throw backupError("size-limit") }
        try source.seek(toOffset: 0)
        let target = try output(destination)
        // The caller owns the exclusive handle through validation, placement and cleanup.
        created(target)
        run?.begin(.copying, bytes: 0, totalBytes: size, cancellable: true)
        try run?.checkCancellation()
        do {
            #if DEBUG
            if let code = run?.context.copyError { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            #endif
            _ = try transfer(source, size: size, into: target, run: run)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NSError {
            let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
            if cause.domain == NSPOSIXErrorDomain { throw backupOutputError(Int32(cause.code), destination) }
            throw error
        }
        guard (try source.read(upToCount: 1) ?? Data()).isEmpty else { throw backupError("changed") }
    }

    private struct LegacyMetadata: Decodable {
        struct Present: Decodable { init(from decoder: Decoder) {} }
        let redmine: Present?
        let formatVersion: Int
    }

    private static func manifestData(_ file: FileHandle) throws -> Data {
        guard try exact(file, signature.count) == signature else { throw backupError("invalid") }
        let length = try exact(file, 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length > 0, length <= maxManifest else { throw backupError("invalid") }
        let data = try exact(file, Int(length))
        guard try exact(file, 32) == Data(SHA256.hash(data: data)) else { throw backupError("invalid") }
        return data
    }

    static func supportedManifest(_ url: URL) throws -> (manifest: SiteBackupManifest, digest: String) {
        let file = try input(url)
        defer { try? file.close() }
        return try supportedManifest(file)
    }

    private static func supportedManifest(_ file: FileHandle) throws -> (manifest: SiteBackupManifest, digest: String) {
        let data = try manifestData(file)
        let decoder = JSONDecoder()
        guard (try? requireUniqueJSONKeys(data, topLevelOnly: true)) != nil,
              let header = try? decoder.decode(LegacyMetadata.self, from: data), header.redmine == nil else {
            throw backupError("legacy-generation")
        }
        guard header.formatVersion == 1 else { throw backupError("format-version", String(header.formatVersion)) }
        do {
            let manifest = try decoder.decode(SiteBackupManifest.self, from: data)
            try validate(manifest)
            return (manifest, digest(data))
        } catch {
            throw backupError("legacy-generation")
        }
    }

    static func read(_ url: URL, into folder: URL? = nil, run: BackupRun? = nil,
                     cancellable: Bool = false, phase: BackupPhase = .reading) throws -> (SiteBackupManifest, String) {
        run?.begin(phase, cancellable: cancellable)
        try run?.checkCancellation()
        let file = try input(url)
        defer { try? file.close() }
        let (m, hash) = try supportedManifest(file)
        run?.startTransfer(phase, m, cancellable: cancellable)
        try run?.checkCancellation()
        if let folder {
            try requirePrivateFile(folder, mode: 0o700, type: S_IFDIR)
            guard try fs.contentsOfDirectory(atPath: folder.path).isEmpty else { throw backupError("destination", folder.path) }
        }
        for entry in m.members {
            let path = folder?.appending(path: entry.path)
            if entry.kind == .directory {
                if let path, mkdir(path.path, 0o700) != 0 { throw backupError("file", entry.path) }
            } else {
                let target = try path.map(output)
                defer { try? target?.close() }
                guard try transfer(file, size: entry.size, into: target, run: run) == entry.sha256 else { throw backupError("invalid") }
                run?.advance(count: 1)
                try run?.checkCancellation()
                if let target, fchmod(target.fileDescriptor, 0o600 | entry.executeBits) != 0 { throw backupError("file", entry.path) }
            }
        }
        if let folder {
            for entry in m.members where entry.kind == .directory {
                guard chmod(folder.appending(path: entry.path).path, 0o600 | entry.executeBits) == 0 else { throw backupError("file", entry.path) }
            }
        }
        guard (try file.read(upToCount: 1) ?? Data()).isEmpty else { throw backupError("invalid") }
        return (m, hash)
    }
}
