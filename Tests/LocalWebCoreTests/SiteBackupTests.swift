import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class SiteBackupTests: XCTestCase {
    func testSystemAliasPaths() {
        for alias in ["/tmp", "/var", "/etc"] {
            for path in [alias, alias + "/item"] {
                XCTAssertEqual(SiteBackupArchive.noFollowPath(URL(fileURLWithPath: path)), "/private" + path)
            }
            let other = alias + "-other/item"
            XCTAssertEqual(SiteBackupArchive.noFollowPath(URL(fileURLWithPath: other)), other)
        }
    }

    func testSystemTemporaryAliasKeepsUserLinksBlocked() throws {
        let folder = URL(fileURLWithPath: "/tmp").appending(path: "lws-archive-" + UUID().uuidString)
        guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        defer { try? removeIfPresent(folder) }
        let file = folder.appending(path: "item")
        let handle = try SiteBackupArchive.output(file)
        try handle.write(contentsOf: Data([42]))
        try handle.close()
        let reader = try SiteBackupArchive.input(file)
        defer { try? reader.close() }
        XCTAssertEqual(try reader.readToEnd(), Data([42]))
        let link = folder.appending(path: "link")
        try fs.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertThrowsError(try SiteBackupArchive.input(link.appending(path: "item")))
        let output = link.appending(path: "new")
        XCTAssertThrowsError(try SiteBackupArchive.output(output)) {
            XCTAssertEqual($0.localizedDescription, backupError("output-symlink", output.path).localizedDescription)
        }
    }

    func testVaultAndArchiveBoundaries() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let stack = LocalStack(home: base.appending(path: "local"))
        let settings = Settings(sharedRoot: base.appending(path: "shared"), brewPrefix: base, sitePort: 45190, healthPort: 45191)
        let source = settings.htdocs.appending(path: "example")
        for path in [source, stack.layout.data, stack.layout.backups, settings.dumps] { try directory(path, privateAccess: true) }
        let body = source.appending(path: "body")
        try Data("body".utf8).write(to: body)
        XCTAssertEqual(chmod(body.path, 0o711), 0)
        let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
        for root in [settings.htdocs, source, stack.layout.data, settings.sharedRoot] {
            XCTAssertThrowsError(try BackupVault(stack: stack, settings: settings, location: root.appending(path: "vault"), allowShared: false))
        }
        let generation = UUID()
        let manifest = SiteBackupManifest(formatVersion: 1, generation: generation, createdAt: "2026-12-06T00:00:00Z",
            appVersion: LocalStack.version, siteID: "example", creationId: UUID(), name: "Example", kind: .staticSite,
            originalURL: "http://localhost:45190/example/", path: "example", php: nil, hasDatabase: false, database: nil,
            members: try SiteBackupArchive.inventory(source), exclusions: [:], acquisition: "site-quiesced",
            checks: ["sha256"], secretTypes: ["site-files"], purpose: "manual")
        let record = try vault.publish(manifest, source: source, sql: nil)
        XCTAssertEqual(try vault.read(generation).creationId, manifest.creationId)
        try directory(stack.layout.state, privateAccess: true)
        for other in [UUID(uuidString: String(manifest.creationId!.uuidString.prefix(8)) + "-1111-2222-3333-444444444444"), nil] {
            let current = manifest.site(id: "example", path: "example", creation: other, schema: nil)
            XCTAssertThrowsError(try stack.beginBackupRestore(current, settings: settings, vault: vault, id: generation, recovery: nil)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("identity", "example").message)
            }
            XCTAssertTrue(entryIsMissing(try stack.backupJournal("example")))
        }
        let archive = vault.archive(generation)
        let data = try Data(contentsOf: archive)
        for index in [16, data.count - 1] {
            var changed = data
            changed[index] ^= 1
            try changed.write(to: archive)
            XCTAssertThrowsError(try vault.read(generation))
            XCTAssertEqual(try vault.list().first?.verification, index == 16 ? "unsupported" : "suspect")
        }
        try fs.removeItem(at: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try (data + Data([0])).write(to: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try data.dropLast().write(to: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try data.write(to: archive)
        let extra = vault.generation(generation).appending(path: "extra")
        try Data().write(to: extra)
        XCTAssertThrowsError(try vault.read(generation))
        try fs.removeItem(at: extra)
        let unknown = vault.folder.appending(path: ".capture-" + UUID().uuidString)
        try directory(unknown, privateAccess: true)
        try vault.cleanReservations()
        XCTAssertTrue(fs.fileExists(atPath: unknown.path))
        XCTAssertEqual(try vault.list().map(\.generation), [generation])
        try fs.createSymbolicLink(at: source.appending(path: "outside"), withDestinationURL: base)
        XCTAssertThrowsError(try vault.publish(manifest, source: source, sql: nil))
        XCTAssertEqual(try vault.read(generation).generation, record.generation)
        XCTAssertTrue(try vault.change(generation, action: "pin").pinned)
        XCTAssertThrowsError(try vault.change(generation, action: "delete"))
        _ = try vault.change(generation, action: "unpin")
        _ = try vault.change(generation, action: "freeze")
        XCTAssertThrowsError(try vault.change(generation, action: "delete"))
        _ = try vault.change(generation, action: "unfreeze")

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: backupJSON(manifest)) as? [String: Any])
        for bad in ["/absolute", "site/../escape", "site//double", "site/body/subfile", "site/BODY"] {
            var members = try XCTUnwrap(json["members"] as? [[String: Any]])
            var item = members[1]
            item["path"] = bad
            members.append(item)
            json["members"] = members
            let decoded = try JSONDecoder().decode(SiteBackupManifest.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertThrowsError(try SiteBackupArchive.validate(decoded), bad)
            json["members"] = Array(members.dropLast())
        }
        _ = try vault.change(generation, action: "delete")
        XCTAssertTrue(try vault.list().isEmpty)
    }
}

