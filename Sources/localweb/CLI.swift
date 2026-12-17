import Darwin
import Foundation
import LocalWebCore

private func cliText(_ key: String, _ arguments: String...) -> String {
    Localization.text("cli." + key, arguments: arguments)
}

private struct UsageError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private struct RestartGuidance: LocalizedError {
    let errorDescription: String?
}

private struct MAMPWarning: Error {
    let text: String
}

private struct Options {
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ words: ArraySlice<String>, values keys: Set<String> = [], flags allowed: Set<String> = [],
         reportOption: Bool = true) throws {
        var args = Array(words)
        while !args.isEmpty {
            let option = args.removeFirst()
            if allowed.contains(option), flags.insert(option).inserted { continue }
            guard keys.contains(option), values[option] == nil,
                  let value = args.first, !value.hasPrefix("--"), !value.isEmpty else {
                throw UsageError(cliText("invalid-option") + (reportOption ? ": \(option)" : ""))
            }
            values[option] = args.removeFirst()
        }
    }

    func require(_ key: String) throws -> String {
        guard let value = values[key] else { throw UsageError(cliText("required-option", key)) }
        return value
    }
}

@main
struct CLI {
    static func main() async {
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch let warning as MAMPWarning {
            FileHandle.standardError.write(Data((warning.text + "\n").utf8))
            exit(1)
        }
        catch {
            var arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "--home" { arguments = Array(arguments.dropFirst(2)) }
            let fullDelete = arguments.prefix(2).elementsEqual(["site", "delete"]) && arguments.contains("--full-backup")
            if arguments.first == "site-backup" || fullDelete, arguments.contains("--json"),
               let json = try? JSONEncoder().encode(["error": error.localizedDescription]) {
                FileHandle.standardError.write(json + Data([10]))
            } else {
                FileHandle.standardError.write(Data(("localweb: \(error.localizedDescription)\n").utf8))
            }
            exit(error is UsageError ? 2 : 1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        var args = arguments
        var home: String?
        if args.first == "--home" {
            guard args.count > 1, !args[1].isEmpty, !args[1].hasPrefix("--") else {
                throw UsageError(cliText("home-required"))
            }
            home = args[1]
            args.removeFirst(2)
        }
        guard let name = args.first else { print(help); return }
        let rest = args.dropFirst()
        switch name {
        case "--version":
            _ = try Options(rest)
            print("localweb \(LocalStack.version)")
            return
        case "--help", "help":
            _ = try Options(rest)
            print(help)
            return
        case "site-backup" where rest.first == "--help" || rest.first == "help":
            _ = try Options(rest.dropFirst())
            print(cliText("backup-usage"))
            return
        case "php":
            guard rest.first == "list" else { throw UsageError(cliText("php-usage")) }
            _ = try Options(rest.dropFirst(), flags: ["--reload"])
            print(cliText("php-columns"))
            for php in Discovery.php() {
                print([php.series, php.version, php.cli.path, php.fpm?.path ?? "—", php.fpm == nil ? cliText("unavailable") : cliText("available")]
                    .joined(separator: "\t"))
            }
            return
        default:
            break
        }

        let environment = LocalEnvironmentPreferences().resolve(explicitHome: home.map(fileURL))
        if let warning = environment.warning {
            FileHandle.standardError.write(Data(("localweb: \(warning)\n").utf8))
        }
        let stack = LocalStack(home: environment.current)
        if name == "site-backup" {
            let invoked = CommandLine.arguments[0]
            let executable = invoked.contains("/") ? URL(fileURLWithPath: invoked).path : Bundle.main.executablePath ?? invoked
            var command = shellArgument(executable)
            if home != nil || environment.usesEnvironmentVariable {
                command += " --home " + shellArgument(stack.home.path)
            }
            return try fullBackup(rest, stack: stack, retryCommand: command)
        }
        if name == "doctor" {
            _ = try Options(rest)
            print(stack.diagnosticReport().joined(separator: "\n"))
            return
        }

        if ["start", "htdocs", "save", "status", "db-admin"].contains(name),
           let notice = stack.legacyDatabaseAdminNotice() {
            FileHandle.standardError.write(Data((notice + "\n").utf8))
        }
        var siteID: String?
        do {
            try await execute(name, rest, stack: stack, siteID: &siteID)
        } catch let failure as MAMPImportFailure {
            let guidance = failure.requiresDatabaseRestart ? "\n" + restartGuidance(stack: stack, siteID: siteID) : ""
            throw MAMPWarning(text: stack.redacted(failure.localizedDescription + guidance))
        } catch let restart as MariaDBRestartRequired {
            throw RestartGuidance(errorDescription: restart.localizedDescription + "\n" + restartGuidance(stack: stack, siteID: siteID))
        }
    }

    private static func restartGuidance(stack: LocalStack, siteID: String?) -> String {
        let command = "localweb --home \(shellArgument(stack.home.path))"
        let start = siteID.map { cliText("restart-site", "\(command) start \(shellArgument($0))") } ?? cliText("restart-site-id")
        return cliText("restart-guidance", "\(command) stop", start)
    }

    private static func withMAMPWarning<T>(at stage: MAMPSiteImportStage, _ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch { throw MAMPImportFailure.wrapping(error, at: stage) }
    }

    private static func shellArgument(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func execute(_ name: String, _ rest: ArraySlice<String>, stack: LocalStack,
                                siteID: inout String?) async throws {
        switch name {
        case "init":
            let options = try Options(rest, values: ["--shared-root"])
            try stack.initialize(sharedRoot: fileURL(options.require("--shared-root")))
        case "ports":
            let options = try Options(rest, values: ["--site", "--health"])
            guard let site = try UInt16(options.require("--site")),
                  let health = try UInt16(options.require("--health")) else {
                throw UsageError(cliText("integer-ports"))
            }
            try stack.setPorts(site: site, health: health)
        case "db-admin":
            try databaseAdmin(rest, stack: stack)
        case "site":
            try site(rest, stack: stack, siteID: &siteID)
        case "start":
            siteID = try optionalSite(rest)
            try stack.start(site: siteID)
        case "htdocs":
            guard rest.first == "start" else { throw UsageError(cliText("htdocs-usage")) }
            let options = try Options(rest.dropFirst(), values: ["--php"])
            if let reason = try stack.startHtdocs(php: options.values["--php"]) { print(reason) }
        case "save":
            if rest.first == "--keep-running" {
                guard let id = try optionalSite(rest.dropFirst()) else { throw UsageError(cliText("site-required")) }
                siteID = id
                var cleanup: String?
                if let generation = try stack.saveKeepingServices(site: id, onCleanup: { cleanup = $0 }) {
                    print(cliText("saved-generation", id, generation.id, generation.createdAt.formatted(.dateTime.locale(Locale(identifier: Localization.language)))))
                    if let cleanup { print(cleanup) }
                } else {
                    print(cliText("no-changes", id))
                }
            } else {
                siteID = try optionalSite(rest)
                for message in try stack.save(site: siteID) { print(message) }
            }
        case "sync":
            guard rest.first == "status" else { throw UsageError(cliText("sync-usage")) }
            siteID = try optionalSite(rest.dropFirst())
            for message in try stack.syncStatus(site: siteID) { print(message) }
        case "restore":
            guard let site = rest.first, !site.hasPrefix("--") else { throw UsageError(cliText("site-required")) }
            let options = try Options(rest.dropFirst(), values: ["--generation"])
            siteID = site
            try stack.restore(site: site, generation: options.require("--generation"))
        case "migrate":
            switch rest.first {
            case "mamp-site":
                let options = try Options(rest.dropFirst(), values: ["--folder", "--id", "--path", "--php", "--name"])
                let result = try stack.importMAMPSite(
                    folder: fileURL(options.require("--folder")), id: options.require("--id"),
                    path: options.values["--path"], name: options.values["--name"], php: options.values["--php"]
                ) { stage in
                    FileHandle.standardError.write(Data((stage.progressLabel + "\n").utf8))
                }
                print(cliText("site-url", result.url.absoluteString))
                print(cliText("migration-job", result.job.path))
                for warning in result.warnings {
                    FileHandle.standardError.write(Data((cliText("warning", warning) + "\n").utf8))
                }
            case "check-datadir":
                _ = try Options(rest.dropFirst())
                try stack.verifyMigrationDatabase()
            case "mamp-inspect":
                _ = try Options(rest.dropFirst())
                print(try Discovery.inspectMAMP().joined(separator: "\n"))
            case "mamp-dump":
                let options = try Options(rest.dropFirst(), values: ["--databases"])
                let names = try options.require("--databases").components(separatedBy: ",")
                print(try withMAMPWarning(at: .dump) { try stack.dumpMAMP(databases: names).path })
            case "mamp-compare":
                let options = try Options(rest.dropFirst(), values: ["--migration"])
                let job = try fileURL(options.require("--migration"))
                for result in try withMAMPWarning(at: .compare, { try stack.compareMAMP(job: job) }) { print(result) }
            case "mamp-import":
                let options = try Options(rest.dropFirst(), values: ["--migration", "--site"], flags: ["--keep-database-running"])
                let id = try options.require("--site")
                siteID = id
                let job = try fileURL(options.require("--migration"))
                try withMAMPWarning(at: .database) {
                    try stack.importMAMP(site: id, job: job, keepDatabaseRunning: options.flags.contains("--keep-database-running"))
                }
            default:
                throw UsageError(cliText("migrate-usage"))
            }
        case "stop":
            _ = try Options(rest)
            if let reason = try stack.stop() { print(reason) }
        case "status":
            let options = try Options(rest, flags: ["--json", "--check-pages"])
            let checkPages = options.flags.contains("--check-pages")
            if options.flags.contains("--json") {
                print(try await statusJSON(stack: stack, checkPages: checkPages))
            } else {
                let status = try await stack.status(checkPages: checkPages)
                let format = ISO8601DateFormatter()
                for service in status.services {
                    var text = "\(service.service)  \(service.state.label)  \(format.string(from: service.checkedAt))"
                    if let message = service.error { text += "  \(message)" }
                    print(text)
                }
                if checkPages { fflush(nil) }
                let checked = await stack.completingPageChecks(in: status)
                for site in checked.sites {
                    var text = "site \(site.id)  \(site.php.map { "PHP \($0)" } ?? "static")"
                    if let version = site.version { text += "  " + cliText("actual-php", version) }
                    if let message = site.error {
                        text += "  " + (site.requiresReview == true ? cliText("requires-review", message) : message)
                    }
                    print(text)
                }
                print("mode \(status.mode.rawValue)" + (status.php.map { "  PHP \($0)" } ?? ""))
            }
        case "logs":
            guard rest.count == 1, let service = rest.first else { throw UsageError(cliText("logs-usage")) }
            print(try stack.logs(service), terminator: "")
        default:
            throw UsageError(cliText("unknown-command", name))
        }
    }

    private static func fullBackup(_ rest: ArraySlice<String>, stack: LocalStack, retryCommand: String) throws {
        guard let action = rest.first else { throw UsageError(cliText("backup-usage")) }
        var values: Set<String> = ["--vault"]
        var flags: Set<String> = ["--json", "--allow-shared-vault"]
        switch action {
        case "list": values.insert("--site")
        case "create": values.formUnion(["--site", "--output"])
        case "verify", "check": values.formUnion(["--generation", "--from"])
        case "pin", "unpin", "delete", "freeze", "unfreeze": values.insert("--generation")
        case "export": values.formUnion(["--generation", "--output"])
        case "import":
            if rest.contains("--generation") {
                values.formUnion(["--generation", "--from", "--site", "--path", "--schema", "--name", "--php"])
                flags.formUnion(["--dry-run", "--confirm"])
            } else {
                values = ["--from", "--site", "--path", "--schema"]
                flags = ["--json", "--dry-run", "--confirm"]
            }
        case "restore":
            values.formUnion(["--generation", "--site"])
            flags.formUnion(["--resume", "--rollback", "--confirm-shared-files"])
        default: throw UsageError(cliText("backup-usage"))
        }
        if !values.contains("--output"), rest.contains("--output") { throw UsageError(cliText("backup-output")) }
        if action == "restore", rest.contains("--from") { throw UsageError(cliText("backup-restore-from")) }
        let options = try Options(rest.dropFirst(), values: values, flags: flags, reportOption: false)
        for (first, second) in [("--from", "--generation"), ("--confirm", "--dry-run"), ("--resume", "--rollback"),
                                ("--generation", "--resume"), ("--generation", "--rollback")]
            where rest.contains(first) && rest.contains(second) {
            throw UsageError(cliText("backup-conflict", first, second))
        }
        func url(_ key: String) -> URL? {
            options.values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        }
        let generation = options.values["--generation"].flatMap(UUID.init(uuidString:))
        guard generation != nil || options.values["--generation"] == nil else { throw UsageError(cliText("backup-usage")) }
        let recovery = options.flags.contains("--resume") ? "resume" : options.flags.contains("--rollback") ? "rollback" : nil
        if ["restore", "create"].contains(action) { _ = try options.require("--site") }
        if action == "restore", (generation != nil) == (recovery != nil) { throw UsageError(cliText("backup-usage")) }
        if action == "import", generation == nil { _ = try options.require("--from") }
        if ["verify", "check"].contains(action), (generation != nil) == (url("--from") != nil) {
            throw UsageError(cliText("backup-usage"))
        }
        let result: SiteBackupResult
        if action == "import", let generation {
            let vault = BackupVaultSelection(location: url("--vault"), allowShared: options.flags.contains("--allow-shared-vault"))
            result = try stack.importGeneration(generation, vault: vault, site: options.values["--site"], name: options.values["--name"],
                path: options.values["--path"], schema: options.values["--schema"], php: options.values["--php"],
                confirm: options.flags.contains("--confirm"))
        } else {
            result = try stack.siteBackup(action: action, site: options.values["--site"], generation: generation,
            vault: url("--vault"), allowSharedVault: options.flags.contains("--allow-shared-vault"),
            file: url("--from") ?? url("--output"), path: options.values["--path"], schema: options.values["--schema"],
            confirm: options.flags.contains("--confirm"), confirmSharedFiles: options.flags.contains("--confirm-shared-files"),
                recovery: recovery, retryCommand: retryCommand)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = options.flags.contains("--json") ? [.sortedKeys] : [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
    }

    // Status JSON retains the original service values and Japanese app diagnostics.
    static func statusJSON(stack: LocalStack, checkPages: Bool) async throws -> String {
        let status = try await Localization.$languageOverride.withValue("ja") {
            let status = try await stack.status(checkPages: checkPages)
            return await stack.completingPageChecks(in: status, waitUpTo: .milliseconds(850))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(status), as: UTF8.self)
    }

    private static func site(_ args: ArraySlice<String>, stack: LocalStack, siteID: inout String?) throws {
        switch args.first {
        case "create":
            let options = try Options(args.dropFirst(),
                                      values: ["--id", "--path", "--kind", "--php", "--name", "--locale",
                                               "--admin-user", "--admin-email"],
                                      flags: ["--db", "--existing-folder", "--admin-password-stdin"],
                                      reportOption: false)
            let id = try options.require("--id")
            guard let kind = try SiteKind(rawValue: options.require("--kind")) else {
                throw UsageError(cliText("kind-values"))
            }
            let setup: WordPressSetup?
            if kind == .wordpress {
                let user = try options.require("--admin-user")
                let email = try options.require("--admin-email")
                guard options.flags.contains("--admin-password-stdin"), isatty(STDIN_FILENO) == 0,
                      let password = readLine(), !password.isEmpty else {
                    throw UsageError(cliText("password-stdin"))
                }
                setup = WordPressSetup(locale: options.values["--locale"] ?? "ja", username: user,
                                       email: email, password: password)
            } else {
                guard !options.flags.contains("--admin-password-stdin"),
                      ["--locale", "--admin-user", "--admin-email"].allSatisfy({ options.values[$0] == nil }) else {
                    throw UsageError(cliText("wordpress-options"))
                }
                setup = nil
            }
            if options.flags.contains("--existing-folder") { _ = try options.require("--path") }
            try stack.createSite(id: id, path: options.values["--path"], kind: kind, php: options.values["--php"],
                                 database: options.flags.contains("--db"), name: options.values["--name"],
                                 existingFolder: options.flags.contains("--existing-folder"), wordpress: setup)
            print(cliText("site-created", id))
        case "resume-restore":
            let options = try Options(args.dropFirst(), values: ["--id"])
            let id = try options.require("--id")
            siteID = id
            try stack.resumeRestore(id: id)
            print(cliText("restore-resumed"))
        case "interrupted-deletions", "interrupted-restores":
            _ = try Options(args.dropFirst())
            if args.first == "interrupted-deletions" {
                for id in try stack.interruptedDeletions() { print(cliText("interrupted-deletion", id)) }
            } else {
                for id in try stack.interruptedRestores() { print(cliText("interrupted-restore", id)) }
            }
            for problem in try stack.recoveryProblems() { print(problem) }
        case "delete", "archive-local", "adopt-local", "resume-delete":
            let operation = args.first!
            var flags: Set<String> = ["--dry-run", "--yes"]
            var values: Set<String> = ["--id", "--plan-token"]
            if operation == "delete" {
                flags.insert("--delete-folder")
                if args.contains("--full-backup") {
                    flags.formUnion(["--full-backup", "--allow-shared-vault", "--json"])
                    values.formUnion(["--vault", "--output"])
                }
            }
            if operation == "resume-delete" { flags.insert("--discard-record") }
            let options = try Options(args.dropFirst(), values: values, flags: flags)
            let id = try options.require("--id")
            siteID = id
            let dryRun = options.flags.contains("--dry-run")
            guard dryRun != options.flags.contains("--yes") else {
                throw UsageError(cliText("plan-mode"))
            }
            let deleteFolder = options.flags.contains("--delete-folder")
            let discardRecord = options.flags.contains("--discard-record")
            if options.flags.contains("--full-backup") {
                let vault = BackupVaultSelection(location: options.values["--vault"].map(fileURL),
                                                 allowShared: options.flags.contains("--allow-shared-vault"))
                let output = options.values["--output"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
                let json = options.flags.contains("--json")
                if dryRun {
                    guard options.values["--plan-token"] == nil else { throw UsageError(cliText("token-with-yes")) }
                    let review = try stack.rememberPreDelete(id: id, deleteFolder: deleteFolder, vault: vault, output: output)
                    guard let token = review.token else { throw UsageError(cliText("token-from-plan")) }
                    if json {
                        var result: [String: Any] = ["site": id, "dryRun": true, "planToken": token.uuidString,
                            "vault": review.vault.path, "shared": review.shared, "fileBytes": review.fileBytes,
                            "removes": review.plan.removes, "keeps": review.plan.keeps]
                        result["destination"] = output?.path
                        result["notice"] = review.exportNotice
                        result["neededBytes"] = review.neededBytes
                        result["freeBytes"] = review.freeBytes
                        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
                    } else {
                        print(cliText("delete-items"))
                        for item in review.plan.removes { print("  - " + item) }
                        print(cliText("keep-items"))
                        for item in review.plan.keeps { print("  - " + item) }
                        print(cliText("delete-vault", review.vault.path))
                        if review.shared { print(Localization.text("siteBackup.shared-vault", arguments: [])) }
                        if let output { print(cliText("delete-output", output.path)) }
                        if let notice = review.exportNotice { print(notice) }
                        print(cliText("confirm-token", token.uuidString))
                    }
                } else {
                    guard let token = UUID(uuidString: try options.require("--plan-token")) else {
                        throw UsageError(cliText("token-from-plan"))
                    }
                    let result = try stack.deleteSiteWithBackup(id: id, deleteFolder: deleteFolder, planToken: token,
                                                                vault: vault, output: output)
                    let receipt = result.backup.receipt
                    if json {
                        var fields: [String: Any] = ["site": id, "dryRun": false, "vault": receipt.vault.folder.path,
                            "archivePath": receipt.archive.path, "generation": receipt.generation.uuidString,
                            "bytes": result.backup.bytes, "reused": result.reused, "pinned": true, "purpose": "pre-delete"]
                        fields["creationId"] = receipt.creationId?.uuidString
                        fields["destination"] = result.output?.path
                        fields["notice"] = result.notice
                        print(String(decoding: try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys), as: UTF8.self))
                    } else {
                        print(cliText("site-deleted", id))
                        print(cliText("delete-backup", receipt.archive.path, String(result.backup.bytes)))
                        if let notice = result.notice { print(notice) }
                    }
                }
                return
            }
            if dryRun {
                guard options.values["--plan-token"] == nil else { throw UsageError(cliText("token-with-yes")) }
                let token: UUID?
                switch operation {
                case "delete":
                    let plan = try stack.siteDeletionPlan(id: id, deleteFolder: deleteFolder, remember: true)
                    print(cliText("delete-items"))
                    for item in plan.removes { print("  - \(item)") }
                    print(cliText("keep-items"))
                    for item in plan.keeps { print("  - \(item)") }
                    if let blocked = plan.blocked { print(blocked) }
                    token = plan.token
                case "archive-local":
                    let plan = try stack.localArchivePlan(id: id, remember: true)
                    if let database = plan.database {
                        print(cliText("archive-database", database))
                    } else if !plan.preservesLocalData { print(cliText("archive-state")) }
                    if let reason = plan.retainedReason { print(reason) }
                    token = plan.token
                case "adopt-local":
                    let plan = try stack.localAdoptionPlan(id: id)
                    print(cliText("adopt-plan", plan.database, plan.creationId.uuidString, LocalAdoptionPlan.warning))
                    token = plan.token
                default:
                    let plan = try stack.resumeDeletionPlan(id: id)
                    if let backup = plan.fullBackup { print(cliText("delete-backup", backup.location.path, String(backup.bytes))) }
                    if let blocked = plan.blocked {
                        print(blocked)
                    } else {
                        print(cliText("resume-deletion-plan", id, plan.creationId.uuidString))
                    }
                    print(cliText("discard-deletion-instructions"))
                    token = plan.token
                }
                if let token { print(cliText("confirm-token", token.uuidString)) }
            } else {
                guard let token = UUID(uuidString: try options.require("--plan-token")) else {
                    throw UsageError(cliText("token-from-plan"))
                }
                switch operation {
                case "delete":
                    let notice = try stack.deleteSite(id: id, deleteFolder: deleteFolder, planToken: token)
                    print(cliText("site-deleted", id))
                    if let notice { print(notice) }
                case "archive-local": print(cliText("archive-path", try stack.archiveLocalData(id: id, planToken: token).path))
                case "adopt-local":
                    try stack.adoptLocalData(id: id, planToken: token)
                    print(cliText("adopted", id))
                default:
                    if discardRecord {
                        try stack.discardDeletionRecord(id: id, planToken: token)
                        print(cliText("discarded-deletion-record", id))
                    } else {
                        let notice = try stack.resumeDeletionWithNotice(id: id, planToken: token)
                        print(cliText("deletion-resumed", id))
                        if let notice { print(notice) }
                    }
                }
            }
        case "add":
            let options = try Options(args.dropFirst(),
                                      values: ["--id", "--path", "--kind", "--php", "--db-name", "--name", "--multisite-domain"],
                                      flags: ["--db"])
            guard let kind = try SiteKind(rawValue: options.require("--kind")) else {
                throw UsageError(cliText("kind-values"))
            }
            try stack.addSite(id: options.require("--id"), path: options.require("--path"), kind: kind,
                              php: options.values["--php"], database: options.flags.contains("--db"),
                              databaseName: options.values["--db-name"], name: options.values["--name"],
                              multisiteDomain: options.values["--multisite-domain"])
        case "set-php":
            let options = try Options(args.dropFirst(), values: ["--id", "--php"])
            try stack.setPHP(site: options.require("--id"), series: options.require("--php"))
        case "check-htaccess":
            let options = try Options(args.dropFirst(), values: ["--id"])
            let findings = try stack.checkHTAccess(site: options.require("--id"))
            if findings.isEmpty { print(cliText("fpm-compatible")) }
            else {
                print(findings.joined(separator: "\n"))
                print(cliText("fpm-move-settings"))
            }
        default:
            throw UsageError(cliText("site-subcommand"))
        }
    }

    private static func databaseAdmin(_ rest: ArraySlice<String>, stack: LocalStack) throws {
        guard let action = rest.first else { throw UsageError(cliText("db-admin.usage")) }
        let words = rest.dropFirst()
        func options(_ keys: Set<String> = [], _ flags: Set<String> = []) throws -> Options {
            try Options(words, values: keys, flags: flags, reportOption: false)
        }
        func printInfo(_ info: DatabaseAdminConnection) {
            print("\(info.target.id) (\(info.target.name))")
            print(info.socket.path)
            print(cliText("db-admin.accounts", info.username))
            print((info.accountState ?? (info.configured ? .verified : .unverified)).label)
            print(info.instructions)
        }
        switch action {
        case "db-start", "db-stop":
            let target = try options(["--target"]).values["--target"] ?? "stack"
            if action == "db-start" { try stack.startDatabaseService(target: target) }
            else { try stack.stopDatabaseService(target: target) }
        case "db-status":
            let args = try options(["--target"], ["--json", "--observe"])
            if args.flags.contains("--observe") {
                do {
                    let status = try stack.observeDatabaseAdmin(target: args.values["--target"] ?? "stack")
                    if args.flags.contains("--json") {
                        print(String(decoding: try JSONEncoder().encode(status), as: UTF8.self))
                    } else {
                        print(status.permissions?.state.rawValue ?? "unverified")
                        if let permissions = status.permissions {
                            print("users\t" + permissions.users.joined(separator: ", "))
                            if let reason = permissions.reason { print(reason) }
                            for (action, reason) in [("db-start", permissions.startBlock), ("db-stop", permissions.stopBlock),
                                                     ("open", status.phpMyAdminBlock), ("stop", status.closePHPMyAdminBlock)] {
                                print("\(action)\t\(reason ?? cliText("available"))")
                            }
                        }
                        print("phpMyAdmin\t" + (status.instanceUnverifiedReason ?? (status.instanceRunning ? "running" : "stopped")))
                    }
                } catch is DatabaseObservationBusy {
                    print(args.flags.contains("--json") ? #"{"state":"busy"}"# : "busy")
                }
                return
            }
            let permissions = try stack.databaseServiceStatus(target: args.values["--target"] ?? "stack")
            if args.flags.contains("--json") { print(String(decoding: try JSONEncoder().encode(permissions), as: UTF8.self)) }
            else {
                print(permissions.state.rawValue)
                if !permissions.users.isEmpty {
                    print(Localization.text("dbAdmin.users", arguments: [permissions.users.joined(separator: ", ")]))
                }
                for (operation, block) in [("connect", permissions.connectionBlock), ("db-start", permissions.startBlock),
                                           ("db-stop", permissions.stopBlock)] {
                    print("\(operation)\t\(block ?? cliText("available"))")
                }
            }
        case "status":
            let args = try options(["--target"], ["--json"])
            let status = try stack.databaseAdminStatus(target: args.values["--target"] ?? "stack")
            if args.flags.contains("--json") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(status), as: UTF8.self))
                return
            }
            printInfo(status.connection)
            if let detail = status.permissions?.reason { print(detail) }
            for user in status.permissions?.users ?? [] { print(user) }
            if status.blocked != .databaseUnresponsive {
                print(cliText(status.databaseRunning ? "db-admin.running" : "db-admin.stopped"))
            }
            print("phpMyAdmin: " + (status.phpMyAdminVersion ?? cliText(status.phpMyAdminInstalled ? "db-admin.unknown" : "db-admin.missing")))
            print(cliText("db-admin.selected-php", status.selectedPHP ?? "—"))
            for php in status.phpOptions {
                print([php.series, php.version, php.compatibility.label].joined(separator: "\t"))
                for reason in php.reasons { print(reason) }
                if let error = php.lastError { print(error) }
            }
            print(cliText("db-admin.instance", status.instanceTarget ?? "—",
                          cliText(status.instanceRunning ? "db-admin.running" : "db-admin.stopped")))
            if let url = status.instanceURL { print(url.absoluteString) }
            if let blocked = status.blocked { print(blocked.reason, blocked.nextAction) }
        case "info":
            try printInfo(stack.databaseAdminInfo(target: options(["--target"]).values["--target"] ?? "stack"))
        case "set-password":
            let args = try options(["--target"], ["--password-stdin"])
            let password: String
            if args.flags.contains("--password-stdin") {
                guard let line = readLine() else { throw UsageError(cliText("db-admin.input-failed")) }
                password = line
            } else {
                func prompt(_ key: String) throws -> String {
                    var buffer = [CChar](repeating: 0, count: 8192)
                    defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress!, $0.count, 0, $0.count) } }
                    guard readpassphrase(cliText(key), &buffer, buffer.count, RPP_REQUIRE_TTY) != nil,
                          let value = buffer.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }) else { throw UsageError(cliText("db-admin.input-failed")) }
                    return value
                }
                password = try prompt("db-admin.prompt")
                guard try prompt("db-admin.confirm").utf8.elementsEqual(password.utf8) else {
                    throw UsageError(cliText("db-admin.mismatch"))
                }
            }
            try stack.setDatabaseAdminPassword(target: args.values["--target"] ?? "stack", password: password)
        case "php":
            try stack.setDatabaseAdminPHP(series: options(["--series"]).require("--series"))
        case "open":
            print(try stack.openDatabaseAdmin(target: options(["--target"]).values["--target"] ?? "stack").absoluteString)
        case "stop":
            _ = try options()
            try stack.stopDatabaseAdmin()
        default:
            throw UsageError(cliText("db-admin.usage"))
        }
    }

    static func optionalSite(_ args: ArraySlice<String>) throws -> String? {
        guard args.count <= 1, args.first?.hasPrefix("--") != true else {
            throw UsageError(cliText("one-site-id"))
        }
        return args.first
    }

    static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static var help: String {
        """
        localweb [--home <dir>] <command>
            \(cliText("help.home-precedence"))
          --help | help
          --version
          doctor
          php list [--reload]
          init --shared-root <dir>
            \(cliText("help.shared-root"))
          ports --site <port> --health <port>
          site create --id <id> --kind <static|php|wordpress> [--name <\(cliText("help.display-name"))>] [--path <\(cliText("help.relative-path"))>] [--existing-folder] [--php <\(cliText("help.series"))>] [--db]
            WordPress: [--locale <\(cliText("help.language-code"))>] --admin-user <\(cliText("help.username"))> --admin-email <\(cliText("help.email"))> --admin-password-stdin
          \(cliText("help.dry-run"))
          site delete --id <id> (--dry-run | --yes --plan-token <UUID>) [--delete-folder]
            [--full-backup [--vault DIR [--allow-shared-vault]] [--output FILE] [--json]]
            \(cliText("delete-full-help"))
          site archive-local --id <id> (--dry-run | --yes --plan-token <UUID>)
            \(cliText("help.archive"))
          site interrupted-deletions
          site resume-restore --id <id>
          site interrupted-restores
          site adopt-local --id <id> (--dry-run | --yes --plan-token <UUID>)
          site resume-delete --id <id> (--dry-run | --yes --plan-token <UUID> [--discard-record])
            \(cliText("help.resume-deletion"))
          site add --id <id> --path <\(cliText("help.relative-path"))> --kind <static|php|wordpress> [--php <\(cliText("help.series"))>] [--db] [--db-name <\(cliText("help.database-name"))>] [--name <\(cliText("help.display-name"))>] [--multisite-domain <localhost:port>]
          site set-php --id <id> --php <\(cliText("help.series"))>
          \(cliText("backup-usage"))
          db-admin status [--target stack] [--json]
          db-admin db-status [--observe] [--json] [--target stack]
          db-admin db-status|db-start|db-stop [--target stack]
            \(cliText("help.db-service"))
          db-admin php --series <series>
          db-admin open [--target stack]
          db-admin stop
          db-admin info [--target stack]
          db-admin set-password [--target stack] [--password-stdin]
          site check-htaccess --id <id>
          start [<site>] | save [<site>] | save --keep-running <site> | stop | status [--json] [--check-pages] | logs <service>
          htdocs start [--php <\(cliText("help.series"))>]
            \(cliText("help.htdocs"))
          sync status [<site>]
          restore <site> --generation <id>
          migrate mamp-site --folder <\(cliText("help.mamp-folder"))> --id <id> [--path <path>] [--php <X.Y>] [--name <\(cliText("help.display-name"))>]
          migrate mamp-inspect | mamp-dump --databases <db[,db]>
          migrate mamp-compare --migration <dir>
          migrate check-datadir
          migrate mamp-import --migration <dir> --site <site> [--keep-database-running]

        \(cliText("help.minimum-version"))
        \(cliText("help.output-language"))
        """
    }
}
