import Darwin
import Foundation
import XCTest
import os
@testable import localweb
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

func withStaticSite(_ body: (URL, LocalStack, Settings) throws -> Void) throws {
    let root = try makeServiceTestDirectory()
    defer { try? removeIfPresent(root) }
    try withStaticSite(at: root, body)
}

func withStaticSite(at root: URL, _ body: (URL, LocalStack, Settings) throws -> Void) throws {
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

extension SiteBackupTests {
    func testMissingGenerationIsDistinctFromAnUnsupportedDirectory() throws {
        try withStaticSite { _, stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            let id = UUID()
            let folder = vault.generation(id)
            func expect(_ key: String) {
                XCTAssertThrowsError(try vault.requireSupported(id)) { error in
                    XCTAssertEqual((error as? LocalWebError)?.message, backupError(key).message)
                    XCTAssertEqual(BackupFailure.classify(error), .invalid)
                    if key == "generation-missing" {
                        XCTAssertEqual(BackupFailure.safeMessage(error), backupError(key).message)
                    }
                }
            }
            expect("generation-missing")
            try directory(folder, privateAccess: true)
            expect("legacy-generation")
            XCTAssertEqual(chmod(folder.path, 0), 0)
            expect("legacy-generation")
            XCTAssertEqual(chmod(folder.path, 0o700), 0)
            try removeEmptyDirectory(folder)
            try fs.createSymbolicLink(at: folder, withDestinationURL: folder.appendingPathExtension("absent"))
            expect("legacy-generation")
        }
    }

    func testTypedBackupUnderTemporaryDirectory() throws {
        try checkTypedBackup(under: FileManager.default.temporaryDirectory)
    }

    func testTypedBackupUnderTmp() throws {
        for path in ["/tmp", "/private/tmp"] {
            try checkTypedBackup(under: URL(fileURLWithPath: path, isDirectory: true))
        }
    }

    private func checkTypedBackup(under parent: URL) throws {
        let root = parent.appending(path: "lws-backup-" + UUID().uuidString)
        guard mkdir(root.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        defer { try? removeIfPresent(root) }
        try withStaticSite(at: root) { _, stack, settings in
            _ = try stack.performBackup(.createVault)
            let site = try stack.reviewBackupSite("demo")
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(site)),
                  case .listed(_, let rows) = try stack.performBackup(.list()) else { return XCTFail() }
            XCTAssertEqual(rows.map(\.receipt), [receipt])
            let output = settings.sharedRoot.appending(path: "copy.lws")
            let listed = try XCTUnwrap(rows.first)
            guard case .exported(let exported, _, let notice) = try stack.performBackup(.export(listed.receipt, output: output))
            else { return XCTFail() }
            XCTAssertEqual(exported, receipt)
            XCTAssertEqual(notice, coreText("siteBackup.export-shared", coreText("siteBackup.contains.files")))
            XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: receipt.archive))

            let link = root.appending(path: "link")
            try fs.createSymbolicLink(at: link, withDestinationURL: settings.sharedRoot)
            XCTAssertThrowsError(try SiteBackupArchive.inventory(link.appending(path: "htdocs/demo")))
            XCTAssertThrowsError(try stack.backupVaultDestination(link.appending(path: "vault")))
            XCTAssertThrowsError(try stack.backupVaultDestination(settings.sharedRoot))
            let legacy = canonical(settings.dumps).appending(path: ".redmine/item")
            XCTAssertTrue(BackupVault.overlapsLegacyStorage(legacy, layout: stack.layout, settings: settings))
        }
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

extension SiteBackupTests {
    func testExistingAndNewVaultSharedConsentAndZeroSites() throws {
        try withStaticSite { root, stack, settings in
            let empty = root.appending(path: "empty")
            try directory(empty, privateAccess: true)
            let selection = BackupVaultSelection(location: empty)
            XCTAssertThrowsError(try stack.performBackup(.list(), vault: selection))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: empty.path).isEmpty)
            XCTAssertThrowsError(try stack.performBackup(.list()))
            XCTAssertTrue(entryIsMissing(stack.layout.backups.appending(path: "full")))
            let shared = settings.sharedRoot.appending(path: "private")
            XCTAssertTrue(try stack.backupVaultDestination(shared).shared)
            XCTAssertThrowsError(try stack.performBackup(.createVault, vault: .init(location: shared)))
            XCTAssertTrue(entryIsMissing(shared))
            _ = try stack.performBackup(.createVault, vault: .init(location: shared, allowShared: true))
            XCTAssertThrowsError(try stack.performBackup(.list(), vault: .init(location: shared)))
            guard case .vaultCreated(let vault) = try stack.performBackup(.createVault, vault: selection) else { return XCTFail() }
            XCTAssertThrowsError(try stack.performBackup(.createVault, vault: selection))
            let review = try stack.reviewBackupSite("demo")
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review), vault: selection)
            else { return XCTFail() }
            try encode([Site](), to: settings.sites)
            _ = try stack.performBackup(.change(receipt, .pin))
            _ = try stack.performBackup(.change(receipt, .freeze))
            guard case .listed(let actual, let rows) = try stack.performBackup(.list(), vault: selection) else { return XCTFail() }
            XCTAssertEqual(vault, actual)
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.receipt, receipt)
            XCTAssertEqual(row.receipt.creationId, review.creationId)
            XCTAssertEqual(row.size, try BackupFileStamp(receipt.archive).size)
            XCTAssertEqual(row.verification, .verified)
            XCTAssertEqual(row.freeze, .frozen(receipt.generation))
            XCTAssertEqual(row.pinned, true)
            XCTAssertThrowsError(try stack.performBackup(.change(receipt, .delete)))
            _ = try stack.performBackup(.change(receipt, .unpin))
            _ = try stack.performBackup(.change(receipt, .unfreeze, representative: receipt.generation))
            _ = try stack.performBackup(.verifyGeneration(receipt))
            let saved = try Data(contentsOf: receipt.archive)
            try Data([1]).write(to: receipt.archive)
            guard case .listed(_, let unknown) = try stack.performBackup(.list(), vault: selection) else { return XCTFail() }
            XCTAssertNil(unknown.first?.pinned)
            XCTAssertEqual(unknown.first?.freeze, .unknown)
            try saved.write(to: receipt.archive)
            guard case .deleted(let id) = try stack.performBackup(.change(receipt, .delete)) else { return XCTFail() }
            XCTAssertEqual(id, receipt.generation)
        }
    }

    func testImmediateBusyReleasesEarlierLocks() throws {
        try withStaticSite { _, stack, _ in
            guard case .vaultCreated(let vault) = try stack.performBackup(.createVault) else { return XCTFail() }
            let locks = [stack.home.appending(path: ".db-admin.lock"), stack.home.appending(path: ".lock"),
                         vault.folder.appending(path: ".lock")]
            for (i, file) in locks.enumerated() {
                try stack.withLocalLock(at: file) {
                    let start = ContinuousClock.now
                    XCTAssertThrowsError(try stack.performBackup(.list())) {
                        XCTAssertEqual(($0 as? BackupFailure)?.kind, .busy)
                    }
                    if i == 1 {
                        XCTAssertThrowsError(try stack.fullRestoreRecoveries()) {
                            XCTAssertEqual(($0 as? BackupFailure)?.kind, .busy)
                        }
                    }
                    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
                    for earlier in locks.prefix(i) { try stack.withLocalLock(at: earlier, deadline: .now) {} }
                }
                _ = try stack.performBackup(.list())
            }
        }
    }

    func testProgressAndCooperativeCancellation() throws {
        try withStaticSite { root, stack, settings in
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            let output = root.appending(path: "new.lws")
            let other = root.appending(path: ".export-" + UUID().uuidString)
            try save("other", to: other)
            try Data(repeating: 7, count: 2_500_000).write(to: settings.htdocs.appending(path: "demo/large"))
            let events = OSAllocatedUnfairLock(initialState: [BackupProgress]())
            let context = BackupContext(progress: { event in events.withLock { $0.append(event) } },
                cancelled: { events.withLock { ($0.last?.bytes ?? 0) > 0 } })
            XCTAssertThrowsError(try stack.performBackup(.create(review), context: .init(cancelled: { true }))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .cancelled)
            }
            XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
            var saved: BackupReceipt?
            XCTAssertThrowsError(try stack.performBackup(.create(review, output: output), context: context)) {
                let failure = $0 as? BackupFailure
                XCTAssertEqual(failure?.phase, .copying)
                XCTAssertEqual(failure?.kind, .cancelled)
                XCTAssertEqual(failure?.cleanup.temporaryFile, .completed)
                saved = failure?.committed.captured
            }
            let receipt = try XCTUnwrap(saved)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".export-") }, [other.lastPathComponent])
            XCTAssertTrue(entryIsMissing(output))
            let history = events.withLock { $0 }
            XCTAssertTrue(history.contains { $0.phase == .inventory && $0.totalBytes == nil && ($0.bytes ?? 0) > 0 })
            XCTAssertTrue(history.contains { $0.phase == .writing && $0.bytes == $0.totalBytes && $0.count == $0.totalCount })
            for event in history {
                XCTAssertEqual(event.operationID, context.operationID)
                XCTAssertLessThanOrEqual(event.count ?? 0, event.totalCount ?? .max)
                XCTAssertLessThanOrEqual(event.bytes ?? 0, event.totalBytes ?? .max)
                XCTAssertEqual(event.cancellable, [.starting, .copying].contains(event.phase))
            }
            for (a, b) in zip(history, history.dropFirst()) {
                XCTAssertLessThanOrEqual(a.pass, b.pass)
                if a.pass == b.pass {
                    XCTAssertLessThanOrEqual(a.bytes ?? 0, b.bytes ?? 0)
                    XCTAssertLessThanOrEqual(a.count ?? 0, b.count ?? 0)
                }
            }
            XCTAssertThrowsError(try stack.performBackup(.verifyFile(receipt.archive), context: context)) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .cancelled)
                XCTAssertEqual(($0 as? BackupFailure)?.phase, .reading)
            }
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.map(\.verification), ["verified"])
            _ = try stack.performBackup(.verifyGeneration(receipt), context: context)
            guard case .fileVerified(let summary) = try stack.performBackup(.verifyFile(receipt.archive)) else { return XCTFail() }
            XCTAssertEqual(summary.manifestSHA256, receipt.manifestSHA256)
        }
    }

    #if DEBUG
    func testCommittedCaptureAndCheckedRetry() throws {
        for code in [EACCES, EROFS, ENOSPC] {
            try withStaticSite { root, stack, _ in
                _ = try stack.performBackup(.createVault)
                let review = try stack.reviewBackupSite("demo")
                let output = root.appending(path: "result.lws")
                XCTAssertThrowsError(try stack.performBackup(.create(review, output: root))) {
                    XCTAssertNil(($0 as? BackupFailure)?.committed.captured)
                }
                XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
                var context = BackupContext()
                context.copyError = code
                var fault: BackupFailure?
                XCTAssertThrowsError(try stack.performBackup(.create(review, output: output), context: context)) {
                    fault = $0 as? BackupFailure
                }
                let failure = try XCTUnwrap(fault)
                XCTAssertEqual(failure.kind, code == ENOSPC ? .noSpace : .permission)
                XCTAssertEqual(failure.cleanup.admission, .completed)
                XCTAssertNil(failure.committed.output)
                let receipt = try XCTUnwrap(failure.committed.captured)
                var rows = try stack.siteBackup(action: "list").generations
                XCTAssertEqual(rows.map(\.generation), [receipt.generation])
                XCTAssertThrowsError(try stack.performBackup(.export(receipt, output: output), vault: .init(marker: UUID())))
                let original = rows.removeFirst()
                let wrong = SiteBackupRecord(generation: original.generation, site: original.site, creationId: original.creationId,
                    createdAt: original.createdAt, purpose: original.purpose, manifestSHA256: "wrong", verification: "verified", pinned: false)
                let vault = try BackupVault(stack: stack, settings: stack.settings(), location: nil, allowShared: false, mode: .openExisting)
                XCTAssertThrowsError(try stack.performBackup(.export(BackupReceipt(wrong, in: vault), output: output))) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
                }
                XCTAssertTrue(entryIsMissing(output))
                guard case .exported(let actual, _, _) = try stack.performBackup(.export(receipt, output: output)) else { return XCTFail() }
                XCTAssertEqual(actual, receipt)
                XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: receipt.archive))
                XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
            }
        }
    }
    #endif
}

