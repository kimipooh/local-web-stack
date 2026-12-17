import CryptoKit
import Darwin
import Foundation
import OSLog

public enum DatabaseAdminCompatibility: String, Codable, Sendable {
    case requirementsUnavailable, incompatible, untested, verified, startupError

    public var label: String { coreText("dbAdmin.compatibility.\(rawValue)") }
}

public struct DatabaseAdminPHP: Codable, Sendable {
    public let series: String
    public let version: String
    public let fpm: URL
    public let compatibility: DatabaseAdminCompatibility
    public let reasons: [String]
    public let lastResult: DatabaseAdminCompatibility?
    public let lastError: String?
}

public enum DatabaseAdminServer: String, Codable, Sendable {
    case shared

    public var label: String { coreText("dbAdmin.server.\(rawValue)") }
}

public enum DatabaseAdminBlock: String, CaseIterable, Codable, Sendable {
    case unset, accountUnavailable, databaseUnresponsive, databaseStopped, distributionMissing, requirementsUnavailable, phpMissing, incompatible

    public var reasonKey: String { "dbAdmin.block.\(rawValue)" }
    public var nextActionKey: String { "dbAdmin.next.\(rawValue)" }
    public var reason: String { coreText(reasonKey) }
    public var nextAction: String { coreText(nextActionKey) }
}

public struct DatabaseAdminStatus: Codable, Sendable {
    public let connection: DatabaseAdminConnection
    public let databaseRunning: Bool
    public let phpMyAdminVersion: String?
    public let phpMyAdminInstalled: Bool
    public let phpOptions: [DatabaseAdminPHP]
    public let selectedPHP: String?
    public let instanceTarget: String?
    public let instanceRunning: Bool
    public var instanceUnverifiedReason: String? = nil
    public let instanceURL: URL?
    public var permissions: DatabaseServicePermissions? = nil
    public var phpMyAdminBlock: String? = nil
    public var closePHPMyAdminBlock: String? = nil
    public let blocked: DatabaseAdminBlock?
}

public struct DatabaseAdminDestination: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
}

public struct DatabaseAdminTargetIdentity: Hashable, Codable, Sendable {
    public let id: String
    public let creationID: UUID?

    public init(id: String, creationID: UUID?) {
        self.id = id
        self.creationID = creationID
    }

    public static let stack = Self(id: "stack", creationID: nil)
}

public struct DatabaseAdminConnection: Codable, Sendable {
    public let target: DatabaseAdminDestination
    public let socket: URL
    public let username: String
    public let configured: Bool
    public let instructions: String
    public internal(set) var accountState: DatabaseAdminAccountState? = nil
}

public enum DatabaseAdminAccountState: String, Codable, Sendable {
    case unconfigured, recorded, verified, unavailable, unverified

    public var label: String { coreText("dbAdmin.account.\(rawValue)") }
}

enum DatabaseAdminAccount {
    // Site IDs and schema names must start with a lowercase ASCII letter.
    static let username = "_lws_db_admin"
    static let principal = "'\(username)'@'localhost'"

    static func hash(_ password: String) throws -> String {
        guard (8...128).contains(password.count),
              password.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw LocalWebError(StoredMessage("dbAdmin.password-format"))
        }
        let first = Insecure.SHA1.hash(data: Data(password.precomposedStringWithCanonicalMapping.utf8))
        return "*" + Insecure.SHA1.hash(data: Data(first)).map { String(format: "%02X", $0) }.joined()
    }

    static func grants(_ target: DatabaseAdminTarget) throws -> [String] {
        guard target.id == "stack", target.schemas.allSatisfy(validDatabase) else { throw CreationMismatch() }
        return target.schemas.map {
            let pattern = $0.replacingOccurrences(of: "_", with: "\\_")
            return "GRANT ALL PRIVILEGES ON `\(pattern)`.* TO \(principal);"
        }
    }

    static var accessError: LocalWebError { LocalWebError(StoredMessage("dbAdmin.socket-admin-required")) }

    static func synchronize(target: DatabaseAdminTarget, hash: String, settingPassword: Bool = true,
                            beforeChange: () throws -> Void = {}, query: (String) throws -> String) throws {
        guard username != NSUserName(), matches(hash, #"^\*[A-F0-9]{40}\z"#) else { throw accessError }
        let grants = try self.grants(target)
        let authority = try query("SHOW GRANTS FOR CURRENT_USER;")
        guard authority.components(separatedBy: "\n").contains(where: {
            $0.hasPrefix("GRANT ALL PRIVILEGES ON *.* TO ") && $0.hasSuffix(" WITH GRANT OPTION")
        }) else { throw accessError }
        if !settingPassword {
            // Compare scopes separately from the server's account quoting and
            // canonical privilege order. Extra role, table or proxy grants force replacement.
            func scope(_ line: String) -> String? {
                guard line.hasPrefix("GRANT "), !line.contains(" WITH GRANT OPTION"),
                      let to = line.range(of: " TO "), let on = line[..<to.lowerBound].range(of: " ON ") else { return nil }
                let permissions = line[line.index(line.startIndex, offsetBy: 6)..<on.lowerBound]
                let sorted = permissions.components(separatedBy: ", ").sorted().joined(separator: ",")
                return sorted + " ON " + line[on.upperBound..<to.lowerBound]
            }
            let existing = try query("SHOW GRANTS FOR \(principal);").components(separatedBy: "\n")
            let expected = Set(grants.compactMap(scope) + ["USAGE ON *.*"])
            let scopes = existing.compactMap(scope)
            if scopes.count == existing.count, Set(scopes) == expected { return }
        }
        try beforeChange()
        // Account DDL implicitly commits. A failed batch leaves the account locked.
        let create = "CREATE OR REPLACE USER \(principal) IDENTIFIED VIA mysql_native_password USING '\(hash)' ACCOUNT LOCK;"
        _ = try query(([create] + grants + ["ALTER USER \(principal) ACCOUNT UNLOCK;"]).joined(separator: "\n"))
    }
}

private struct DatabaseAdminPreferences: Codable {
    var phpSeries: String?
    var port: UInt16?
    var results: [Result] = []
    var accounts: [String: Marker]?

    private enum CodingKeys: String, CodingKey { case phpSeries, port, results, accounts }
    private enum AccountKey: String, CodingKey { case stack }

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        phpSeries = try fields.decodeIfPresent(String.self, forKey: .phpSeries)
        port = try fields.decodeIfPresent(UInt16.self, forKey: .port)
        results = try fields.decode([Result].self, forKey: .results)
        if fields.contains(.accounts), try !fields.decodeNil(forKey: .accounts) {
            let markers = try fields.nestedContainer(keyedBy: AccountKey.self, forKey: .accounts)
            if let stack = try markers.decodeIfPresent(Marker.self, forKey: .stack) { accounts = ["stack": stack] }
        }
    }

    struct Marker: Codable {
        let username: String
        let creationID: UUID?
        let configuredAt: Date
    }

    struct Result: Codable {
        let distribution: String
        let phpVersion: String
        let state: DatabaseAdminCompatibility
        let detail: StoredMessage?
    }

    func result(distribution: String?, phpVersion: String) -> Result? {
        results.first { $0.distribution == distribution && $0.phpVersion == phpVersion }
    }

    mutating func record(_ result: Result) {
        results.removeAll { $0.distribution == result.distribution && $0.phpVersion == result.phpVersion }
        results.append(result)
    }
}

private struct DatabaseAdminInstance: Codable, Equatable {
    let settings: Settings
    let target: DatabaseAdminTarget
    let series: String
    let phpVersion: String
    let executable: URL
    let distribution: URL
    let version: String
    let port: UInt16
    var socketPin: String?
    var socketIdentity: DatabaseSocketIdentity?
    var pinDirectory: FolderIdentity?
    var webRoot: FolderIdentity?
    var webProcesses: [String: ProcessIdentity]?

    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }
}