extension SiteBackupTests {
    func testConnectionOptionsCleanupAndPrivateDirectoryRequiredByPing() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let layout = Layout(root: base)
        try directory(layout.run, privateAccess: true)
        let db = Database(settings: Settings(sharedRoot: base, brewPrefix: base, sitePort: 45901, healthPort: 45902), layout: layout)
        func path() -> URL { layout.run.appending(path: ".connection-options-" + UUID().uuidString + ".cnf") }
        let orphan = path(), link = path(), dir = path(), hardlink = path()
        let other = layout.run.appending(path: ".connection-options-not-a-uuid.cnf")
        try Data().write(to: orphan)
        try Data().write(to: other)
        try fs.createSymbolicLink(at: link, withDestinationURL: other)
        try fs.linkItem(at: other, to: hardlink)
        try directory(dir, privateAccess: true)
        try db.cleanOldConnectionOptions()
        XCTAssertFalse(entryIsMissing(orphan))
        try db.cleanOldConnectionOptions(now: Date().addingTimeInterval(90_000))
        XCTAssertTrue(entryIsMissing(orphan))
        for file in [link, other, dir, hardlink] { XCTAssertFalse(entryIsMissing(file)) }
        XCTAssertEqual(chmod(layout.run.path, 0o755), 0)
        XCTAssertThrowsError(try db.checkedPing()) {
            XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("database.options-private", layout.run.path))
        }
        XCTAssertThrowsError(try db.cleanOldConnectionOptions())
        var stat = stat()
        XCTAssertEqual(lstat(layout.run.path, &stat), 0)
        XCTAssertEqual(stat.st_mode & 0o777, 0o755)
    }

    func testMultisiteRequiresOriginalPortAndPath() throws {
        let network = BackupMultisite(mode: .subdirectory, siteCount: 2, networkURL: "http://localhost:45190/network/")
        XCTAssertNoThrow(try network.requireDestination(port: 45190, path: "network"))
        XCTAssertThrowsError(try network.requireDestination(port: 45191, path: "network"))
        XCTAssertThrowsError(try network.requireDestination(port: 45190, path: "copy"))
    }

    func testNetworkTypeMustMatchStaticConfiguration() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let settings = Settings(sharedRoot: base, brewPrefix: base, sitePort: 45901, healthPort: 45902)
        let stack = LocalStack(home: base)
        let site = Site(id: "blog", name: "Blog", path: "blog", kind: .wordpress, database: "lw_blog", php: "8.3")
        try directory(base, privateAccess: true)
        try Data().write(to: base.appending(path: ".htaccess"))
        let config = """
        <?php
        \(localWordPressConnectionBlock)
        $table_prefix='wp_';
        define('MULTISITE', true);
        define('SUBDOMAIN_INSTALL', true);
        define('DOMAIN_CURRENT_SITE','localhost:45901');
        define('PATH_CURRENT_SITE','/blog/');
        define('SITE_ID_CURRENT_SITE',1);
        define('BLOG_ID_CURRENT_SITE',1);
        if (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }
        require_once ABSPATH.'wp-settings.php';
        """
        let file = base.appending(path: "wp-config.php")
        try Data(config.utf8).write(to: file)
        XCTAssertEqual(try stack.backupWordPressConfiguration(site, folder: base, settings: settings)?.mode, .subdomain)
        for declaration in ["define('SUBDOMAIN_INSTALL', false);", "define('SUNRISE', true);"] {
            let ambiguous = config.replacingOccurrences(of: "$table_prefix=", with: declaration + "\n$table_prefix=")
            try Data(ambiguous.utf8).write(to: file)
            XCTAssertThrowsError(try stack.backupWordPressConfiguration(site, folder: base, settings: settings))
        }
    }

}