extension SiteBackupTests {
    func testCLIBackupStreamsAndExitCodes() throws {
        try withStaticSite { root, stack, _ in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let output = root.appending(path: "verified.lws")
            _ = try stack.siteBackup(action: "create", site: "demo", file: output)
            func check(_ args: [String], _ code: Int32, stdout: Data = Data(), stderr: [Data] = [Data()]) throws {
                let task = Process()
                let out = Pipe(), err = Pipe()
                task.executableURL = cli
                task.arguments = ["--home", stack.home.path, "site-backup"] + args
                task.standardOutput = out
                task.standardError = err
                try task.run()
                task.waitUntilExit()
                XCTAssertEqual(task.terminationStatus, code)
                XCTAssertEqual(out.fileHandleForReading.readDataToEndOfFile(), stdout)
                XCTAssertTrue(stderr.contains(err.fileHandleForReading.readDataToEndOfFile()))
            }
            for json in [false, true] {
                let suffix = json ? ["--json"] : []
                let encoder = JSONEncoder()
                encoder.outputFormatting = json ? [.sortedKeys] : [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let list = try stack.siteBackup(action: "list")
                let row = try XCTUnwrap(list.generations.first)
                try check(["list"] + suffix, 0, stdout: try encoder.encode(list) + Data([10]))
                try check(["verify", "--from", output.path] + suffix, 0, stdout: try encoder.encode(SiteBackupResult()) + Data([10]))
                try check(["check", "--generation", row.generation.uuidString] + suffix, 0,
                          stdout: try encoder.encode(SiteBackupResult(generations: [row])) + Data([10]))
                func failures(_ messages: [String]) throws -> [Data] {
                    try messages.map { message in
                        json ? try JSONEncoder().encode(["error": message]) + Data([10]) : Data("localweb: \(message)\n".utf8)
                    }
                }
                try check(["create", "--site", "missing"] + suffix, 1, stderr: try failures([
                    "サイト missing がありません。登録 ID を確認してください。", "Site missing was not found. Check the registered ID."]))
                try check(["restore", "--resume", "--rollback"] + suffix, 2, stderr: try failures([
                    "--resume と --rollback は同時に指定できません。", "Cannot use --resume together with --rollback."]))
                // Foundation reads the argument domain before the CLI reports invalid options.
                for language in ["ja", "en"] {
                    let options = suffix + ["-AppleLanguages", "(" + language + ")"]
                    for verb in ["list", "verify", "create"] {
                        let text = Localization.$languageOverride.withValue(language) { coreText("cli.invalid-option") }
                        try check([verb] + options, 2, stderr: try failures([text]))
                    }
                }
            }
        }
    }

    @MainActor
    func testCLILocalizedBackupFailures() async throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let home = root.appending(path: "test")
        let stack = LocalStack(home: home)
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root, sitePort: 49710, healthPort: 49711)
        for path in [stack.layout.config, settings.htdocs, settings.dumps, stack.layout.state, stack.layout.staging,
                     stack.layout.backups, stack.layout.run, stack.layout.logs, stack.layout.data] {
            try directory(path, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        try encode([Site](), to: settings.sites)
        let file = root.appending(path: "missing")
        for language in ["ja", "en"] {
            let messages = language == "ja"
                ? ["サイト missing がありません。登録 ID を確認してください。", "入力ファイル \(file.path) が見つかりません。"]
                : ["Site missing was not found. Check the registered ID.", "Input file \(file.path) was not found."]
            for suffix in [[], ["--json"]] {
                for (args, expected) in zip([["create", "--site", "missing"], ["verify", "--from", file.path]], messages) {
                    await Localization.$languageOverride.withValue(language) {
                        do {
                            try await CLI.run(["--home", home.path, "site-backup"] + args + suffix)
                            XCTFail("Expected a localized failure")
                        } catch { XCTAssertEqual(error.localizedDescription, expected) }
                    }
                }
            }
        }
    }
}

extension SiteBackupTests {
    func testCancelledExportPreservesReplacedTemporaryName() throws {
        try withStaticSite { root, stack, _ in
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            let replacement = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
            let context = BackupContext(progress: { event in
                guard event.phase == .copying, event.bytes == 0 else { return }
                do {
                    let name = try XCTUnwrap(fs.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".export-") })
                    let file = root.appending(path: name)
                    try fs.removeItem(at: file)
                    try save("replacement", to: file)
                    replacement.withLock { $0 = file }
                } catch { XCTFail("Could not replace temporary name") }
            }, cancelled: { replacement.withLock { $0 != nil } })
            let output = root.appending(path: "copy.lws")
            XCTAssertThrowsError(try stack.performBackup(.export(receipt, output: output), context: context)) {
                let failure = $0 as? BackupFailure
                XCTAssertEqual(failure?.kind, .cancelled)
                XCTAssertEqual(failure?.cleanup.temporaryFile, .failed)
                XCTAssertEqual(failure?.cleanup.retained, replacement.withLock { $0 })
            }
            XCTAssertTrue(entryIsMissing(output))
            let retained = try XCTUnwrap(replacement.withLock { $0 })
            XCTAssertEqual(try String(contentsOf: retained, encoding: .utf8), "replacement")
        }
    }

    func testContentChangeDuringCaptureCannotBecomeVerified() throws {
        try withStaticSite { _, stack, settings in
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            let source = settings.htdocs.appending(path: "demo/.hidden")
            let context = BackupContext(progress: { event in
                if event.phase == .reading { try? save("changed", to: source) }
            })
            XCTAssertThrowsError(try stack.performBackup(.create(review), context: context)) {
                XCTAssertNil(($0 as? BackupFailure)?.committed.captured)
            }
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "changed")
            XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
        }
    }

    func testAdmissionFailureAfterPublicationPreservesReceipt() throws {
        try withStaticSite { root, stack, _ in
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            let file = try stack.backupJournal("demo")
            let context = BackupContext(progress: { event in
                if event.phase == .admission { try? writePrivateFile(Data(), to: file) }
            })
            let output = root.appending(path: "result.lws")
            XCTAssertThrowsError(try stack.performBackup(.create(review, output: output), context: context)) {
                let failure = $0 as? BackupFailure
                XCTAssertEqual(failure?.phase, .admission)
                XCTAssertNotNil(failure?.committed.captured)
                XCTAssertNil(failure?.committed.output)
                XCTAssertEqual(failure?.cleanup.admission, .failed)
            }
            XCTAssertFalse(entryIsMissing(file))
            XCTAssertTrue(entryIsMissing(output))
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
        }
    }
}

