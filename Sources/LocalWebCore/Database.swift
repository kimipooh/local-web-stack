import Foundation
import Darwin

public struct MariaDBRestartRequired: MessageError, Sendable {
    private static let restartMessage = StoredMessage("database.restart-mariadb-because-its-startup-data-directory")
    static var reason: String { restartMessage.display }
    let message: StoredMessage
    public var errorDescription: String? { message.display }

    init(_ message: StoredMessage = Self.restartMessage) { self.message = message }
    init(_ text: String) { self.init(.text(text)) }
}

struct Database {
    let settings: Settings
    let layout: Layout
    enum Target {
        case normal
        case staging(RestoreTransaction)
        case recovery(RestoreTransaction)
    }

    var service = "mariadb"
    var target: Target = .normal

    var dataDirectory: URL {
        if case .staging(let tx) = target { return layout.backups.appending(path: tx.candidate) }
        return layout.data
    }

    var environment: [String: String] {
        var env = commandEnvironment
        env["HOME"] = layout.root.path
        env["TMPDIR"] = layout.run.path
        return env
    }

    // All local MariaDB clients and server starts pass here. Only this identity probe
    // may connect before verification, including bootstrap before lw_admin exists.
    @discardableResult
    func verifiedDatadir(allowStopped: Bool = false, inspectingRecoveryCopy: Bool = false) throws -> URL? {
        let stack = LocalStack(home: layout.root)
        do {
            var allowed = [dataDirectory]
            switch target {
            case .normal:
                let records = try stack.restoreFiles()
                guard records.problems.isEmpty else { throw LocalWebError(.joined(records.problemMessages, separator: "\n")) }
                for (_, tx) in records.entries {
                    _ = try stack.restoreWasSwapped(tx, allowDiscardedCopy: tx.allowsDiscardedCopy)
                }
            case .staging(let tx):
                guard try !stack.restoreWasSwapped(tx) else { throw CreationMismatch() }
            case .recovery(let tx):
                let swapped = try stack.restoreWasSwapped(tx, allowDiscardedCopy: true)
                let copy = layout.backups.appending(path: tx.candidate)
                if inspectingRecoveryCopy, !swapped, !entryIsMissing(copy) { allowed.append(copy) }
            }
            let identities = try allowed.map(FolderIdentity.init)
            let record = readRecord(service, layout)
            guard let process = owned(record) else {
                let socket = layout.socket(service)
                if !entryIsMissing(socket) { try Endpoint.unix(socket.path).checkUnused(removeStaleSocket: false) }
                guard allowStopped else { throw LocalWebError(StoredMessage("database.mariadb-stopped")) }
                return nil
            }
            guard let startupDirectory = record?.dataDirectory else {
                throw MariaDBRestartRequired()
            }
            let probe = command(settings.client, clientArguments(user: NSUserName()) +
                ["--connect-timeout=1", "--batch", "--raw", "--skip-column-names"], input: "SELECT @@datadir;",
                environment: environment, timeout: 2)
            let path = probe.text.trimmingCharacters(in: .newlines)
            guard probe.ok, path.hasPrefix("/") else { throw LocalWebError(StoredMessage("database.cannot-identify-running-mariadb-data-directory")) }
            let running = canonical(URL(fileURLWithPath: path))
            guard let index = allowed.firstIndex(where: { canonical($0).path == running.path }),
                  try FolderIdentity(running) == identities[index],
                  startupDirectory == identities[index],
                  owned(readRecord(service, layout)) == process else {
                throw LocalWebError(StoredMessage("database.running-mariadb-data-directory-does-not-match"))
            }
            return running
        } catch let restart as MariaDBRestartRequired {
            throw restart
        } catch {
            throw LocalWebError(.joined([
                .localized("database.check-interrupted-restores-site-interrupted-restores", [StoredMessage(error)]),
                StoredMessage("database.run-site-resume-restore-id-id-resume"),
            ], separator: ""))
        }
    }

    private func checkedClient(_ executable: URL, _ arguments: [String], input: String = "",
                               environment: [String: String], timeout: Double,
                               inputFile: URL? = nil, outputFile: URL? = nil) throws -> CommandResult {
        try verifiedDatadir()
        return command(executable, arguments, input: input, environment: environment, timeout: timeout,
                       inputFile: inputFile, outputFile: outputFile)
    }

    private func connect(as name: String, password: String? = nil, sql: String, timeout: Double = 0.9,
                         raw: Bool = false) throws -> CommandResult {
        var env = environment
        env["MYSQL_PWD"] = password
        return try checkedClient(settings.client, clientArguments(user: name) +
            ["--connect-timeout=1", "--batch", "--skip-column-names"] + (raw ? ["--raw"] : []),
            input: sql, environment: env, timeout: timeout)
    }