final class DatabaseAdminRuntime: @unchecked Sendable {
    private struct Key: Hashable {
        let path: String
        let device: Int32
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        let changeSeconds: Int
        let changeNanoseconds: Int
        let arguments: [String]

        init?(_ url: URL, _ arguments: [String]) {
            let path = canonical(url).path
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
            self.arguments = arguments
        }
    }

    private let lock = NSLock()
    private var results: [Key: CommandResult] = [:]
    private var terminating = false

    func beginTermination() {
        lock.withLock { terminating = true }
    }

    func cancelTermination() { lock.withLock { terminating = false } }

    var isTerminating: Bool { lock.withLock { terminating } }

    func launch(_ body: () throws -> Void) throws {
        try lock.withLock {
            guard !terminating else { throw CancellationError() }
            try body()
        }
    }

    func run(_ executable: URL, _ arguments: [String]) -> CommandResult {
        guard let key = Key(executable, arguments) else { return command(executable, arguments) }
        if let cached = lock.withLock({ results[key] }) { return cached }
        let result = command(URL(fileURLWithPath: key.path), arguments)
        if result.ok, Key(executable, arguments) == key {
            lock.withLock {
                if results.count >= 64 { results.removeAll() }
                results[key] = result
            }
        }
        return result
    }
}

extension LocalStack {
    private var adminConfiguration: DatabaseAdminConfiguration {
        DatabaseAdminConfiguration(files: Layout(root: layout.run.appending(path: "db-admin")))
    }

    private var adminPreferencesFile: URL { layout.config.appending(path: "db-admin.json") }
    private var adminInstanceFile: URL { adminConfiguration.files.run.appending(path: "instance.json") }

    func withDatabaseAdminLock<T>(deadline: ContinuousClock.Instant? = nil, _ body: () throws -> T) throws -> T {
        try withLocalLock(at: layout.root.appending(path: ".db-admin.lock"), deadline: deadline, body)
    }

    var hasAdminWebRecords: Bool {
        let files = adminConfiguration.files
        return [adminInstanceFile, files.record("apache"), files.pid("apache"), files.record("php-fpm"), files.pid("php-fpm")].contains { file in
            var info = stat()
            return lstat(file.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
        }
    }

    func databaseServicePermissionsLocked() throws -> DatabaseServicePermissions {
        try databaseAdminContext("stack", expectedIdentity: .stack).permissions
    }

    func trackBeforeDatabaseStart(_ settings: Settings) throws {
        // A stopped server cannot answer a schema query. Persist only registrations with
        // matching local state, then reconcile against the actual schemas once it is ready.
        let scope: [String: String]?
        if !entryIsMissing(databaseGrantScopeFile) {
            try requirePrivateFile(databaseGrantScopeFile, mode: 0o600, type: S_IFREG)
            scope = try decode([String: String].self, from: databaseGrantScopeFile)
        } else {
            guard try databaseAdminPreferences().accounts?["stack"] != nil || !entryIsMissing(databaseSaveFile) else { return }
            scope = nil // Account configured before the per-schema grant record existed.
        }
        var registrations: [String: String] = [:]
        for site in try readSites(settings) {
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            guard let schema = site.database, !entryIsMissing(store.stateFile),
                  let state = try? store.state(), state.creationId == site.creationId, state.database == schema else { continue }
            let owner = site.id + ":" + (site.creationId?.uuidString ?? "")
            if scope == nil || scope?[schema] == owner { registrations[schema] = owner }
        }
        if !registrations.isEmpty { try requireRegisteredDatabase(settings) }
        try trackWritableDatabases(registrations)
    }

    func verifiedHeldDatabaseForQuit() throws -> ProcessIdentity? {
        guard let hold = try databaseHold() else { return nil }
        let context = try databaseAdminContext("stack", expectedIdentity: .stack, reconcileGrants: true)
        if context.permissions.state == .stopped { return nil }
        try context.requireRunning()
        let pendingMatches = hold.process == nil && readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent
        guard hold.process == context.target.process || pendingMatches, hold.directory.data == context.target.dataIdentity else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        return context.target.process
    }

    func freezeManagedWritesForShutdown() throws -> (lock: MariaDBReadLock, process: ProcessIdentity)? {
        let marked = try !databaseSaveRegistrations().isEmpty
        let legacyAccount = entryIsMissing(databaseGrantScopeFile) && (try? databaseAdminPreferences().accounts?["stack"]) != nil
        guard marked || legacyAccount else { return nil }
        var context = try databaseAdminContext("stack", expectedIdentity: .stack, reconcileGrants: true)
        if !marked {
            if context.permissions.state == .stopped { return nil }
            try context.requireRunning()
            guard try context.accountHash() != nil, !context.target.registrations.isEmpty else { return nil }
            try confirmAdminDatabaseRegistration(context)
            try trackWritableDatabases(context.target.registrations)
        }
        if context.permissions.state == .stopped {
            try acquireDatabaseHold(context)
            context = try databaseAdminContext("stack", expectedIdentity: .stack, reconcileGrants: true)
        }
        try context.requireRunning()
        guard let generation = context.target.process else { throw CreationMismatch() }
        return try withDatabaseSocketPin(context.target.socket, process: generation) { pin in
            let client = Process()
            client.executableURL = context.settings.client
            client.arguments = ["--no-defaults", "--protocol=socket", "--socket=\(pin.path)", "--user=\(NSUserName())",
                                "--connect-timeout=1", "--batch", "--skip-column-names", "--unbuffered", "--skip-reconnect"]
            client.environment = Database(settings: context.settings, layout: layout).environment
            return (try MariaDBReadLock(client: client, unavailableReason: StoredMessage("dbAdmin.freeze-failed"),
                                        lostReason: StoredMessage("dbAdmin.freeze-lost")), generation)
        }
    }

    func databaseAdminWebUses(_ target: String) throws -> Bool {
        let files = adminConfiguration.files
        guard hasAdminWebRecords else { return false }
        let instance: DatabaseAdminInstance
        do {
            guard let recorded = try databaseAdminInstance() else { throw CreationMismatch() }
            instance = recorded
        } catch let error as LocalWebError where error.message == StoredMessage("dbAdmin.legacy-web") {
            return false
        } catch {
            throw LocalWebError(StoredMessage("dbAdmin.usage-unverified"))
        }
        for service in ["apache", "php-fpm"] {
            guard let process = owned(readRecord(service, files)),
                  instance.webProcesses?[service] == process else {
                throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", service))
            }
            try requireServiceOrigin(service, files: files, process: process, adminWeb: true)
        }
        return instance.target.id == target
    }

    public static var databaseAdminUsername: String { DatabaseAdminAccount.username }

    public func databaseAdminDisplayPreferences() throws -> (php: String?, configured: Set<String>, identities: Set<DatabaseAdminTargetIdentity>) {
        let preferences = try databaseAdminPreferences()
        let markers = preferences.accounts ?? [:]
        let identities = Set(markers.compactMap { id, marker -> DatabaseAdminTargetIdentity? in
            guard id == "stack", marker.username == DatabaseAdminAccount.username else { return nil }
            return .init(id: id, creationID: marker.creationID)
        })
        return (preferences.phpSeries, Set(identities.map(\.id)), identities)
    }

    /// A display hint based on local instance and process records.
    public func databaseAdminRunningTarget() -> DatabaseAdminTargetIdentity? {
        let files = adminConfiguration.files
        guard let instance = try? databaseAdminInstance(),
              owned(readRecord("apache", files)) != nil,
              owned(readRecord("php-fpm", files))?.executable == instance.executable.path else { return nil }
        return .init(id: instance.target.id, creationID: instance.target.creationID)
    }

    public func databaseAdminInfo(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminConnection {
        try withDatabaseAdminLock {
            try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                let preferences = try databaseAdminPreferences()
                return try connection(context, preferences: preferences)
            }
        }
    }

    public func databaseAdminStatus(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminStatus {
        try withDatabaseAdminLock {
            let preferences = try databaseAdminPreferences()
            let (context, info) = try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true)
                return (context, try connection(context, preferences: preferences))
            }
            return makeDatabaseAdminStatus(context, info: info, preferences: preferences, observing: false, checkForWriter: {})
        }
    }