extension SiteBackupTests {
    func testRestoreRejectsReplacedUnmanagedTarget() throws {
        for single in [false, true] {
            try withStaticSite { root, stack, settings in
                let site = Site(id: "demo", name: "Demo", path: single ? "demo.php" : "demo", kind: single ? .php : .staticSite,
                                database: nil, php: single ? "8.3" : nil, creationId: UUID())
                try encode([site], to: settings.sites)
                let target = settings.htdocs.appending(path: site.path)
                if single { try save("first", to: target) }
                let review = try stack.reviewBackupSite(site.id)
                _ = try stack.performBackup(.createVault)
                guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
                try fs.moveItem(at: target, to: root.appending(path: "original"))
                if !single { try directory(target) }
                let replacement = single ? target : target.appending(path: "other")
                try save("other", to: replacement)
                XCTAssertThrowsError(try stack.performBackup(.restore(review, receipt, confirmSharedFiles: true))) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
                }
                XCTAssertEqual(try String(contentsOf: replacement, encoding: .utf8), "other")
                XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
                XCTAssertTrue(entryIsMissing(try stack.backupJournal(site.id)))
            }
        }
    }

    func testUnfreezeRejectsChangedRepresentative() throws {
        try withStaticSite { _, stack, _ in
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)),
                  case .changed(let row) = try stack.performBackup(.change(receipt, .freeze)),
                  case .restored(_, let newer?, _) = try stack.performBackup(.restore(review, receipt, confirmSharedFiles: true))
            else { return XCTFail() }
            XCTAssertThrowsError(try stack.performBackup(.change(row.receipt, .unfreeze, representative: receipt.generation))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .freezeChanged)
            }
            guard case .listed(_, let rows) = try stack.performBackup(.list()) else { return XCTFail() }
            XCTAssertTrue(rows.allSatisfy { $0.freeze == .frozen(newer) })
        }
    }

    func testCaptureRetainsReplacedOrUnexpectedWork() throws {
        for scenario in ["replace", "unknown", "vault", "vaultReplace"] {
            try withStaticSite { root, stack, _ in
                guard case .vaultCreated(let vault) = try stack.performBackup(.createVault) else { return XCTFail() }
                let review = try stack.reviewBackupSite("demo")
                let inVault = scenario.hasPrefix("vault")
                let parent = inVault ? vault.folder : stack.layout.staging
                let context = BackupContext(progress: { progress in
                    guard progress.phase == .publishing,
                          let work = try? fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                            .first(where: { $0.lastPathComponent.hasPrefix(inVault ? ".capture-" : "full-") })
                    else { return }
                    if scenario == "replace" || scenario == "vaultReplace" {
                        try? fs.moveItem(at: work, to: root.appending(path: "original"))
                        try? directory(work, privateAccess: true)
                    }
                    try? save("other", to: work.appending(path: "unknown"))
                })
                XCTAssertThrowsError(try stack.performBackup(.create(review), context: context)) {
                    let failure = $0 as? BackupFailure
                    guard let kept = failure?.cleanup.leftovers.first else { return XCTFail() }
                    XCTAssertEqual(kept.path.deletingLastPathComponent().path, parent.path)
                    XCTAssertEqual(try? String(contentsOf: kept.path.appending(path: "unknown"), encoding: .utf8), "other")
                    XCTAssertEqual(failure?.committed.captured == nil, inVault)
                }
            }
        }
    }
}

