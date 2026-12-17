import Darwin
import Foundation

func requirePrivateFile(_ path: URL, mode: mode_t, type: mode_t) throws {
    var info = stat()
    guard lstat(path.path, &info) == 0, info.st_uid == geteuid(),
          info.st_mode & S_IFMT == type, info.st_mode & 0o777 == mode else {
        throw LocalWebError(StoredMessage("model.private-file-ownership", path.path))
    }
}

// Place newly generated private files with their final permissions before the atomic rename.
func writePrivateFile(_ data: Data, to url: URL, privateParent: Bool = true, exclusive: Bool = false) throws {
    let parent = url.deletingLastPathComponent()
    // macOS exposes these system directories through fixed aliases at the filesystem root.
    let systemAliases = ["/tmp", "/var", "/etc"]
    let path = systemAliases.contains(where: { parent.path == $0 || parent.path.hasPrefix($0 + "/") })
        ? "/private" + parent.path : parent.path
    let directoryFD = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(directoryFD) }
    var info = stat()
    guard fstat(directoryFD, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
          privateParent ? info.st_mode & 0o777 == 0o700 : info.st_mode & 0o022 == 0 else {
        throw LocalWebError(StoredMessage("model.private-directory-ownership", parent.path))
    }
    let temporary = ".\(UUID())"
    let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { unlinkat(directoryFD, temporary, 0) }
    try handle.write(contentsOf: data)
    try handle.close()
    let result = exclusive
        ? renameatx_np(directoryFD, temporary, directoryFD, url.lastPathComponent, UInt32(RENAME_EXCL))
        : renameat(directoryFD, temporary, directoryFD, url.lastPathComponent)
    guard result == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

// JSONDecoder validates syntax but silently chooses one value for repeated
// names. Inspect the original UTF-8 record before trusting decoded identities.
// Strings followed by a colon are keys, including escaped spellings of a key.
func requireUniqueJSONKeys(_ data: Data, topLevelOnly: Bool = false) throws {
    guard !data.contains(0) else { throw LocalWebError(StoredMessage("model.invalid-configuration-object")) }
    var objects: [Set<String>] = []
    var start: Int?
    var escaped = false
    for i in data.indices {
        let byte = data[i]
        if let first = start {
            if escaped { escaped = false }
            else if byte == 0x5C { escaped = true }
            else if byte == 0x22 {
                start = nil
                guard !objects.isEmpty, !topLevelOnly || objects.count == 1 else { continue }
                var next = i + 1
                while next < data.endIndex, [9, 10, 13, 32].contains(data[next]) { next += 1 }
                guard next < data.endIndex, data[next] == 0x3A else { continue }
                let name = try JSONDecoder().decode(String.self, from: data[first...i])
                let index = objects.count - 1
                guard objects[index].insert(name).inserted else {
                    throw LocalWebError(StoredMessage("model.invalid-configuration-object"))
                }
            }
        } else {
            switch byte {
            case 0x22: start = i
            case 0x7B: objects.append([])
            case 0x7D: _ = objects.popLast()
            default: break
            }
        }
    }
}

func decodeUniqueRecord<T: Decodable>(_ type: T.Type, from file: URL) throws -> T {
    try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
    let data = try Data(contentsOf: file)
    try requireUniqueJSONKeys(data)
    return try JSONDecoder().decode(type, from: data)
}

func configurationObject(_ data: Data) throws -> [String: Any] {
    guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw LocalWebError(StoredMessage("model.invalid-configuration-object"))
    }
    return fields
}

func configurationObject(at url: URL) throws -> [String: Any] {
    if entryIsMissing(url) { return [:] }
    return try configurationObject(Data(contentsOf: url))
}

func readPrivateRecord<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
    if entryIsMissing(file) { return nil }
    do {
        try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
        return try decode(T.self, from: file)
    } catch {
        if entryIsMissing(file) { return nil }
        throw error
    }
}