    public func observeDatabaseAdmin(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminStatus {
        let locks = [layout.root.appending(path: ".db-admin.lock"), layout.root.appending(path: ".lock")]
        return try observingDatabaseLocks(locks) { checkForWriter in
            let preferences = try databaseAdminPreferences()
            let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, observing: true)
            try checkForWriter()
            let info = try connection(context, preferences: preferences)
            return try makeDatabaseAdminStatus(context, info: info, preferences: preferences, observing: true,
                                               checkForWriter: checkForWriter)
        }
    }

    private func makeDatabaseAdminStatus(_ context: AdminContext, info: DatabaseAdminConnection,
                                         preferences: DatabaseAdminPreferences, observing: Bool,
                                         checkForWriter: () throws -> Void) rethrows -> DatabaseAdminStatus {
        let distribution = DatabaseAdminDistribution(prefix: context.settings.brewPrefix)
        let options = try databaseAdminPHP(distribution, preferences: preferences, checkForWriter: checkForWriter)
        try checkForWriter()
        let selection = defaultDatabaseAdminPHP(saved: preferences.phpSeries, options: options)
        let instance = try? databaseAdminInstance()
        var webReason = legacyDatabaseAdminNotice()
        let healthy: Bool
        if webReason != nil {
            healthy = false
        } else if observing && (instance != nil || hasAdminWebRecords) {
            healthy = (try? instance.map { instance in
                guard instance.target.id == context.target.id,
                      instance.target.creationID == context.target.creationID,
                      instance.settings == context.settings, try databaseAdminWebUses(context.target.id)
                else { return false }
                try verifyWebPin(instance)
                return databaseAdminResponding(instance, observing: true)
            }) == true
            if !healthy { webReason = coreText("dbAdmin.observe-web") }
        } else {
            healthy = instance.map { databaseAdminResponding($0) } ?? false
        }
        let block = databaseAdminBlock(distribution: distribution, series: selection, options: options)
        let allowAutomaticStart = context.permissions.state == .stopped && context.permissions.canStart
        let accountBlock: DatabaseAdminBlock? = switch info.accountState {
        case .unavailable: .accountUnavailable
        case .unconfigured: .unset
        default: nil
        }
        let openBlock = webReason ?? (allowAutomaticStart ? nil : context.permissions.connectionBlock)
            ?? accountBlock?.reason ?? block?.reason
        return DatabaseAdminStatus(
            connection: info, databaseRunning: context.block == nil,
            phpMyAdminVersion: distribution.version.brewReleaseVersion, phpMyAdminInstalled: distribution.version != .missing,
            phpOptions: options, selectedPHP: selection, instanceTarget: instance?.target.id, instanceRunning: healthy,
            instanceUnverifiedReason: webReason, instanceURL: healthy && instance?.target == context.target && instance?.settings == context.settings && info.configured ? instance?.url : nil,
            permissions: context.permissions, phpMyAdminBlock: openBlock,
            closePHPMyAdminBlock: webReason ?? (instance?.target.id == context.target.id && instance?.target.creationID == context.target.creationID
                ? nil : coreText("dbAdmin.no-web-for-target")), blocked: context.block ?? accountBlock ?? block)
    }

    public func setDatabaseAdminPHP(series: String) throws {
        try withDatabaseAdminLock {
            guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
            let settings = try locked { try readLocalSettings() }
            guard Discovery.php(in: settings.brewPrefix, fpmCommand: databaseAdminRuntime.run)
                .contains(where: { $0.series == series && $0.fpm != nil }) else {
                throw LocalWebError(StoredMessage(DatabaseAdminBlock.phpMissing.reasonKey))
            }
            var preferences = try databaseAdminPreferences()
            guard preferences.phpSeries != series else { return }
            if legacyDatabaseAdminNotice() == nil { try stopDatabaseAdminLocked() }
            preferences.phpSeries = series
            try writeDatabaseAdminPreferences(preferences)
        }
    }

    private func confirmAdminDatabaseRegistration(_ context: AdminContext) throws {
        if entryIsMissing(databaseRegistrationFile) {
            guard let process = context.target.process, let data = context.target.dataIdentity,
                  readRecord("mariadb", layout)?.dataDirectory == data,
                  try FolderIdentity(layout.data) == data else { throw CreationMismatch() }
            try requireServiceOrigin("mariadb", files: layout, process: process)
            try withDatabaseSocketPin(context.target.socket, process: process) { pin in
                var database = Database(settings: context.settings, layout: layout)
                database.pinnedSocket = pin
                try database.verifiedDatadir(starting: process)
                guard try FolderIdentity(layout.data) == data else { throw CreationMismatch() }
                try rememberNormalDatabase(database)
            }
        }
        try requireRegisteredDatabase(context.settings)
    }

    private func synchronizeDatabaseAdminAccount(_ context: AdminContext, hash: String, settingPassword: Bool) throws {
        let target = context.target
        if target.id == "stack" {
            try confirmAdminDatabaseRegistration(context)
            try trackWritableDatabases(target.registrations)
            var previous: [String: String] = [:]
            if !entryIsMissing(databaseGrantScopeFile) {
                try requirePrivateFile(databaseGrantScopeFile, mode: 0o600, type: S_IFREG)
                previous = try decode([String: String].self, from: databaseGrantScopeFile)
            }
            let possible = previous.merging(target.registrations) { _, new in new }
            try writePrivateFile(JSONEncoder().encode(possible), to: databaseGrantScopeFile)
        }
        try DatabaseAdminAccount.synchronize(target: target, hash: hash, settingPassword: settingPassword,
                                             beforeChange: { try stopDatabaseAdminLocked() }, query: context.query)
        if target.id == "stack" {
            try writePrivateFile(JSONEncoder().encode(target.registrations), to: databaseGrantScopeFile)
        }
    }