extension SiteBackupTests {
    func testLiveGUIFailureOmitsWordPressConfig() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1" else {
            throw XCTSkip("Requires a private MariaDB fixture")
        }
        try withStaticSite { root, stack, original in
            let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                    sitePort: original.sitePort, healthPort: original.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try stack.createSite(id: "sample", kind: .php, database: true)
            let source = try stack.reviewBackupSite("sample").site
            let wp = Site(id: source.id, name: source.name, path: source.path, kind: .wordpress,
                          database: source.database, php: source.php, creationId: source.creationId)
            try encode([wp], to: settings.sites)
            let token = "config-canary-" + UUID().uuidString
            let folder = settings.htdocs.appending(path: wp.path)
            try save("""
            <?php
            \(localWordPressConnectionBlock)
            $table_prefix='wp_';
            define('WP_CONTENT_DIR','\(root.appending(path: token).path)');
            if (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }
            require_once ABSPATH.'wp-settings.php';
            """, to: folder.appending(path: "wp-config.php"))
            XCTAssertThrowsError(try stack.backupWordPressConfiguration(wp, folder: folder, settings: settings)) {
                XCTAssertTrue($0.localizedDescription.contains(token))
            }
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite(wp.id)
            XCTAssertThrowsError(try stack.performBackup(.create(review))) {
                XCTAssertFalse($0.localizedDescription.contains(token))
            }
            let record = stack.layout.state.appending(path: ".full-backup-last-failure-sample.json")
            let text = try String(contentsOf: record, encoding: .utf8)
            XCTAssertFalse(text.contains(token) || text.contains(root.path))
        }
    }
}