    func initialize() throws {
        let system = layout.data.appending(path: "mysql")
        if fs.fileExists(atPath: system.path) { return }
        guard try fs.contentsOfDirectory(atPath: layout.data.path).isEmpty else {
            throw LocalWebError(StoredMessage("database.mariadb-data-directory-contains-unrecognized-files"))
        }
        let stage = layout.root.appending(path: "mariadb-init-\(UUID().uuidString)")
        try directory(stage, privateAccess: true)
        defer { try? removeIfPresent(stage) }
        let install = settings.maria.appending(path: "bin/mariadb-install-db")
        let result = command(install, ["--no-defaults", "--basedir=\(settings.maria.path)",
                                       "--datadir=\(stage.path)", "--auth-root-authentication-method=socket",
                                       "--auth-root-socket-user=\(NSUserName())",
                                       "--skip-test-db", "--skip-name-resolve"],
                             environment: environment, timeout: 45)
        guard result.ok, fs.fileExists(atPath: stage.appending(path: "mysql").path) else {
            // The installer may include transient credentials in its output.
            throw LocalWebError(StoredMessage("database.cannot-initialize-app-s-mariadb-data-directory", String(describing: result.code)))
        }
        try fs.removeItem(at: layout.data)
        try fs.moveItem(at: stage, to: layout.data)
    }

    func prepare(_ sites: [Site]) throws {
        try verifiedDatadir()
        let accounts: Accounts
        if fs.fileExists(atPath: layout.account.path) {
            accounts = try decode(Accounts.self, from: layout.account)
            guard ([accounts.admin, accounts.monitor] + accounts.sites.values).allSatisfy({
                matches($0, #"^[0-9a-f]{64}\z"#)
            }) else { throw LocalWebError(StoredMessage("database.database-credentials-file-has-an-invalid-format")) }
        } else {
            accounts = Accounts(admin: randomSecret(), monitor: randomSecret(), sites: [:])
        }
        var updated = accounts
        let withDB = sites.filter { $0.database != nil }
        for site in withDB where updated.sites[site.id] == nil {
            updated.sites[site.id] = randomSecret()
        }
        try encode(updated, to: layout.account)
        try privateMode(layout.account)
        let bootstrap = NSUserName()
        let sql = """
            CREATE USER IF NOT EXISTS 'lw_admin'@'localhost' IDENTIFIED BY '\(updated.admin)';
            ALTER USER 'lw_admin'@'localhost' IDENTIFIED BY '\(updated.admin)';
            GRANT ALL PRIVILEGES ON *.* TO 'lw_admin'@'localhost';
            CREATE USER IF NOT EXISTS 'lw_monitor'@'localhost' IDENTIFIED BY '\(updated.monitor)';
            ALTER USER 'lw_monitor'@'localhost' IDENTIFIED BY '\(updated.monitor)';
            """
        guard try connect(as: bootstrap, sql: sql, timeout: 3).ok else {
            throw LocalWebError(StoredMessage("database.cannot-prepare-mariadb-administration-monitoring-accounts"))
        }
        for site in withDB {
            guard let schema = site.database, let password = updated.sites[site.id] else { continue }
            // Database-level grants treat unescaped underscores as wildcards.
            let grantName = schema.replacingOccurrences(of: "_", with: "\\_")
            let sql = """
                CREATE DATABASE IF NOT EXISTS `\(schema)`;
                CREATE USER IF NOT EXISTS '\(schema)'@'localhost' IDENTIFIED BY '\(password)';
                ALTER USER '\(schema)'@'localhost' IDENTIFIED BY '\(password)';
                GRANT ALL PRIVILEGES ON `\(grantName)`.* TO '\(schema)'@'localhost';
                """
            guard try connect(as: bootstrap, sql: sql, timeout: 3).ok else {
                throw LocalWebError(StoredMessage("database.cannot-prepare-database-site", String(describing: site.id)))
            }
            let destination = siteConfig(site.id, layout: layout)
            try save("""
                <?php
                return [
                    'socket' => '\(phpString(layout.socket(service).path))',
                    'database' => '\(schema)',
                    'user' => '\(schema)',
                    'password' => '\(password)',
                ];
                """, to: destination)
            try privateMode(destination)
        }
    }

    func ping() -> Bool {
        guard let accounts = try? decode(Accounts.self, from: layout.account) else { return false }
        guard let result = try? connect(as: "lw_monitor", password: accounts.monitor, sql: "SELECT 1;") else { return false }
        return result.ok && result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    func serverValue(_ sql: String) throws -> String {
        let accounts = try decode(Accounts.self, from: layout.account)
        let result = try connect(as: "lw_admin", password: accounts.admin, sql: sql + ";", timeout: 10)
        guard result.ok else { throw LocalWebError(StoredMessage("database.cannot-retrieve-mariadb-information")) }
        return result.text.trimmingCharacters(in: .newlines)
    }

    func contains(_ site: Site) throws -> Bool {
        guard let schema = site.database else { return false }
        return try serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)'") == "1"
    }

    func dump(_ site: Site, to destination: URL, live: Bool = false, asAdministrator: Bool = false) throws {
        let accounts = try decode(Accounts.self, from: layout.account)
        guard let schema = site.database,
              let password = asAdministrator ? accounts.admin : accounts.sites[site.id], try contains(site) else {
            throw LocalWebError(StoredMessage("database.there-no-database-save"))
        }
        let lockWrites: Bool
        if live {
            let count = try serverValue("""
                SELECT COUNT(*) FROM information_schema.TABLES
                WHERE TABLE_SCHEMA = '\(schema)' AND ENGINE IS NOT NULL AND ENGINE <> 'InnoDB'
                """)
            guard let tables = Int(count) else { throw LocalWebError(StoredMessage("database.cannot-verify-table-storage-engines")) }
            lockWrites = tables > 0
        } else {
            lockWrites = false
        }
        // Nontransactional tables need a stable read view. The local admin has the RELOAD
        // privilege needed for the dump tool's global read lock. Dump only the selected schema.
        let consistency = lockWrites ? ["--lock-all-tables"] : ["--single-transaction", "--skip-lock-tables"]
        var env = environment
        env["MYSQL_PWD"] = lockWrites ? accounts.admin : password
        let utility = settings.maria.appending(path: "bin/mariadb-dump")
        let selection = (asAdministrator ? ["--databases"] : []) + ["--", schema]
        let result = try checkedClient(utility, clientArguments(user: lockWrites || asAdministrator ? "lw_admin" : schema) + consistency + [
            "--no-tablespaces", "--hex-blob", "--routines", "--triggers", "--events",
        ] + selection, environment: env, timeout: 180, outputFile: destination)
        guard result.ok else {
            throw LocalWebError(StoredMessage("database.mariadb-dump-failed-exit-code", String(describing: result.code)))
        }
    }

    func requireUnusedSchema(_ schema: String) throws {
        let result = try connect(as: NSUserName(), sql: """
            SELECT (SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)') +
                   (SELECT COUNT(*) FROM mysql.user WHERE User = '\(schema)' AND Host = 'localhost');
            """, timeout: 5)
        guard result.ok else { throw LocalWebError(StoredMessage("database.cannot-verify-mariadb-database-account")) }
        guard result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw LocalWebError(StoredMessage("database.local-database-or-account-same-name-already", String(describing: schema)))
        }
    }