extension SiteBackupTests {
    private func withStaticSite(_ body: (URL, LocalStack, Settings) throws -> Void) throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let ports = (UInt16(48290)...UInt16(48320)).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: try XCTUnwrap(ports.first), healthPort: try XCTUnwrap(ports.dropFirst().first))
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs, settings.dumps] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: layout.settings)
        try encode([Site](), to: settings.sites)
        try SharedConfiguration.initialize(in: settings)
        try stack.createSite(id: "demo", kind: .staticSite)
        try save("demo", to: settings.htdocs.appending(path: "demo/.hidden"))
        try body(root, stack, settings)
    }

    func testCreateAndExportDirectlyUnderTmp() throws {
        try withStaticSite { _, stack, _ in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let base = ["--home", stack.home.path, "site-backup"]
            let created = URL(fileURLWithPath: "/tmp/lws-create-\(UUID()).lws")
            let exported = URL(fileURLWithPath: "/tmp/lws-export-\(UUID()).lws")
            defer {
                try? removeIfPresent(created)
                try? removeIfPresent(exported)
            }
            let result = command(cli, base + ["create", "--site", "demo", "--output", created.path, "--json"], timeout: 30)
            XCTAssertEqual(result.code, 0, result.text)
            let backup = try JSONDecoder().decode(SiteBackupResult.self, from: Data(result.text.utf8))
            let id = try XCTUnwrap(backup.generations.first?.generation)
            let reply = command(cli, base + ["export", "--generation", id.uuidString, "--output", exported.path], timeout: 30)
            XCTAssertEqual(reply.code, 0, reply.text)
            XCTAssertEqual(try Data(contentsOf: created), try Data(contentsOf: exported))
            _ = try stack.siteBackup(action: "verify", file: exported)
        }
    }

    func testCreateOutputFromAnotherWorkingDirectory() throws {
        try withStaticSite { root, stack, settings in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let name = "世代 1"
            let output = root.appending(path: name)
            let vault = settings.sharedRoot.appending(path: "vault")
            let commandResult = command(cli, ["--home", stack.home.path, "site-backup", "create", "--site", "demo",
                "--output", name, "--vault", vault.path, "--allow-shared-vault", "--json"], timeout: 30, workingDirectory: root)
            XCTAssertEqual(commandResult.code, 0, commandResult.text)
            XCTAssertEqual(commandResult.text.split(separator: "\n").count, 1)
            let result = try JSONDecoder().decode(SiteBackupResult.self, from: Data(commandResult.text.utf8))
            let id = try XCTUnwrap(result.generations.first?.generation)
            let archive = vault.appending(path: id.uuidString + "/generation.lws")
            XCTAssertEqual(result.site, "demo")
            XCTAssertEqual(result.vault, vault.path)
            XCTAssertEqual(result.archivePath, archive.path)
            let destination = try XCTUnwrap(result.destination)
            XCTAssertTrue(destination.hasPrefix("/"))
            XCTAssertEqual(canonical(URL(fileURLWithPath: destination)), canonical(output))
            XCTAssertEqual(result.fileName, name)
            XCTAssertEqual(try Data(contentsOf: archive), try Data(contentsOf: output))
            XCTAssertEqual(try stack.siteBackup(action: "list", vault: vault, allowSharedVault: true).generations.first?.generation, id)
            _ = try stack.siteBackup(action: "verify", file: output)
        }
    }

    func testInvalidOutputDoesNotCapture() throws {
        try withStaticSite { root, stack, settings in
            let file = root.appending(path: "exists")
            let link = root.appending(path: "link")
            try save("original", to: file)
            try fs.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "missing"))
            let vault = root.appending(path: "vault")
            let folders = [vault, settings.htdocs, settings.htdocs.appending(path: "demo"),
                           settings.dumps, settings.sharedRoot.appending(path: "config"), stack.home]
            for output in [file, link, root, root.appending(path: "missing/new"), file.appending(path: "new")]
                + folders.map({ $0.appending(path: "new") }) {
                XCTAssertThrowsError(try stack.siteBackup(action: "create", site: "demo", vault: vault, file: output))
            }
            XCTAssertTrue(try stack.siteBackup(action: "list", vault: vault).generations.isEmpty)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
            XCTAssertTrue(entryIsMissing(stack.layout.state.appending(path: ".full-backup-last-failure-demo.json")))
        }
    }

    #if DEBUG
    func testFailedExportKeepsGenerationAndReportsRetry() throws {
        try withStaticSite { root, original, _ in
            var stack = original
            let output = root.appending(path: "race")
            stack.backupCheckpoint = { phase in
                if phase == "before-export" { try? save("other", to: output) }
            }
            var message = ""
            XCTAssertThrowsError(try stack.siteBackup(action: "create", site: "demo", file: output)) {
                message = $0.localizedDescription
            }
            let rows = try stack.siteBackup(action: "list").generations
            XCTAssertEqual(rows.count, 1)
            let id = try XCTUnwrap(rows.first?.generation)
            XCTAssertTrue(message.contains("site-backup list"))
            XCTAssertTrue(message.contains("site-backup export --generation \(id.uuidString) --output"))
            _ = try stack.siteBackup(action: "verify", generation: id)
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "other")
            XCTAssertFalse(try fs.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".export-") })
        }
    }
    #endif

    func testBackupUsageAndConflicts() throws {
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let base = ["--home", root.path, "site-backup"]
        for help in ["help", "--help"] {
            let reply = command(cli, base + [help])
            XCTAssertEqual(reply.code, 0)
            XCTAssertTrue(reply.text.contains("create --site S [--output FILE]"))
        }
        let id = UUID().uuidString
        for args in [["verify", "--from", "file", "--generation", id], ["list", "--output", "file"],
                     ["restore", "--from", "file"], ["import", "--from", "file", "--confirm", "--dry-run"],
                     ["restore", "--resume", "--rollback"], ["restore", "--generation", id, "--resume"],
                     ["restore", "--generation", id, "--rollback"]] {
            let reply = command(cli, base + args + ["--json"])
            XCTAssertEqual(reply.code, 2)
            let object = try JSONDecoder().decode([String: String].self, from: Data(reply.text.utf8))
            let message = try XCTUnwrap(object["error"])
            for option in args.filter({ $0.hasPrefix("--") && !(args.first == "import" && $0 == "--from") }) {
                XCTAssertTrue(message.contains(option), message)
            }
            if args.first == "restore", args.contains("--from") {
                XCTAssertTrue(message.contains("import --from") && message.contains("--generation"))
            }
        }
    }

    func testOutputErrorMapping() {
        let path = URL(fileURLWithPath: "/example")
        for code in [EACCES, EPERM, EROFS] {
            XCTAssertEqual(backupOutputError(code, path).message, backupError("permission", path.path).message)
        }
        XCTAssertEqual(backupOutputError(ENOSPC, path).message, backupError("space", path.path).message)
    }
}
