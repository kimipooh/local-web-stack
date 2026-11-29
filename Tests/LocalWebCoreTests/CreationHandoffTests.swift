import Foundation
import XCTest
@testable import LocalWebCore

final class CreationHandoffTests: XCTestCase {
    private func withServiceFixture(_ body: (LocalStack, Settings, String) throws -> Void) throws {
        guard let brew = Discovery.brewPrefix(), let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Homebrew MariaDB and PHP-FPM are required") }
        let root = try makeServiceTestDirectory()
        let stack = LocalStack(home: root.appending(path: "local"))
        defer { try? stack.stop(); try? removeIfPresent(root) }
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try stack.setPorts(site: 38505, health: 38506)
        try body(stack, stack.settings(), php)
    }

    func testMAMPDatabaseGuardWithRealWordPress() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LOCALWEB_TEST_LIVE_WORDPRESS"] == "1" else {
            throw XCTSkip("Set LOCALWEB_TEST_LIVE_WORDPRESS=1 to run the isolated WordPress fixture")
        }
        guard let brew = Discovery.brewPrefix(),
              let php = Discovery.php(in: brew).first(where: { $0.fpm != nil }),
              fs.isExecutableFile(atPath: brew.appending(path: "bin/wp").path),
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Homebrew WP-CLI, PHP and MariaDB are required") }

        let root = try makeServiceTestDirectory()
        let stack = LocalStack(home: root.appending(path: "環境"))
        defer { try? stack.stop(); try? removeIfPresent(root) }
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try stack.setPorts(site: 28391, health: 28392)
        let settings = try stack.settings()
        let db = Database(settings: settings, layout: stack.layout)
        var started: [String] = []
        try stack.startDatabase(db, started: &started)
        try stack.createSite(id: "blog", kind: .php, php: php.series, database: true)
        let site = try XCTUnwrap(stack.readSites(settings).first)
        let schema = try XCTUnwrap(site.database)
        let setup = WordPressSetup(locale: "en_US", username: "fixture", email: "fixture@example.invalid", password: randomSecret())
        let installer = try WordPressInstaller(settings: settings, layout: stack.layout, site: site, php: php.cli, setup: setup)
        let cli = installer.cli
        if let archive = environment["LOCALWEB_TEST_WORDPRESS_ARCHIVE"] {
            // WP-CLI's cached WordPress distributions have a top-level wordpress/ directory.
            let extract = command(URL(fileURLWithPath: "/usr/bin/tar"), ["-xf", archive, "--strip-components", "1", "-C", cli.folder.path], timeout: 90)
            guard extract.ok else { return XCTFail(extract.text) }
        } else {
            try installer.download()
        }
        try installer.configureAndInstall()

        let alias = root.appending(path: "接続")
        try fs.createSymbolicLink(at: alias, withDestinationURL: stack.layout.root)
        let aliasLayout = Layout(root: alias)
        let config = siteConfig(site.id, layout: stack.layout)
        let generated = try String(contentsOf: config, encoding: .utf8)
        let originalSocket = stack.layout.socket("mariadb").path
        XCTAssertTrue(generated.contains(originalSocket))
        try save(generated.replacingOccurrences(of: originalSocket, with: aliasLayout.socket("mariadb").path), to: config)

        let old = "http://mamp.example.invalid/blog"
        let new = "http://localhost:\(settings.sitePort)/blog"
        let options = "`\(schema)`.`wp_options`"
        _ = try db.serverValue("UPDATE \(options) SET option_value = '\(old)' WHERE option_name IN ('home', 'siteurl')")
        _ = try db.serverValue("INSERT INTO \(options) (option_name, option_value, autoload) VALUES ('localweb_pre_guard', 'original', 'no')")
        let plugins = cli.folder.appending(path: "wp-content/mu-plugins")
        let marker = plugins.appending(path: "attempts.txt")
        try directory(plugins)
        try save("""
            <?php
            add_action('muplugins_loaded', static function () {
                update_option('localweb_pre_guard', 'changed');
                file_put_contents(__DIR__ . '/attempts.txt', "attempted\\n", FILE_APPEND);
            });
            """, to: plugins.appending(path: "write-before-guard.php"))

        func value(_ option: String) throws -> String {
            try db.serverValue("SELECT option_value FROM \(options) WHERE option_name = '\(option)'")
        }
        func target(database: String) -> MAMPWordPressDatabaseTarget {
            let wordpress = MAMPWordPressSite(folder: cli.folder, database: database, tablePrefix: "wp_", multisite: false)
            return MAMPWordPressDatabaseTarget(site: wordpress, layout: aliasLayout)
        }
        let guardTarget = target(database: schema)
        try guardTarget.verify(cli)
        let arguments = ["search-replace", mampURLPattern(old, destination: new), new,
                         "--all-tables-with-prefix", "--skip-columns=guid", "--regex", "--format=count"]
        let dryRun = try guardTarget.run(cli, arguments: arguments + ["--dry-run"], commandName: "search-replace")
        XCTAssertTrue(dryRun.ok, dryRun.text)
        XCTAssertGreaterThanOrEqual(Int(dryRun.text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0, 2)
        XCTAssertEqual(try value("home"), old)
        XCTAssertEqual(try value("siteurl"), old)
        XCTAssertThrowsError(try target(database: "lw_unexpected").run(cli, arguments: arguments, commandName: "search-replace")) { error in
            guard case .localized(let key, _) = StoredMessage(error) else { return XCTFail(error.localizedDescription) }
            XCTAssertEqual(key, "mampSiteImport.database-target-mismatch")
        }
        XCTAssertEqual(try value("home"), old)
        XCTAssertEqual(try value("siteurl"), old)
        let result = try guardTarget.run(cli, arguments: arguments, commandName: "search-replace")
        XCTAssertTrue(result.ok, result.text)
        XCTAssertEqual(try value("home"), new)
        XCTAssertEqual(try value("siteurl"), new)
        XCTAssertEqual(try value("localweb_pre_guard"), "original")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8).split(separator: "\n").count, 4)
    }

    func testCreateDBInRootContainingBackslash() throws {
        try withServiceFixture { original, settings, php in
            // Move an initialized, stopped root just as an existing installation can be moved.
            try original.createSite(id: "a", kind: .php, php: php, database: true)
            try original.stop()
            let root = original.layout.root.deletingLastPathComponent().appending(path: #"set\one"#)
            try fs.moveItem(at: original.layout.root, to: root)
            let stack = LocalStack(home: root)
            defer { try? stack.stop() }
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let result = command(cli, ["--home", root.path, "site", "create", "--id", "b", "--kind", "php",
                                       "--php", php, "--db"], timeout: 45)
            XCTAssertTrue(result.ok, result.text)
            XCTAssertTrue(try stack.readSites(settings).contains { $0.id == "b" && $0.database == "lw_b" })
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_b")))
        }
    }

    func testLegacyServerRefusesReplacedDatadirAndRestartsOnRequest() throws {
        try withServiceFixture { stack, settings, php in
            try stack.createSite(id: "a", kind: .php, php: php, database: true)
            let db = Database(settings: settings, layout: stack.layout)
            var started: [String] = []
            try stack.startDatabase(db, started: &started)
            _ = try db.serverValue("CREATE TABLE lw_a.marker AS SELECT 42 AS n")
            var legacy = try XCTUnwrap(readRecord("mariadb", stack.layout))
            let old = try XCTUnwrap(owned(legacy))
            legacy.dataDirectory = nil
            try encode(legacy, to: stack.layout.record("mariadb"))
            let moved = stack.layout.backups.appending(path: "running")
            try fs.moveItem(at: stack.layout.data, to: moved)
            try directory(stack.layout.data)
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let args = ["--home", stack.layout.root.path]
            let refused = command(cli, args + ["migrate", "check-datadir"])
            XCTAssertFalse(refused.ok)
            let commandPrefix = "localweb --home '\(stack.home.path)'"
            XCTAssertTrue(refused.text.contains("\(commandPrefix) stop"), refused.text)
            XCTAssertFalse(refused.text.contains("\(commandPrefix) start"), refused.text)
            for (arguments, home) in [(args + ["start", "a"], moved.path), (["start", "a"], stack.home.path)] {
                var environment = commandEnvironment
                environment["LOCALWEB_HOME"] = home
                let result = command(cli, arguments, environment: environment)
                XCTAssertEqual(result.code, 1, result.text)
                XCTAssertTrue(result.text.contains("\(commandPrefix) stop"), result.text)
                XCTAssertTrue(result.text.contains("\(commandPrefix) start 'a'"), result.text)
            }
            let diagnostic = stack.serviceStatus("mariadb", settings, busy: false)
            XCTAssertTrue(diagnostic.error?.contains("再起動が必要") == true)
            XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), old)
            try fs.removeItem(at: stack.layout.data)
            try fs.moveItem(at: moved, to: stack.layout.data)
            XCTAssertTrue(command(cli, args + ["stop"], timeout: 30).ok)
            let start = command(cli, args + ["start", "a"], timeout: 45)
            XCTAssertTrue(start.ok, start.text)
            XCTAssertEqual(readRecord("mariadb", stack.layout)?.dataDirectory, try FolderIdentity(stack.layout.data))
            XCTAssertNotEqual(owned(readRecord("mariadb", stack.layout)), old)
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_a.marker"), "42")
        }
    }

    func testRestoreRecoveryUsesNormalDatadirAndPreservesOtherSiteWrites() throws {
        try withServiceFixture { stack, settings, php in
            for id in ["old", "other"] { try stack.createSite(id: id, kind: .php, php: php, database: true) }
            let sites = try stack.readSites(settings)
            let site = try XCTUnwrap(sites.first { $0.id == "old" })
            try stack.stop("mariadb")
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try fs.copyItem(at: stack.layout.data, to: copy)
            let tx = try RestoreTransaction(site: site.id, candidate: copy.lastPathComponent,
                originalInode: stack.inode(stack.layout.data), candidateInode: stack.inode(copy),
                state: GenerationState(unsaved: true, creationId: site.creationId, database: site.database))
            try encode(tx, to: stack.restoreFile)
            try encode(sites.filter { $0.id != site.id }, to: settings.sites)
            var started: [String] = []
            let db = Database(settings: settings, layout: stack.layout)
            try stack.startDatabase(db, started: &started)
            let process = try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
            XCTAssertThrowsError(try stack.resumeRestore(id: site.id))
            XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), process)
            try stack.stop("mariadb")
            // Simulate a second interruption after the recovery stopped the copy but before restart.
            let restart = stack.layout.run.appending(path: "\(tx.candidate)-restart-normal")
            try encode(tx.candidateInode, to: restart)
            XCTAssertThrowsError(try stack.resumeRestore(id: site.id))
            XCTAssertEqual(try stack.inode(URL(fileURLWithPath: db.serverValue("SELECT @@datadir"))), tx.originalInode)
            XCTAssertTrue(entryIsMissing(restart))
            XCTAssertFalse(entryIsMissing(stack.restoreFile))
            try stack.stop("mariadb")
            try stack.startDatabase(Database(settings: settings, layout: stack.layout, target: .staging(tx)), started: &started)
            let plan = try stack.localArchivePlan(id: site.id, remember: true)
            let backup = try stack.archiveLocalData(id: site.id, confirmedPlan: plan)
            XCTAssertFalse(entryIsMissing(backup.appending(path: "database.sql")))
            XCTAssertEqual(try stack.inode(URL(fileURLWithPath: db.serverValue("SELECT @@datadir"))), tx.originalInode)
            _ = try db.serverValue("CREATE TABLE lw_other.marker (n INT)")
            _ = try db.serverValue("INSERT INTO lw_other.marker VALUES (42)")
            try stack.stop("mariadb")
            try stack.startDatabase(db, started: &started)
            XCTAssertFalse(try db.contains(site))
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_other.marker"), "42")
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
        }
    }

    func testCreateRefusesRunningRestoreCopyUntilResume() throws {
        try withServiceFixture { stack, settings, php in
            try stack.createSite(id: "a", kind: .php, php: php, database: true)
            let a = try XCTUnwrap(stack.readSites(settings).first)
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try fs.copyItem(at: stack.layout.data, to: copy)
            let journal = try RestoreTransaction(site: a.id, candidate: copy.lastPathComponent,
                originalInode: stack.inode(stack.layout.data), candidateInode: stack.inode(copy),
                state: GenerationState(unsaved: true, creationId: a.creationId, database: a.database))
            try encode(journal, to: stack.restoreFile)
            var started: [String] = []
            let db = Database(settings: settings, layout: stack.layout)
            try stack.startDatabase(Database(settings: settings, layout: stack.layout, target: .staging(journal)), started: &started)
            let server = try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let args = ["--home", stack.layout.root.path]
            let create = args + ["site", "create", "--db", "--id", "b", "--kind", "php", "--php", php]
            let refused = command(cli, create, timeout: 30)
            XCTAssertFalse(refused.ok)
            XCTAssertTrue(refused.text.contains("resume-restore"))
            XCTAssertTrue(refused.text.contains("archive-local"))
            XCTAssertFalse(command(cli, args + ["migrate", "check-datadir"]).ok)
            XCTAssertTrue(entryIsMissing(copy.appending(path: "lw_b")))
            XCTAssertEqual(try stack.readSites(settings), [a])
            XCTAssertThrowsError(try stack.save(site: "a"))
            XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), server)
            try stack.resumeRestore(id: a.id)
            XCTAssertTrue(command(cli, args + ["migrate", "check-datadir"]).ok)
            let created = command(cli, create, timeout: 30)
            XCTAssertTrue(created.ok, created.text)
            _ = try db.serverValue("CREATE TABLE lw_b.marker (n INT)")
            _ = try db.serverValue("INSERT INTO lw_b.marker VALUES (42)")
            try stack.stop("mariadb")
            try stack.startDatabase(db, started: &started)
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_b.marker"), "42")
        }
    }

    func testRestoringOtherSiteRebindsUnswappedOrphan() throws {
        try withServiceFixture { stack, settings, php in
            for id in ["a", "b"] { try stack.createSite(id: id, kind: .php, php: php, database: true) }
            _ = try stack.save(site: "b")
            let sites = try stack.readSites(settings)
            let a = try XCTUnwrap(sites.first { $0.id == "a" })
            let b = try XCTUnwrap(sites.first { $0.id == "b" })
            let generation = try XCTUnwrap(GenerationStore(site: b, settings: settings, layout: stack.layout).state().generation)
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try fs.copyItem(at: stack.layout.data, to: copy)
            let journal = try RestoreTransaction(site: a.id, candidate: copy.lastPathComponent,
                originalInode: stack.inode(stack.layout.data), candidateInode: stack.inode(copy),
                state: GenerationState(unsaved: true, creationId: a.creationId, database: a.database))
            try encode(journal, to: stack.restoreFile)
            try encode([b], to: settings.sites)
            _ = try stack.localArchivePlan(id: a.id)
            try stack.restore(site: b.id, generation: generation)
            let rebound = try decode(RestoreTransaction.self, from: stack.restoreFile)
            XCTAssertEqual(rebound.originalInode, try stack.inode(stack.layout.data))
            XCTAssertEqual(rebound.candidateInode, journal.candidateInode)
            _ = try stack.archiveLocalData(id: a.id)
            XCTAssertTrue(try stack.interruptedRestores().isEmpty)
        }
    }

    #if DEBUG
    func testMAMPReplacementRestoresPreviouslyPublishedSite() throws {
        try withServiceFixture { stack, settings, php in
            guard fs.isExecutableFile(atPath: settings.brewPrefix.appending(path: "bin/wp").path) else {
                throw XCTSkip("Homebrew wp-cli is required")
            }
            try stack.createSite(id: "other", kind: .staticSite)
            try save("other site fixture", to: settings.htdocs.appending(path: "other/index.html"))
            try stack.start(site: "other")
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            try directory(source)
            try save(MAMPSiteImportTests.standardConfig(), to: source.appending(path: "wp-config.php"))
            let job = stack.layout.root.appending(path: "migration/mamp-test")
            try directory(job)
            var replaced = false
            let operations = MAMPSiteImportOperations(requireStopped: {}, dump: { _, record in record(job); return job },
                compare: { _ in }, importDB: { _, _, _ in }, start: { _ in
                    var rows = try stack.readSites(settings)
                    let i = try XCTUnwrap(rows.firstIndex { $0.id == "demo" })
                    rows[i].creationId = UUID()
                    try encode(rows, to: settings.sites)
                    replaced = true
                    throw CreationMismatch()
                }, verifyDatabase: { _, _ in })
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil, php: php,
                                                          operations: operations))
            XCTAssertTrue(replaced)
            XCTAssertNotNil(owned(readRecord("apache", stack.layout)))
            XCTAssertEqual(try stack.publicationState().sites, ["other"])
            let page = command(URL(fileURLWithPath: "/usr/bin/curl"), ["--noproxy", "*", "-fsS", "--max-time", "5",
                                    "http://127.0.0.1:\(settings.sitePort)/other/"])
            XCTAssertTrue(page.ok)
            XCTAssertEqual(page.text, "other site fixture")
            XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: "demo/wp-config.php")))
        }
    }
    #endif

    func testRecreationAcrossTwoRootsAndNormalHandoff() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let a = LocalStack(home: root.appending(path: "a"))
        let b = LocalStack(home: root.appending(path: "b"))
        let shared = root.appending(path: "shared")
        guard let brew = Discovery.brewPrefix(), let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/httpd/bin/httpd").path),
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Homebrew Apache, PHP-FPM and MariaDB are required") }
        defer { try? a.stop(); try? b.stop() }
        try a.initialize(sharedRoot: shared)
        try b.initialize(sharedRoot: shared)
        try a.setPorts(site: 38501, health: 38502)
        try b.setPorts(site: 38503, health: 38504)
        let ids = ["saved", "unsaved", "pending"]
        func store(_ stack: LocalStack, _ id: String) throws -> GenerationStore {
            let settings = try stack.settings()
            let site = try XCTUnwrap(stack.readSites(settings).first(where: { $0.id == id }))
            return GenerationStore(site: site, settings: settings, layout: stack.layout)
        }
        func db(_ stack: LocalStack) throws -> Database {
            let db = try Database(settings: stack.settings(), layout: stack.layout)
            var started: [String] = []
            try stack.startDatabase(db, started: &started)
            return db
        }
        func marker(_ stack: LocalStack, _ id: String, _ value: String) throws {
            let db = try db(stack)
            _ = try db.serverValue("CREATE TABLE IF NOT EXISTS lw_\(id).marker (v varchar(32))")
            _ = try db.serverValue("DELETE FROM lw_\(id).marker")
            _ = try db.serverValue("INSERT INTO lw_\(id).marker VALUES ('\(value)')")
        }
        func refused<T>(_ body: () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try body(), file: file, line: line) {
                XCTAssertTrue($0.localizedDescription.contains("作成 ID"), $0.localizedDescription, file: file, line: line)
            }
        }
        for id in ids {
            try a.createSite(id: id, kind: .php, php: php, database: true)
        }
        try marker(a, "saved", "first-A")
        _ = try a.save(site: "saved")
        try b.start()
        XCTAssertEqual(try db(b).serverValue("SELECT v FROM lw_saved.marker"), "first-A")
        for id in ids { try marker(b, id, "old-B") }
        let pending = try store(b, "pending")
        var pendingState = try pending.state()
        let draft = try b.stageSave(pending, database: db(b), state: &pendingState, supersedes: [], live: true)
        let draftBytes = try Data(contentsOf: pending.staged(draft.id))
        let originalSites = try Data(contentsOf: a.settings().sites)
        var replaced = try a.readSites(a.settings())
        replaced[0].creationId = UUID()
        try encode(replaced, to: a.settings().sites)
        XCTAssertThrowsError(try b.setPHP(site: ids[1], series: php)) {
            XCTAssertTrue($0.localizedDescription.contains("作成 ID"))
        }
        XCTAssertFalse(try b.publicationState().sites.contains(ids[0]))
        XCTAssertTrue(try b.publicationState().sites.contains(ids[1]))
        try originalSites.write(to: a.settings().sites, options: .atomic)
        try b.stop()
        var originals: [String: Data] = [:]
        for id in ids {
            originals[id] = try Data(contentsOf: store(b, id).stateFile)
            try a.deleteSite(id: id)
            try a.createSite(id: id, kind: .php, php: php, database: true, existingFolder: true)
            try marker(a, id, "new-A")
        }
        for saved in [false, true] {
            for id in ids {
                if saved { _ = try a.save(site: id) }
                let current = try store(a, id)
                let before = try current.scan()
                refused { try b.start(site: id) }
                refused { try b.save(site: id) }
                refused { try b.saveKeepingServices(site: id) }
                refused { try b.deleteSite(id: id) }
                if let head = before.heads.first { refused { try b.restore(site: id, generation: head) } }
                XCTAssertEqual(try current.scan().fingerprint, before.fingerprint)
                XCTAssertEqual(try Data(contentsOf: store(b, id).stateFile), originals[id])
                XCTAssertEqual(try db(b).serverValue("SELECT v FROM lw_\(id).marker"), "old-B")
            }
            XCTAssertEqual(try Data(contentsOf: pending.staged(draft.id)), draftBytes)
        }
        try a.createSite(id: "healthy", kind: .php, php: php, database: true)
        try b.start(site: "healthy")
        let warnings = try b.shutDown(saveChanges: true, retrying: Set(ids))
        XCTAssertEqual(warnings.count, ids.count)
        XCTAssertEqual(try store(b, "healthy").scan().heads.count, 1)
        XCTAssertNil(owned(readRecord("mariadb", b.layout)))
        for id in ids {
            let plan = try b.localArchivePlan(id: id, remember: true)
            let backup = try b.archiveLocalData(id: id, confirmedPlan: plan)
            XCTAssertTrue(try String(contentsOf: backup.appending(path: "database.sql"), encoding: .utf8).contains("old-B"))
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: "\(id).json")), originals[id])
            if id == "pending" {
                XCTAssertEqual(try Data(contentsOf: backup.appending(path: "\(draft.id).sql.gz")), draftBytes)
                XCTAssertTrue(entryIsMissing(pending.staged(draft.id)))
            }
            try b.start(site: id)
            XCTAssertEqual(try db(b).serverValue("SELECT v FROM lw_\(id).marker"), "new-A")
        }
        // Both local DBs now descend from the same generation. Offline saves must still branch.
        try a.start(site: "saved")
        try marker(a, "saved", "branch-A")
        try marker(b, "saved", "branch-B")
        _ = try a.save(site: "saved")
        _ = try b.save(site: "saved")
        let current = try store(b, "saved")
        XCTAssertEqual(try current.scan().heads.count, 2)
        let selected = try XCTUnwrap(current.state().generation)
        try b.restore(site: "saved", generation: selected)
        _ = try b.save(site: "saved")
        XCTAssertEqual(try current.scan().heads.count, 1)
        XCTAssertEqual(try current.scan().issues, [])
    }
}