    func dropDatabase(_ schema: String) throws {
        guard try connect(as: NSUserName(), sql: "DROP DATABASE IF EXISTS `\(schema)`;", timeout: 30).ok else {
            throw LocalWebError(StoredMessage("database.cannot-confirm-deletion-local-database", String(describing: schema)))
        }
    }

    func dropAccount(_ schema: String) throws {
        guard try connect(as: NSUserName(), sql: "DROP USER IF EXISTS '\(schema)'@'localhost';", timeout: 30).ok else {
            throw LocalWebError(StoredMessage("database.cannot-confirm-deletion-account", String(describing: schema)))
        }
    }

    func dropSchema(_ schema: String) throws {
        try dropDatabase(schema)
        try dropAccount(schema)
    }

    func deleteWithRecovery(_ site: Site, backup: URL?,
                            perform: (DeletionStep, () throws -> Void) throws -> Void) throws {
        guard let schema = site.database else { return }
        let account = "'\(schema)'@'localhost'"
        func accountExists() throws -> Bool {
            let result = try connect(as: NSUserName(), sql: "SELECT COUNT(*) FROM mysql.user WHERE User = '\(schema)' AND Host = 'localhost';")
            let count = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.ok, ["0", "1"].contains(count) else { throw LocalWebError(StoredMessage("database.cannot-verify-account-delete")) }
            return count == "1"
        }
        // Keep the server's authentication and grants in memory until both drops complete.
        var accountSQL: String?
        if try accountExists() {
            let user = try connect(as: NSUserName(), sql: "SHOW CREATE USER \(account);", raw: true)
            let grants = try connect(as: NSUserName(), sql: "SHOW GRANTS FOR \(account);", raw: true)
            let create = user.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t").last ?? ""
            guard user.ok, grants.ok, create.hasPrefix("CREATE USER "), !grants.text.isEmpty else {
                throw LocalWebError(StoredMessage("database.cannot-retrieve-account-settings-before-deletion"))
            }
            accountSQL = ([create] + grants.text.split(separator: "\n").map(String.init)).joined(separator: ";\n") + ";"
        }
        var accountAttempted = false
        var databaseDropped = false
        do {
            try perform(.database) {
                if backup != nil {
                    try dropDatabase(schema)
                    databaseDropped = true
                }
            }
            try perform(.account) {
                if accountSQL != nil {
                    accountAttempted = true
                    try dropAccount(schema)
                }
            }
        } catch {
            #if DEBUG
            if error is DeletionInterruption { throw error }
            #endif
            // A newly observed owner also rules out restoring the old dump into that schema.
            if error is CreationMismatch || error is DeletionFolderConflict { throw error }
            var pending: [String] = []
            if accountAttempted, let accountSQL {
                do {
                    if try !accountExists(), try !connect(as: NSUserName(), sql: accountSQL, timeout: 30).ok {
                        pending.append(coreText("database.restore-account-privileges"))
                    }
                } catch { pending.append(coreText("database.check-restore-account-state")) }
            }
            if let backup {
                do {
                    if try !contains(site) {
                        let result = try checkedClient(settings.client, clientArguments(user: NSUserName()) +
                            ["--binary-mode", "--local-infile=0", "--skip-reconnect", "--batch"],
                            environment: environment, timeout: 180, inputFile: backup)
                        if !result.ok { pending.append(coreText("database.restore-database")) }
                    } else {
                        // An interrupted DROP can leave a partial schema. Preserve it for inspection.
                        pending.append(coreText("database.compare-existing-database-dump"))
                    }
                } catch { pending.append(coreText("database.check-restore-database-state")) }
            }
            let status = databaseDropped ? coreText("database.database-deleted-account-deletion-unconfirmed") : error.localizedDescription
            guard pending.isEmpty else {
                let dump = backup.map(\.path) ?? coreText("database.none-no-database-existed-before-deletion")
                throw LocalWebError(.joined([
                    StoredMessage("database.incomplete-pre-deletion-dump", status, pending.joined(separator: Localization.listSeparator), dump),
                    StoredMessage("database.this-operation-targets-app-s-mariadb-instance"),
                    StoredMessage("database.sql-dump-was-kept"),
                ], separator: ""))
            }
            throw LocalWebError(StoredMessage("database.database-account-were-restored-their-pre-deletion", String(describing: status)))
        }
    }