extension SiteBackupTests {
    func testSafetyMissingFreezeRepresentativePreservesLineage() throws {
        try withStaticSite { root, stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            let review = try stack.reviewBackupSite("demo")
            guard case .captured(let owner, _, _) = try stack.performBackup(.create(review)),
                  case .captured(let healthy, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            _ = try stack.performBackup(.change(owner, .freeze))
            let protection = vault.frozen(try vault.record(owner.generation))
            let stamp = try BackupFileStamp(protection)
            let parked = root.appending(path: "offline")
            let directory = vault.generation(owner.generation)
            for item in [directory, vault.receipt(owner.generation), owner.archive] {
                try fs.moveItem(at: item, to: parked)
                let unavailable = try vault.summary(vault.record(healthy.generation))
                XCTAssertEqual(unavailable.freeze, .unknown)
                XCTAssertTrue(unavailable.freezeGuidance?.contains(owner.generation.uuidString) == true)
                for language in ["ja", "en"] {
                    try Localization.$languageOverride.withValue(language) {
                        XCTAssertThrowsError(try stack.performBackup(.change(healthy, .unfreeze, representative: owner.generation))) {
                            let failure = $0 as? BackupFailure
                            XCTAssertEqual(failure?.kind.rawValue, "freezeUnavailable")
                            XCTAssertTrue(failure?.safeDetail.contains(owner.generation.uuidString) == true)
                            XCTAssertTrue(failure?.safeDetail.contains(language == "ja" ? "同期" : "sync") == true)
                        }
                    }
                }
                XCTAssertThrowsError(try stack.siteBackup(action: "freeze", generation: healthy.generation)) {
                    XCTAssertTrue($0.localizedDescription.contains(owner.generation.uuidString))
                }
                XCTAssertThrowsError(try stack.performBackup(.restore(review, healthy, confirmSharedFiles: true))) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind.rawValue, "freezeUnavailable")
                }
                XCTAssertTrue(entryIsMissing(try stack.backupJournal("demo")))
                XCTAssertThrowsError(try stack.siteBackup(action: "delete", generation: healthy.generation))
                _ = try stack.performBackup(.verifyGeneration(healthy))
                _ = try stack.performBackup(.export(healthy, output: root.appending(path: UUID().uuidString + ".lws")))
                try fs.moveItem(at: parked, to: item)
                XCTAssertEqual(try BackupFileStamp(protection), stamp)
                XCTAssertEqual(try vault.summary(vault.record(healthy.generation)).freeze, .frozen(owner.generation))
            }
            try fs.moveItem(at: directory, to: parked)
            try stack.createSite(id: "other", kind: .staticSite)
            let other = try XCTUnwrap(stack.siteBackup(action: "create", site: "other").generations.first)
            _ = try stack.siteBackup(action: "delete", generation: other.generation)
            XCTAssertEqual(try BackupFileStamp(protection), stamp)
        }
    }

    func testSafetyStoredVerificationRequiresMatchingFile() throws {
        try withStaticSite { _, stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            let review = try stack.reviewBackupSite("demo")
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            let archive = receipt.archive
            let bytes = try Data(contentsOf: archive)
            let original = try vault.record(receipt.generation)
            try writePrivateFile(bytes, to: archive)
            XCTAssertEqual(try vault.requireSupported(receipt.generation).verification, "unverified")
            XCTAssertEqual(try stack.siteBackup(action: "freeze", generation: receipt.generation).generations.first?.verification, "unverified")
            guard case .changed(let row) = try stack.performBackup(.change(receipt, .pin)) else { return XCTFail() }
            XCTAssertEqual(row.verification, .unverified)
            let stored = try decodeUniqueRecord(SiteBackupRecord.self, from: vault.receipt(receipt.generation))
            XCTAssertEqual(stored.verification, original.verification)
            XCTAssertEqual(stored.checkedFile, original.checkedFile)
            XCTAssertEqual(try stack.siteBackup(action: "verify", generation: receipt.generation).generations.first?.verification, "verified")
        }
    }
}