    public func setDatabaseAdminPassword(target id: String = "stack", password: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        let hash = try DatabaseAdminAccount.hash(password)
        try withDatabaseAdminLock {
            guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
            var preferences = try databaseAdminPreferences()
            try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true)
                try context.requireRunning()
                try synchronizeDatabaseAdminAccount(context, hash: hash, settingPassword: true)
                var markers = preferences.accounts ?? [:]
                markers[id] = .init(username: DatabaseAdminAccount.username,
                                    creationID: context.target.creationID, configuredAt: Date())
                preferences.accounts = markers
                try writeDatabaseAdminPreferences(preferences)
            }
        }
    }

    public func openDatabaseAdmin(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> URL {
        try openDatabaseAdminResult(target: id, expectedIdentity: expectedIdentity).url
    }

    public func openDatabaseAdminResult(target id: String, expectedIdentity: DatabaseAdminTargetIdentity?) throws -> (url: URL, startedDatabase: Bool) {
        try withDatabaseAdminLock {
            try locked {
                try requireCompatibleAdminWeb()
                let previous = databaseAdminRunningTarget()
                let oldProcess = readRecord("mariadb", layout)?.process
                var startedDatabase = false
                do {
                    let url = try openDatabaseAdminLocked(id, expectedIdentity: expectedIdentity, startedDatabase: &startedDatabase)
                    return (url, startedDatabase)
                }
                catch {
                    var failure = StoredMessage(error)
                    if let previous, databaseAdminRunningTarget() != previous {
                        failure = .joined([failure, StoredMessage("dbAdmin.previous-closed", previous.id)], separator: " ")
                    }
                    try rethrowAfterCleanup(LocalWebError(failure)) {
                        if id == "stack", oldProcess == nil, let hold = try databaseHold(),
                           let process = hold.process, readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent {
                            let current = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true)
                            if current.target.process == process, current.permissions.stopBlock == nil {
                                try stop("mariadb", expecting: process)
                                try removeIfPresent(databaseHoldFile)
                            }
                        }
                    }
                }
            }
        }
    }

    private func openDatabaseAdminLocked(_ id: String, expectedIdentity: DatabaseAdminTargetIdentity?, startedDatabase: inout Bool) throws -> URL {
        guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
        try requireStackAdminTarget(id, expectedIdentity)
        try recoverStoppedAdminStart()
        var preferences = try databaseAdminPreferences()
        var context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true, preparingStart: true)
        if context.permissions.state != .stopped { try context.requireRunning() }
        func requiredHash(_ context: AdminContext) throws -> String {
            let account = try context.account()
            if let hash = account.hash { return hash }
            let marked = preferences.accounts?[id]?.creationID == context.target.creationID && preferences.accounts?[id] != nil
            throw blockError(account.exists || marked ? .accountUnavailable : .unset)
        }
        if context.permissions.state == .running { _ = try requiredHash(context) }
        let settings = context.settings
        let distribution = DatabaseAdminDistribution(prefix: settings.brewPrefix)
        let options = databaseAdminPHP(distribution, preferences: preferences, checkForWriter: {})
        let series = defaultDatabaseAdminPHP(saved: preferences.phpSeries, options: options)
        let selected = options.first { $0.series == series }
        if let block = databaseAdminBlock(distribution: distribution, series: series, options: options) {
            throw blockError(block)
        }
        guard let selected, case .installed(let version) = distribution.version else {
            throw blockError(.requirementsUnavailable)
        }
        if context.permissions.state == .stopped {
            guard preferences.accounts?[id]?.username == DatabaseAdminAccount.username else { throw blockError(.unset) }
            guard preferences.accounts?[id]?.creationID == context.target.creationID else { throw blockError(.unset) }
            try acquireDatabaseHold(context)
            startedDatabase = true
            context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true)
        }
        try context.requireRunning()
        let target = context.target
        if let marker = preferences.accounts?[id], marker.creationID != target.creationID { throw blockError(.unset) }
        let hash = try requiredHash(context)
        try synchronizeDatabaseAdminAccount(context, hash: hash, settingPassword: false)
        func requireCurrentTarget() throws {
            let current = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true)
            try current.requireRunning()
            guard current.settings == settings, current.target == target,
                  try current.accountHash() != nil else { throw CreationMismatch() }
        }
        let executable = canonical(selected.fpm)
        let source = distribution.source
        if let current = try databaseAdminInstance(), current.target == target, current.series == selected.series,
           current.phpVersion == selected.version, current.executable == executable,
           current.distribution == source, current.version == version, databaseAdminResponding(current) {
            try verifyWebPin(current)
            try requireCurrentTarget()
            return current.url
        }

        try requireCurrentTarget()
        try stopDatabaseAdminLocked()
        preferences.phpSeries = selected.series
        let instance: DatabaseAdminInstance
        do {
            let port = try databaseAdminPort(saved: preferences.port, settings: settings)
            preferences.port = port
            instance = DatabaseAdminInstance(settings: settings, target: target, series: selected.series, phpVersion: selected.version,
                                             executable: executable, distribution: source, version: version, port: port)
            try startDatabaseAdmin(instance, settings: settings)
        } catch {
            try reportAdminWebStartFailure(error, stop: { try stopDatabaseAdminLocked() }) { failure in
                preferences.record(.init(distribution: version, phpVersion: selected.version, state: .startupError, detail: failure))
                try writeDatabaseAdminPreferences(preferences)
            }
        }
        do {
            try requireCurrentTarget()
            preferences.record(.init(distribution: version, phpVersion: selected.version, state: .verified, detail: nil))
            try writeDatabaseAdminPreferences(preferences)
        } catch {
            let failure = StoredMessage(error)
            do { try stopDatabaseAdminLocked() }
            catch { throw LocalWebError(.joined([failure, StoredMessage(error)], separator: "\n")) }
            throw error
        }
        return instance.url
    }

    public func databaseServiceStatus(target id: String) throws -> DatabaseServicePermissions {
        try withDatabaseAdminLock { try locked { try databaseAdminContext(id, expectedIdentity: nil).permissions } }
    }

    public func startDatabaseService(target id: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        try withDatabaseAdminLock {
            try locked {
                guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
                try requireStackAdminTarget(id, expectedIdentity)
                try recoverStoppedAdminStart()
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true, preparingStart: true)
                if let reason = context.permissions.startBlock { throw LocalWebError(reason) }
                try acquireDatabaseHold(context)
            }
        }
    }

    private func acquireDatabaseHold(_ context: AdminContext) throws {
        guard context.target.id == "stack", context.permissions.startBlock == nil else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        let db = Database(settings: context.settings, layout: layout)
        let directory = try DatabaseDirectoryRegistration(layout: layout, settings: context.settings)
        if context.permissions.state == .running { try confirmAdminDatabaseRegistration(context) }
        let existing = try databaseHold()
        if let existing, let process = context.target.process,
           existing.directory == directory, existing.process == process { return }
        if var existing, existing.process == nil, existing.directory == directory,
           let process = context.target.process, readRecord("mariadb", layout)?.databaseAdminIntent == existing.intent {
            if try context.accountHash() != nil { try trackWritableDatabases(context.target.registrations) }
            existing.process = process
            try writePrivateFile(JSONEncoder().encode(existing), to: databaseHoldFile)
            return
        }
        if context.permissions.state == .running, let existing,
           existing.directory != directory || existing.process != context.target.process {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        var hold = DatabaseAdminHold(directory: directory, process: context.target.process)
        try writePrivateFile(JSONEncoder().encode(hold), to: databaseHoldFile)
        var started: [String] = []
        do {
            if context.permissions.state == .stopped {
                try startDatabase(db, started: &started, adminIntent: hold.intent)
            }
            let current = try databaseAdminContext("stack", expectedIdentity: .stack, reconcileGrants: true)
            try current.requireRunning()
            guard current.target.dataIdentity == directory.data, let process = current.target.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            if try current.accountHash() != nil { try trackWritableDatabases(current.target.registrations) }
            hold.process = process
            try writePrivateFile(JSONEncoder().encode(hold), to: databaseHoldFile)
        } catch {
            try rethrowAfterCleanup(error) {
                if !started.isEmpty, let record = readRecord("mariadb", layout), record.databaseAdminIntent == hold.intent,
                   let process = owned(record) { try stop("mariadb", expecting: process) }
                else if !started.isEmpty && !entryIsMissing(layout.record("mariadb")) {
                    try recoverStoppedAdminStart()
                    if !entryIsMissing(layout.record("mariadb")) { return }
                }
                if existing == nil || context.permissions.state == .stopped { try removeIfPresent(databaseHoldFile) }
            }
        }
    }

    public func stopDatabaseService(target id: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        try withDatabaseAdminLock {
            try locked {
                let retryDeadline = ProcessInfo.processInfo.systemUptime + Self.serviceStopTimeout
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, reconcileGrants: true, responseRetryDeadline: retryDeadline)
                if let reason = context.permissions.stopBlock { throw LocalWebError(reason) }
                if let process = context.target.process {
                    try requireDatabasePeer(context.target.socket, process: process)
                    guard owned(readRecord("mariadb", layout)) == process else { throw CreationMismatch() }
                    try stop("mariadb", expecting: process)
                }
                try removeIfPresent(databaseHoldFile)
            }
        }
    }

    public func stopDatabaseAdmin(expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        guard !entryIsMissing(layout.root) else { return }
        try withDatabaseAdminLock {
            try requireCompatibleAdminWeb()
            if let expectedIdentity, let instance = try databaseAdminInstance() {
                guard instance.target.id == expectedIdentity.id, instance.target.creationID == expectedIdentity.creationID else {
                    throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
                }
            }
            try stopDatabaseAdminLocked(recoverIncomplete: true)
        }
    }

    package func beginDatabaseAdminTermination() { databaseAdminRuntime.beginTermination() }
    package func cancelDatabaseAdminTermination() { databaseAdminRuntime.cancelTermination() }

    package func stopDatabaseAdminBestEffort() {
        let stopped = DispatchGroup()
        DispatchQueue.global().async(group: stopped) {
            databaseAdminRuntime.beginTermination()
            guard !entryIsMissing(adminConfiguration.files.root) else { return }
            do { try stopDatabaseAdmin() }
            catch {
                Logger(subsystem: "org.localwebstack.app", category: "database-admin")
                    .error("DB administration cleanup failed: \(error.localizedDescription, privacy: .private)")
            }
        }
        _ = stopped.wait(timeout: .now() + 3)
    }

    private struct AdminContext {
        let settings: Settings
        let name: String
        let target: DatabaseAdminTarget
        let permissions: DatabaseServicePermissions
        var block: DatabaseAdminBlock? {
            switch permissions.state {
            case .running: nil
            case .stopped: .databaseStopped
            case .unverified: .databaseUnresponsive
            }
        }
        var observing = false
        let runQuery: (String, URL) throws -> String

        func query(_ sql: String) throws -> String {
            guard let process = target.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            return try withDatabaseSocketPin(target.socket, process: process, observing: observing) { try runQuery(sql, $0) }
        }

        func requireRunning() throws {
            if let reason = permissions.connectionBlock { throw LocalWebError(reason) }
        }

        func account() throws -> (hash: String?, exists: Bool) {
            try requireRunning()
            // Locked accounts include incomplete provisioning after an interrupted batch.
            let hash = try query("""
                SELECT JSON_VALUE(CASE WHEN JSON_VALUE(Priv, '$.plugin') = 'mysql_native_password'
                  AND (COALESCE(JSON_LENGTH(Priv, '$.auth_or'), 0) = 0 OR JSON_COMPACT(JSON_QUERY(Priv, '$.auth_or')) = '[{}]')
                  AND COALESCE(JSON_VALUE(Priv, '$.account_locked'), 'false') NOT IN ('true','1')
                  AND JSON_VALUE(Priv, '$.authentication_string') REGEXP '^[*][A-F0-9]{40}$'
                  THEN Priv ELSE '{"authentication_string":"unavailable"}' END, '$.authentication_string')
                FROM mysql.global_priv WHERE User = '\(DatabaseAdminAccount.username)' AND Host = 'localhost';
                """)
            return (matches(hash, #"^\*[A-F0-9]{40}\z"#) ? hash : nil, !hash.isEmpty)
        }

        func accountHash() throws -> String? { try account().hash }
    }

    private func databaseAdminContext(_ id: String, expectedIdentity: DatabaseAdminTargetIdentity?, observing: Bool = false,
                                      reconcileGrants: Bool = false, preparingStart: Bool = false,
                                      responseRetryDeadline: TimeInterval? = nil) throws -> AdminContext {
        try requireStackAdminTarget(id, expectedIdentity)
        let settings = try readLocalSettings()
        try requireRealDirectory(settings.sharedRoot)
        let sites = try SiteRegistry(settings).sites
        if reconcileGrants { try reconcileRemovedDatabaseGrants(sites, settings: settings, responseRetryDeadline: responseRetryDeadline) }
        func output(_ result: CommandResult) throws -> String {
            guard result.ok else { throw DatabaseAdminAccount.accessError }
            return result.text.trimmingCharacters(in: .newlines)
        }
        func permissions(_ observation: DatabaseServiceObservation, users: [String]) -> DatabaseServicePermissions {
            let connect = observation.reason ?? (observation.state == .stopped ? DatabaseAdminBlock.databaseStopped.reason : nil)
            let otherUsers = users.filter { $0 != coreText("dbAdmin.hold") }
            return .init(state: observation.state, reason: observation.reason, users: users, connectionBlock: connect,
                         startBlock: observation.reason,
                         stopBlock: observation.reason ?? (otherUsers.isEmpty ? nil : coreText("dbAdmin.in-use", otherUsers.joined(separator: ", "))))
        }
        let db = Database(settings: settings, layout: layout, responseRetryDeadline: responseRetryDeadline)
        var users: [String] = []
        var uncertain = false
        var pools: [String] = []
        do {
            if try databaseAdminWebUses(id) { users.append("phpMyAdmin") }
            pools = try deliveryPools()
        } catch {
            uncertain = true
        }
        let active = try publicationState()
        users += active.sites.sorted()
        let unexpectedDelivery: Bool
        if active.currentMode == .site {
            unexpectedDelivery = active.sites.isEmpty && (["apache"] + pools).contains { service in
                guard !entryIsMissing(layout.record(service)) else { return !entryIsMissing(layout.pid(service)) }
                let record = readRecord(service, layout)
                return record?.transition != .failed || record?.process != nil
            }
        } else {
            let expectedPool = active.php.map { "php-fpm-" + $0 }
            unexpectedDelivery = pools.contains { $0 != expectedPool }
        }
        if unexpectedDelivery { users.append(coreText("dbAdmin.site")) }
        let restores = try restoreFiles()
        let deletions = try deletionFiles()
        let fullRestore = try fs.contentsOfDirectory(atPath: layout.state.path).contains { name in
            guard name.hasPrefix(".full-restore-") else { return false }
            // Under both shutdown locks, freeze writes for the other sites. An
            // unrecognized record still blocks this, as does any normal admin operation.
            guard Database.shutdownPhase == "quit",
                  let journal = try? decodeUniqueRecord(BackupRestoreJournal.self, from: layout.state.appending(path: name)),
                  (try? backupJournal(journal.site.id).lastPathComponent) == name, sites.contains(journal.site),
                  (try? journal.recoveryActions()) != nil else { return true }
            return false
        }
        let maintenance = fullRestore || !restores.entries.isEmpty || !restores.problems.isEmpty ||
            !deletions.entries.isEmpty || !deletions.problems.isEmpty ||
            !entryIsMissing(layout.record(snapshotDatabaseService)) || !entryIsMissing(layout.pid(snapshotDatabaseService))
        var observation: DatabaseServiceObservation
        if uncertain {
            observation = .unknown("dbAdmin.usage-unverified")
        } else if maintenance {
            users.append(coreText("dbAdmin.maintenance"))
            observation = .unknown("dbAdmin.maintenance")
        } else {
            observation = observeDatabase(files: layout, settings: settings, socket: layout.socket("mariadb"), observing: observing) {
                try requireRegisteredDatabase(settings)
                try Endpoint.unix(layout.socket(snapshotDatabaseService).path).checkUnused(removeStaleSocket: false)
            } verifySQL: { pin in
                var pinned = db
                pinned.pinnedSocket = pin
                try pinned.verifiedDatadir()
                let fields = try output(pinned.databaseAdminQuery("SELECT @@socket, @@pid_file, @@skip_networking;"))
                guard fields == [layout.socket("mariadb").path, layout.pid("mariadb").path, "1"].joined(separator: "\t") else {
                    throw LocalWebError(StoredMessage("dbAdmin.identity"))
                }
                if !entryIsMissing(databaseRegistrationFile) { try requireRegisteredDatabase(settings) }
            }
        }
        if let hold = try databaseHold() {
            let directory = try DatabaseDirectoryRegistration(layout: layout, settings: settings)
            if observation.state != .stopped { users.append(coreText("dbAdmin.hold")) }
            if hold.directory != directory {
                observation = .unknown("dbAdmin.identity")
            } else if observation.state == .running {
                let pending = hold.process == nil && readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent
                if !pending && hold.process != observation.process { observation = .unknown("dbAdmin.identity") }
            } else if observation.state == .stopped, let recorded = hold.process,
                      serviceProcessState(recorded) != .stopped {
                observation = .unknown("dbAdmin.identity")
            }
        }
        var target = DatabaseAdminTarget(id: id, creationID: nil, sharedRoot: settings.sharedRoot,
                                         socket: layout.socket("mariadb"), schemas: [], dataIdentity: try? FolderIdentity(layout.data),
                                         process: observation.process)
        if observation.state == .running, let process = observation.process {
            try withDatabaseSocketPin(target.socket, process: process, observing: observing) { pin in
                var pinned = db
                pinned.pinnedSocket = pin
                var schemas: [String] = []
                for site in sites {
                    guard let schema = site.database, try pinned.contains(site) else { continue }
                    let store = GenerationStore(site: site, settings: settings, layout: layout)
                    try store.requireCurrentRegistration()
                    do { try store.checkOwnership { true } }
                    catch is CreationMismatch { continue }
                    schemas.append(schema)
                    target.registrations[schema] = site.id + ":" + (site.creationId?.uuidString ?? "")
                }
                target = DatabaseAdminTarget(id: id, creationID: nil, sharedRoot: settings.sharedRoot, socket: target.socket,
                                             schemas: schemas.sorted(), dataIdentity: target.dataIdentity,
                                             process: observation.process, registrations: target.registrations)
            }
        }
        return .init(settings: settings, name: DatabaseAdminServer.shared.label, target: target,
                     permissions: permissions(observation, users: users), observing: observing) { sql, pin in
            guard let process = observation.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            try requireDatabasePeer(target.socket, process: process)
            var pinned = db
            pinned.pinnedSocket = pin
            return try output(pinned.databaseAdminQuery(sql, socket: pin))
        }
    }

    private func connection(_ context: AdminContext, preferences: DatabaseAdminPreferences) throws -> DatabaseAdminConnection {
        let marker = preferences.accounts?[context.target.id]
        let recorded = marker?.username == DatabaseAdminAccount.username && marker?.creationID == context.target.creationID
        let state: DatabaseAdminAccountState
        if context.block == nil {
            let account = try context.account()
            if let marker, marker.creationID != context.target.creationID { state = .unconfigured }
            else if account.hash != nil { state = .verified }
            else { state = recorded || account.exists ? .unavailable : .unconfigured }
        } else {
            state = recorded ? .recorded : context.permissions.state == .stopped ? .unconfigured : .unverified
        }
        let instructions: String = switch state {
        case .verified: coreText("dbAdmin.login-steps")
        case .unavailable: DatabaseAdminBlock.accountUnavailable.nextAction
        case .unconfigured: DatabaseAdminBlock.unset.nextAction
        default: context.permissions.connectionBlock ?? coreText("dbAdmin.account.unverified")
        }
        return .init(target: .init(id: context.target.id, name: context.name), socket: context.target.socket,
                     username: DatabaseAdminAccount.username, configured: state == .verified,
                     instructions: instructions, accountState: state)
    }

    private func databaseAdminPreferences() throws -> DatabaseAdminPreferences {
        guard !entryIsMissing(adminPreferencesFile) else { return DatabaseAdminPreferences() }
        try requirePrivateFile(adminPreferencesFile, mode: 0o600, type: S_IFREG)
        return try decode(DatabaseAdminPreferences.self, from: adminPreferencesFile)
    }

    private func writeDatabaseAdminPreferences(_ preferences: DatabaseAdminPreferences) throws {
        var fields = try configurationObject(at: adminPreferencesFile)
        let updated = try configurationObject(JSONEncoder().encode(preferences))
        for key in ["phpSeries", "port"] { fields[key] = updated[key] }
        if let results = updated["results"] as? [[String: Any]] {
            let previous = fields["results"] as? [[String: Any]] ?? []
            fields["results"] = results.map { result in
                var entry = previous.first {
                    ($0["distribution"] as? String) == (result["distribution"] as? String)
                        && ($0["phpVersion"] as? String) == (result["phpVersion"] as? String)
                } ?? [:]
                for key in ["distribution", "phpVersion", "state", "detail"] { entry[key] = result[key] }
                return entry
            }
        }
        if let stack = (updated["accounts"] as? [String: Any])?["stack"] as? [String: Any] {
            var accounts = fields["accounts"] as? [String: Any] ?? [:]
            var current = accounts["stack"] as? [String: Any] ?? [:]
            for key in ["username", "creationID", "configuredAt"] { current[key] = stack[key] }
            accounts["stack"] = current
            fields["accounts"] = accounts
        }
        try writePrivateFile(JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), to: adminPreferencesFile)
    }

    private func databaseAdminPHP(_ distribution: DatabaseAdminDistribution,
                                  preferences: DatabaseAdminPreferences, checkForWriter: () throws -> Void) rethrows -> [DatabaseAdminPHP] {
        let version = distribution.version.brewReleaseVersion
        let requirements = distribution.requirements
        return try Discovery.php(in: distribution.prefix, fpmCommand: databaseAdminRuntime.run, checkForWriter: checkForWriter).compactMap { installation in
            try checkForWriter()
            guard let fpm = installation.fpm else { return nil }
            let probe = inspectDatabaseAdminPHP(installation, fpm: fpm, arguments: adminConfiguration.phpArguments,
                                                requirements: requirements, run: databaseAdminRuntime.run)
            let previous = preferences.result(distribution: version, phpVersion: probe.version)
            return DatabaseAdminPHP(series: installation.series, version: probe.version, fpm: fpm,
                                    compatibility: probe.block ?? previous?.state ?? .untested,
                                    reasons: probe.reasons, lastResult: previous?.state, lastError: previous?.detail?.display)
        }
    }

    private func databaseAdminBlock(distribution: DatabaseAdminDistribution,
                                    series: String?, options: [DatabaseAdminPHP]) -> DatabaseAdminBlock? {
        if distribution.version == .missing { return .distributionMissing }
        if distribution.requirements == nil || distribution.version == .installedUnknownVersion { return .requirementsUnavailable }
        if series == nil, !options.isEmpty { return .incompatible }
        guard let selected = options.first(where: { $0.series == series }) else { return .phpMissing }
        if selected.compatibility == .incompatible { return .incompatible }
        return nil
    }

    // 1.1.0 used a shorter, per-creation socket directory for long paths.
    private func isLegacyAdminTarget(_ target: DatabaseAdminTarget) -> Bool {
        guard target.id.hasPrefix("redmine:"), let creation = target.creationID else { return false }
        let id = String(target.id.dropFirst("redmine:".count))
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return false }
        let run = layout.root.appending(path: "redmine/" + id + "/run")
        if (try? Endpoint.unix(run.appending(path: "php.sock").path).address { _, _ in true }) == true {
            return target.socket.path == run.appending(path: "db.sock").path
        }
        let key = "\(layout.root.path)/\(id)/\(creation)"
        let short = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return target.socket.path == "/private/tmp/lws-r-\(geteuid())-\(short)/db.sock"
    }

    private func databaseAdminInstance() throws -> DatabaseAdminInstance? {
        guard !entryIsMissing(adminInstanceFile) else { return nil }
        let instance = try decodeUniqueRecord(DatabaseAdminInstance.self, from: adminInstanceFile)
        let config = adminConfiguration
        for service in ["apache", "php-fpm"] {
            let record = config.files.record(service)
            if !entryIsMissing(record) { _ = try decodeUniqueRecord(ServiceRecord.self, from: record) }
        }
        let target = instance.target
        let legacy = isLegacyAdminTarget(target)
        guard legacy || (target.id == "stack" && target.creationID == nil && target.socket.path == layout.socket("mariadb").path)
        else { throw LocalWebError(StoredMessage("dbAdmin.usage-unverified")) }
        if !entryIsMissing(config.documentRoot.appending(path: "config.inc.php")) {
            let socket = instance.target.socket
            let expected = instance.socketPin == nil ? socket : try webPin(instance, beside: socket, allowMissingDirectory: true)
            guard config.matchesGeneratedConfiguration(socket: expected) else {
                throw LocalWebError(StoredMessage("dbAdmin.usage-unverified"))
            }
        }
        if legacy { throw LocalWebError(StoredMessage("dbAdmin.legacy-web")) }
        return instance
    }

    package var adminWebBlockKey: String? {
        if hasAdminWebRecords {
            do { return try databaseAdminInstance() == nil ? "dbAdmin.usage-unverified" : nil }
            catch let error as LocalWebError where error.message == StoredMessage("dbAdmin.legacy-web") {
                return "dbAdmin.legacy-web"
            } catch { return "dbAdmin.usage-unverified" }
        }
        let config = adminConfiguration
        let residue = [config.documentRoot.appending(path: "config.inc.php"), config.sessions, config.temporary, config.phpSocket]
        guard residue.contains(where: { !entryIsMissing($0) }),
              !config.matchesGeneratedConfiguration(socket: layout.socket("mariadb")) else { return nil }
        return "dbAdmin.usage-unverified"
    }

    public func legacyDatabaseAdminNotice() -> String? {
        adminWebBlockKey.map { coreText($0) }
    }

    private func requireCompatibleAdminWeb() throws {
        if let adminWebBlockKey { throw LocalWebError(StoredMessage(adminWebBlockKey)) }
    }

    private func requireStackAdminTarget(_ id: String, _ expected: DatabaseAdminTargetIdentity?) throws {
        guard id == "stack", expected == nil || expected == .stack else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
        }
    }

    func databaseAdminPort(saved: UInt16?, settings: Settings) throws -> UInt16 {
        let excluded: Set<UInt16> = [3306, 8080, 8888, 8889, 9000, 18079, 18080, settings.sitePort, settings.healthPort]
        let legacy = legacyRedminePorts()
        func available(_ port: UInt16) -> Bool {
            !legacy.contains(port) && port >= 1024 && !(39200...39999).contains(port) && !excluded.contains(port) &&
                (try? Endpoint.tcp(port).checkUnused()) != nil
        }
        if let saved, available(saved) { return saved }
        for port in UInt16(40000)...UInt16(40799) where available(port) { return port }
        throw LocalWebError(StoredMessage("dbAdmin.no-port"))
    }

    private func databaseAdminResponding(_ instance: DatabaseAdminInstance, observing: Bool = false) -> Bool {
        let config = adminConfiguration
        guard let apache = owned(readRecord("apache", config.files)),
              let php = owned(readRecord("php-fpm", config.files)), php.executable == instance.executable.path,
              FastCGI.ping(config.phpSocket),
              systemCommand("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(apache.pid)", "-t",
                                              "-iTCP@127.0.0.1:\(instance.port)", "-sTCP:LISTEN"], timeout: 1) == "\(apache.pid)" else { return false }
        if observing {
            // A GET of the login form creates a PHP session. Check the running
            // FPM pool and the distribution served by this Apache separately.
            let file = config.documentRoot.appending(path: "robots.txt")
            guard canonical(file).path == file.path, let expected = try? String(contentsOf: file, encoding: .utf8),
                  !expected.isEmpty else { return false }
            return httpBody(instance.port, path: "/robots.txt") == expected
        }
        guard let page = httpBody(instance.port, path: "/") else { return false }
        return page.contains("name=\"pma_username\"") && page.contains("name=\"token\"")
    }

    private func startDatabaseAdmin(_ instance: DatabaseAdminInstance, settings: Settings) throws {
        let config = adminConfiguration
        let files = config.files
        for folder in [files.root, files.config, files.run, files.logs] {
            try directory(folder, privateAccess: true)
            try requirePrivateFile(folder, mode: 0o700, type: S_IFDIR)
        }
        let originFile = files.config.appending(path: "distribution.json")
        let origin = [instance.version, instance.distribution.path]
        let documentRoot = config.documentRoot
        if (try? decode([String].self, from: originFile)) != origin || entryIsMissing(documentRoot) {
            let staging = files.root.appending(path: ".www-\(UUID())")
            defer { try? removeIfPresent(staging) }
            try fs.copyItem(at: instance.distribution, to: staging)
            try removeIfPresent(staging.appending(path: "config.inc.php"))
            try removeIfPresent(documentRoot)
            try fs.moveItem(at: staging, to: documentRoot)
            try encode(origin, to: originFile)
        }
        try requireRealDirectory(documentRoot)
        guard let process = instance.target.process else { throw CreationMismatch() }
        let socket = try localSocket(for: instance.target)
        var recorded = instance
        let parent = try reserveWebPinDirectory(beside: socket)
        let pin = parent.appending(path: "s")
        do {
            recorded.webRoot = try FolderIdentity(files.root)
            recorded.pinDirectory = try FolderIdentity(parent)
            recorded.socketIdentity = try DatabaseSocketIdentity(socket)
            recorded.socketPin = parent.lastPathComponent + "/s"
            // Persist the exclusive directory identity before the socket link can exist.
            try writePrivateFile(JSONEncoder().encode(recorded), to: adminInstanceFile)
            guard try pinDatabaseSocket(socket, at: pin, process: process) == recorded.socketIdentity else { throw CreationMismatch() }
        } catch {
            if entryIsMissing(adminInstanceFile), let expected = recorded.pinDirectory, (try? FolderIdentity(parent)) == expected { _ = rmdir(parent.path) }
            throw error
        }
        // Persist the normal instance before creating any session residue.
        // The ordinary stop path can now identify even an incomplete start.
        for folder in [config.sessions, config.temporary] {
            guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            try requirePrivateFile(folder, mode: 0o700, type: S_IFDIR)
        }
        #if DEBUG
        try adminWebDirectoriesCreated?()
        #endif
        let phpContent = config.phpMyAdmin(target: instance.target, secret: randomSecret(), pinnedSocket: pin)
        try writePrivateFile(Data(phpContent.utf8), to: documentRoot.appending(path: "config.inc.php"), privateParent: false)
        try writePrivateFile(Data(try config.pool().utf8), to: config.phpConfig)
        try writePrivateFile(Data(try config.apache(settings: settings, port: instance.port).utf8), to: files.apache)
        try Endpoint.unix(config.phpSocket.path).checkUnused()

        let fpm = config.phpArguments + ["-y", config.phpConfig.path]
        let apache = ["-f", files.apache.path]
        guard command(instance.executable, fpm + ["-t"]).ok else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-configuration", "PHP-FPM"))
        }
        guard command(settings.httpd, apache + ["-t"]).ok else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-configuration", "Apache"))
        }
        try databaseAdminRuntime.launch {
            try spawn("php-fpm", executable: instance.executable, arguments: fpm + ["-F"], layout: files, environment: commandEnvironment, reapOnExit: true)
            try spawn("apache", executable: settings.httpd, arguments: apache + ["-DFOREGROUND"], layout: files, environment: commandEnvironment, reapOnExit: true)
        }
        guard eventually(seconds: 12, { databaseAdminRuntime.isTerminating || databaseAdminResponding(instance) }),
              !databaseAdminRuntime.isTerminating else {
            throw LocalWebError(StoredMessage("dbAdmin.login-not-ready", files.logs.path))
        }
        guard let apache = owned(readRecord("apache", files)), let php = owned(readRecord("php-fpm", files)) else { throw CreationMismatch() }
        recorded.webProcesses = ["apache": apache, "php-fpm": php]
        try writePrivateFile(JSONEncoder().encode(recorded), to: adminInstanceFile)
    }

    private func verifyWebPin(_ instance: DatabaseAdminInstance) throws {
        let socket = try localSocket(for: instance.target)
        guard let expected = instance.socketIdentity, let process = instance.target.process,
              try DatabaseSocketIdentity(socket).matchesLiveSocket(expected) else { throw CreationMismatch() }
        let pin = try webPin(instance, beside: socket)
        guard try DatabaseSocketIdentity(pin).matchesLiveSocket(expected) else { throw CreationMismatch() }
        try requireDatabasePeer(pin, process: process)
    }

    private func webPin(_ instance: DatabaseAdminInstance, beside socket: URL, allowMissingDirectory: Bool = false) throws -> URL {
        guard let name = instance.socketPin else { throw CreationMismatch() }
        let parent = socket.deletingLastPathComponent()
        if let expected = instance.pinDirectory {
            guard matches(name, #"^p[0-9a-f]{4}/s\z"#) else { throw CreationMismatch() }
            let directory = parent.appending(path: String(name.dropLast(2)))
            if allowMissingDirectory, entryIsMissing(directory) { return directory.appending(path: "s") }
            try requirePrivateFile(directory, mode: 0o700, type: S_IFDIR)
            guard try FolderIdentity(directory) == expected else { throw CreationMismatch() }
            return directory.appending(path: "s")
        }
        guard matches(name, #"^p[0-9a-f]{6}\z"#) else { throw CreationMismatch() }
        return parent.appending(path: name)
    }

    private func localSocket(for target: DatabaseAdminTarget) throws -> URL {
        let socket = layout.socket("mariadb")
        guard target.id == "stack", target.creationID == nil, socket.path == target.socket.path else {
            throw LocalWebError(StoredMessage("stack.foreign-service-record", target.id))
        }
        try requirePrivateFile(socket.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
        return socket
    }

    func stopDatabaseAdminLocked(recoverIncomplete: Bool = false) throws {
        let config = adminConfiguration
        let files = config.files
        guard !entryIsMissing(files.root) else { return }
        try requirePrivateFile(files.root, mode: 0o700, type: S_IFDIR)
        try requireCompatibleAdminWeb()
        let instance = try databaseAdminInstance()
        let original = try instance.map { try localSocket(for: $0.target) }
        func processState(_ process: ProcessIdentity) -> RecordedProcessState {
            #if DEBUG
            if let adminWebProcessCheck { return adminWebProcessCheck(process) }
            #endif
            return serviceProcessState(process)
        }
        var failures: [StoredMessage] = []
        for name in ["apache", "php-fpm"] {
            do {
                let file = files.record(name)
                var record = entryIsMissing(file) ? nil : try decode(ServiceRecord.self, from: file)
                if recoverIncomplete, record == nil, let root = instance?.webRoot,
                   root == (try FolderIdentity(files.root)), let child = instance?.webProcesses?[name],
                   processState(child) == .running {
                    let receipt = ServiceRecord(process: child, launchRoot: root)
                    try requireServiceOrigin(name, files: files, process: child, adminWeb: true, receipt: receipt)
                    if !entryIsMissing(files.pid(name)) {
                        guard try String(contentsOf: files.pid(name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == String(child.pid)
                        else { throw CreationMismatch() }
                    }
                    try encode(receipt, to: file)
                    record = receipt
                }
                if let receipt = instance?.webProcesses?[name], receipt != record?.process,
                   processState(receipt) != .stopped {
                    throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                }
                if let root = record?.launchRoot, root != (try FolderIdentity(files.root)) { throw CreationMismatch() }
                if record?.process == nil, !entryIsMissing(files.pid(name)) {
                    throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                }
                if let child = record?.process {
                    // A failed start can still be in the exec gate, or waiting to be reaped here.
                    let ready = eventually(seconds: 2) {
                        if let current = identity(child.pid), current.start == child.start, current != child {
                            return false
                        }
                        return processState(child) != .unknown
                    }
                    if ready, processState(child) == .running {
                        try requireServiceOrigin(name, files: files, process: child, adminWeb: true)
                        _ = signalOwned(child, SIGTERM)
                        _ = signalOwned(child, SIGCONT)
                    }
                    func stopped() -> Bool {
                        return processState(child) == .stopped
                    }
                    if !ready || !eventually(seconds: 8, stopped) {
                        // Recheck the recorded identity before escalating, including after a delayed exec.
                        if processState(child) == .running {
                            try requireServiceOrigin(name, files: files, process: child, adminWeb: true)
                            _ = signalOwned(child, SIGKILL)
                        }
                        guard eventually(seconds: 2, stopped) else {
                            throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                        }
                    }
                    try removeIfPresent(file)
                }
                try removeIfPresent(files.pid(name))
            } catch { failures.append(StoredMessage(error)) }
        }
        guard failures.isEmpty else { throw LocalWebError(.joined(failures, separator: "\n")) }
        if !entryIsMissing(config.phpSocket) { try Endpoint.unix(config.phpSocket.path).checkUnused() }
        if let instance, let original, instance.socketPin != nil {
            let pin = try webPin(instance, beside: original, allowMissingDirectory: true)
            if !entryIsMissing(pin) {
                guard let expected = instance.socketIdentity else {
                    throw LocalWebError(StoredMessage("dbAdmin.identity"))
                }
                let current = try DatabaseSocketIdentity(pin)
                if !current.matchesRecordedSocket(expected) {
                    guard current.matchesLiveSocket(expected), let process = instance.target.process else {
                        throw LocalWebError(StoredMessage("dbAdmin.identity"))
                    }
                    try requireDatabasePeer(pin, process: process)
                }
                try removeIfPresent(pin)
            }
            if instance.pinDirectory != nil, !entryIsMissing(pin.deletingLastPathComponent()), rmdir(pin.deletingLastPathComponent().path) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        try removeIfPresent(config.sessions)
        try removeIfPresent(config.temporary)
        if !entryIsMissing(config.documentRoot) {
            try requireRealDirectory(config.documentRoot)
            try removeIfPresent(config.documentRoot.appending(path: "config.inc.php"))
        }
        try removeIfPresent(adminInstanceFile)
    }
}

func reportAdminWebStartFailure(_ error: Error, stop: () throws -> Void,
                               record: (StoredMessage) throws -> Void) throws -> Never {
    var failure = StoredMessage(error)
    do { try stop() }
    catch { failure = .joined([failure, StoredMessage(error)], separator: "\n") }
    do { try record(failure) }
    catch { failure = .joined([failure, StoredMessage(error)], separator: "\n") }
    throw LocalWebError(failure)
}

func defaultDatabaseAdminPHP(saved: String?, options: [DatabaseAdminPHP]) -> String? {
    if let saved { return saved }
    let usable = options.filter { $0.compatibility != .incompatible && $0.compatibility != .requirementsUnavailable }
    return usable.first { $0.series == "8.5" }?.series ?? usable.last?.series
}

func inspectDatabaseAdminPHP(_ installation: PHPInstallation, fpm: URL, arguments: [String],
                             requirements: DatabaseAdminRequirements?, run: (URL, [String]) -> CommandResult)
    -> (version: String, block: DatabaseAdminCompatibility?, reasons: [String]) {
    let reported = BinaryVersion.read(fpm, arguments: arguments + ["-v"],
                                      pattern: #"^PHP ([0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.+_-]*) "#, run: run)
    guard case .installed(let version) = reported, version.hasPrefix(installation.series + ".") else {
        return (installation.version, .incompatible, [coreText("dbAdmin.php-inspection-failed")])
    }
    guard let requirements else {
        return (version, .requirementsUnavailable, [DatabaseAdminBlock.requirementsUnavailable.reason])
    }

    let output = run(fpm, arguments + ["-m"])
    guard output.ok, let modules = output.text.range(of: "[PHP Modules]"),
          let end = output.text[modules.upperBound...].range(of: "[Zend Modules]") else {
        return (version, .incompatible, [coreText("dbAdmin.php-inspection-failed")])
    }
    let loaded = Set(output.text[modules.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
    var reasons = requirements.extensions.filter { !loaded.contains($0) }.map { coreText("dbAdmin.extension-missing", $0) }
    if !requirements.versionMatches(version) { reasons.insert(coreText("dbAdmin.php-required", requirements.php), at: 0) }
    return (version, reasons.isEmpty ? nil : .incompatible, reasons)
}

private func blockError(_ block: DatabaseAdminBlock) -> LocalWebError {
    LocalWebError(.joined([StoredMessage(block.reasonKey), StoredMessage(block.nextActionKey)], separator: " "))
}