    func forgetCredentials(for id: String) throws {
        guard !entryIsMissing(layout.account) else { return }
        var accounts = try decode(Accounts.self, from: layout.account)
        guard accounts.sites.removeValue(forKey: id) != nil else { return }
        try encode(accounts, to: layout.account)
        try privateMode(layout.account)
    }

    func replace(_ site: Site, sql: URL, collation: String?, mysql80Defaults: Bool = false) throws {
        let accounts = try decode(Accounts.self, from: layout.account)
        guard let schema = site.database, let password = accounts.sites[site.id] else {
            throw LocalWebError(StoredMessage("database.site-account-restore-missing"))
        }
        let clause = collation.map { " COLLATE \($0)" } ?? ""
        let setup = try connect(as: "lw_admin", password: accounts.admin,
                            sql: "DROP DATABASE IF EXISTS `\(schema)`; CREATE DATABASE `\(schema)`\(clause);",
                            timeout: 30)
        guard setup.ok else { throw LocalWebError(StoredMessage("database.cannot-create-database-restore")) }
        var env = environment
        env["MYSQL_PWD"] = password
        let migration = mysql80Defaults
            ? ["--init-command=SET SESSION character_set_collations = 'utf8mb3=utf8mb3_general_ci'"]
            : []
        let result = try checkedClient(settings.client, clientArguments(user: schema) + migration + [
            "--binary-mode", "--local-infile=0", "--skip-reconnect", "--batch", "--database=\(schema)",
        ], environment: env, timeout: 180, inputFile: sql)
        guard result.ok else {
            let line = result.text.range(of: #"ERROR [0-9]+ \([A-Z0-9]+\)( at line [0-9]+)?"#,
                                         options: .regularExpression).map { String(result.text[$0]) }
            throw LocalWebError(.localized("database.sql-restore-failed", [line.map(StoredMessage.text) ?? StoredMessage("database.exit-code", String(result.code))]))
        }
    }

    private func clientArguments(user: String) -> [String] {
        ["--no-defaults", "--protocol=socket", "--socket=\(layout.socket(service).path)", "--user=\(user)"]
    }

    func privateMode(_ url: URL) throws {
        guard chmod(url.path, 0o600) == 0 else { throw LocalWebError(StoredMessage("database.cannot-set-permissions-database-settings-file")) }
    }

    private func phpString(_ string: String) -> String {
        string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }
}
