import Darwin
import Foundation
import XCTest
import os
@testable import LocalWebCore

final class SiteDuplicationTests: XCTestCase {
    private func verified(_ root: URL, _ stack: LocalStack) throws -> VerifiedBackupFile {
        let file = root.appending(path: UUID().uuidString + ".lws")
        _ = try stack.siteBackup(action: "create", site: "demo", file: file)
        guard case .fileVerified(let verified) = try stack.performBackup(.verifyFile(file)) else { throw CreationMismatch() }
        return verified
    }

    private func plan(_ stack: LocalStack, _ file: VerifiedBackupFile, path: String = "new") throws -> BackupImportPlan {
        let target = BackupImportTarget(id: "new", path: path)
        guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
        else { throw CreationMismatch() }
        return plan
    }

    private func preview(_ stack: LocalStack, id: String = "demo", target: BackupImportTarget? = nil) throws -> BackupDuplicatePreview {
        guard case .duplicatePreview(let preview) = try stack.performBackup(.previewDuplicate(id, target: target))
        else { throw CreationMismatch() }
        return preview
    }

    private func duplicate(_ stack: LocalStack, id: String = "demo") throws -> (BackupDuplicateSession, BackupImportPlan) {
        let request = try preview(stack, id: id)
        XCTAssertEqual(request.refusals, [])
        guard case .duplicatePlanned(let session, .ready(let plan)) = try stack.performBackup(.duplicate(request))
        else { throw CreationMismatch() }
        return (session, plan)
    }

    #if DEBUG
    func testImportAndDuplicationRefuseOtherVolumeAtReview() throws {
        try withStaticSite { root, stack, settings in
            let file = try verified(root, stack)
            let receipt = try XCTUnwrap(stack.siteBackup(action: "list").generations.first)
            let target = BackupImportTarget(id: "new", path: "new")
            let destination = settings.htdocs.appending(path: target.path)
            let before = try Data(contentsOf: settings.sites)
            var blocked = stack
            blocked.importStagingDevice = try FolderIdentity(settings.htdocs).device ^ 1
            let expected = backupError("volume", destination.path)
            XCTAssertThrowsError(try blocked.siteBackup(action: "import", site: "new", file: file.file, path: "new")) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, expected.message)
            }
            XCTAssertThrowsError(try blocked.performBackup(.planImport(file, target))) {
                XCTAssertEqual(($0 as? BackupFailure)?.safeDetail, expected.localizedDescription)
            }
            XCTAssertThrowsError(try blocked.importGeneration(receipt.generation, vault: .init(), site: "new",
                name: nil, path: nil, schema: nil, php: nil, confirm: false)) {
                XCTAssertEqual($0.localizedDescription, expected.localizedDescription)
            }
            XCTAssertThrowsError(try preview(blocked, target: target)) {
                XCTAssertEqual(($0 as? BackupFailure)?.safeDetail, expected.localizedDescription)
            }
            XCTAssertTrue(entryIsMissing(destination))
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty)
        }
    }
    #endif

    func testSummaryConflictsAndCLIDryRun() throws {
        try withStaticSite { root, stack, settings in
            let file = try verified(root, stack)
            XCTAssertEqual(file.source.original, .init(id: "demo", path: "demo"))
            XCTAssertEqual(file.source.port, settings.sitePort)
            XCTAssertEqual(file.source.kind, .staticSite)
            XCTAssertFalse(file.source.singleFile)
            XCTAssertFalse(file.source.hasDatabase)
            let cli = try stack.siteBackup(action: "import", file: file.file)
            XCTAssertTrue(cli.dryRun == true && cli.conflicts?.isEmpty == false)
            XCTAssertNil(cli.site)
            let target = file.source.original
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.reservedID) && issues.contains(.overlap) && issues.contains(.destination))
            guard case .candidate(let candidate) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertEqual(candidate, .init(id: "demo_copy", path: "demo_copy"))
            for path in ["DEMO", "Demo/child"] {
                let request = BackupRequest.planImport(file, .init(id: "bad id", path: path, schema: "unexpected"))
                guard case .importPlanned(.blocked(let conflicts)) = try stack.performBackup(request) else { return XCTFail() }
                XCTAssertTrue(conflicts.contains(.overlap) && conflicts.contains(.invalidID) && conflicts.contains(.invalidSchema))
            }
            try directory(settings.dumps.appending(path: "new"))
            try save("", to: stack.layout.state.appending(path: "new.json"))
            try save("", to: siteConfig("new", layout: stack.layout))
            guard case .importPlanned(.blocked(let local)) = try stack.performBackup(.planImport(file, .init(id: "new", path: "new")))
            else { return XCTFail() }
            XCTAssertEqual(local, [.history, .state, .connection])
        }
    }

    func testCandidateSkipsUnknownLegacyIDParentChildCaseAndHistory() throws {
        try withStaticSite { _, stack, settings in
            let original = try Data(contentsOf: settings.sites)
            let extra = #",{"kind":"future","id":"demo_copy"},{"kind":"static","id":"other","name":"Other","path":"DEMO_COPY3/sub"}]"#
            try (original.dropLast() + Data(extra.utf8)).write(to: settings.sites)
            try directory(settings.dumps.appending(path: ".redmine/demo_copy2"))
            try directory(settings.dumps.appending(path: "demo_copy4"))
            XCTAssertEqual(try preview(stack).target?.id, "demo_copy5")
            let registry = try SiteRegistry(settings)
            let site = Site(id: String(repeating: "a", count: 32), name: "Long", path: "long", kind: .php,
                            database: "lw_long", php: "8.3")
            let source = BackupSource(site, singleFile: true, port: settings.sitePort)
            let candidate = try stack.copyCandidate(for: source, settings: settings, registry: registry)
            XCTAssertEqual(candidate.id, String(repeating: "a", count: 27) + "_copy")
            XCTAssertEqual(candidate.path, candidate.id + ".php")
            XCTAssertEqual(candidate.schema, "lw_" + candidate.id)
            for path in ["a/test.php", "other.html"] {
                let issues = try stack.importConflicts(.init(id: "file", path: path, schema: "lw_long2"),
                    source: source, settings: settings, registry: registry, checkPHP: false)
                XCTAssertTrue(issues.contains(.singleFile))
            }
        }
    }

    func testReviewInvalidatedByValidReplacementRegistryAndParent() throws {
        try withStaticSite { root, stack, settings in
            let first = try verified(root, stack), other = try verified(root, stack)
            let parent = settings.htdocs.appending(path: "parent")
            try directory(parent)
            func reject(_ plan: BackupImportPlan) throws {
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review))) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind, .reviewChanged)
                }
                XCTAssertTrue(entryIsMissing(plan.destination))
                XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo"])
                XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty)
            }
            let replaced = try plan(stack, first)
            try Data(contentsOf: other.file).write(to: first.file, options: .atomic)
            try reject(replaced)
            let changed = try plan(stack, other)
            try (Data(contentsOf: settings.sites) + Data(" ".utf8)).write(to: settings.sites)
            try reject(changed)
            let swapped = try plan(stack, other, path: "parent/child")
            try fs.moveItem(at: parent, to: root.appending(path: "old"))
            try directory(parent)
            try reject(swapped)
        }
    }

    func testRegistryWriterConflictAndCommittedCleanupFailure() throws {
        try withStaticSite { root, stack, settings in
            let file = try verified(root, stack)
            let reviewed = try plan(stack, file)
            let old = try Data(contentsOf: settings.sites)
            let conflicting = old.dropLast() + Data(#",{"id":"peer","kind":"static","name":"Peer","path":"NEW/sub"}]"#.utf8)
            var race = BackupContext()
            race.beforeImportSwap = { try conflicting.write(to: settings.sites, options: .atomic) }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(reviewed.review), context: race)) {
                XCTAssertNil(($0 as? BackupFailure)?.committed.imported)
            }
            XCTAssertEqual(try Data(contentsOf: settings.sites), conflicting)
            XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo", "peer"])
            // The concurrent row now owns an overlapping path. Keep the placed files.
            XCTAssertFalse(entryIsMissing(reviewed.destination))
            let second = try plan(stack, file, path: "another")
            var cleanup = BackupContext()
            cleanup.beforeImportCleanup = { throw POSIXError(.EACCES) }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(second.review), context: cleanup)) {
                let failure = $0 as? BackupFailure
                XCTAssertEqual(failure?.committed.imported?.id, "new")
                XCTAssertEqual(failure?.cleanup.leftovers.first?.reason, .permission)
            }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(second.review)))
            XCTAssertEqual(try SiteRegistry(settings).sites.filter { $0.id == "new" }.count, 1)
        }
    }

    func testDuplicateCleanupUnderTmp() throws {
        let root = URL(fileURLWithPath: "/tmp").appending(path: "lws-duplicate-" + UUID().uuidString)
        guard mkdir(root.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        defer { try? removeIfPresent(root) }
        try withStaticSite(at: canonical(root)) { _, stack, _ in
            let (session, _) = try duplicate(stack)
            guard case .duplicateCancelled(let cleanup) = try stack.performBackup(.cancelDuplicate(session))
            else { return XCTFail() }
            XCTAssertTrue(cleanup.leftovers.isEmpty, "\(cleanup.leftovers)")
            XCTAssertTrue(entryIsMissing(session.temporaryVault))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
        }
    }

    func testDuplicateCleanupRefusesVaultSymlink() throws {
        try withStaticSite { root, stack, _ in
            let (session, _) = try duplicate(stack)
            let moved = root.appending(path: "moved")
            try fs.moveItem(at: session.temporaryVault, to: moved)
            try fs.createSymbolicLink(at: session.temporaryVault, withDestinationURL: moved)
            guard case .duplicateCancelled(let cleanup) = try stack.performBackup(.cancelDuplicate(session))
            else { return XCTFail() }
            XCTAssertEqual(cleanup.leftovers.first?.path, session.temporaryVault)
            XCTAssertEqual(cleanup.leftovers.first?.reason, .vault)
            XCTAssertEqual(try FolderIdentity(moved), session.job.folder)
            XCTAssertFalse(entryIsMissing(session.file.file))
        }
    }

    func testDuplicatePreservesSourceAndUnknownRows() throws {
        try withStaticSite { _, stack, settings in
            let initial = try Data(contentsOf: settings.sites)
            let unknown = #"{"id":"other","kind":"future","extra":9007199254740993}"#
            try (initial.dropLast() + Data((",\n" + unknown + "]").utf8)).write(to: settings.sites)
            let registry = try SiteRegistry(settings)
            let before = try SiteBackupArchive.inventory(settings.htdocs.appending(path: "demo"))
            let (session, plan) = try duplicate(stack)
            XCTAssertEqual(plan.target, .init(id: "demo_copy", path: "demo_copy"))
            XCTAssertEqual(plan.url, "http://localhost:\(settings.sitePort)/demo_copy")
            try requirePrivateFile(session.temporaryVault, mode: 0o700, type: S_IFDIR)
            guard case .imported(let created, let cleanup) = try stack.performBackup(.confirmImport(plan.review))
            else { return XCTFail() }
            XCTAssertTrue(cleanup.leftovers.isEmpty)
            XCTAssertEqual(cleanup.sourceAdmission, .completed)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
            let after = try SiteRegistry(settings)
            XCTAssertEqual(try after.registration(at: 0), try registry.registration(at: 0))
            XCTAssertTrue(try String(contentsOf: settings.sites, encoding: .utf8).contains(unknown))
            XCTAssertEqual(after.sites.last?.id, created.id)
            XCTAssertEqual(after.sites.last?.creationId, created.creationId)
            XCTAssertNotEqual(after.sites.first?.creationId, created.creationId)
            XCTAssertEqual(try SiteBackupArchive.inventory(plan.destination), before)
            XCTAssertEqual(try SiteBackupArchive.inventory(settings.htdocs.appending(path: "demo")), before)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.data.path).isEmpty)
        }
    }

    func testReplanCancelAndGuardedLeftovers() throws {
        try withStaticSite { _, stack, settings in
            let (session, _) = try duplicate(stack)
            guard case .duplicatePlanned(_, .blocked) = try stack.performBackup(.replanDuplicate(session, .init(id: "demo", path: "demo")))
            else { return XCTFail() }
            guard case .duplicatePlanned(_, .ready) = try stack.performBackup(.replanDuplicate(session, .init(id: "alt", path: "alt")))
            else { return XCTFail() }
            guard case .duplicateCancelled(let clean) = try stack.performBackup(.cancelDuplicate(session)) else { return XCTFail() }
            XCTAssertTrue(clean.leftovers.isEmpty && entryIsMissing(session.temporaryVault))
            let (cancelled, plan) = try duplicate(stack)
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: .init(cancelled: { true }))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .cancelled)
            }
            XCTAssertTrue(entryIsMissing(cancelled.temporaryVault))
            let (protected, _) = try duplicate(stack)
            let vault = try BackupVault(stack: stack, settings: settings, location: protected.temporaryVault, allowShared: false)
            _ = try vault.change(protected.job.generation, action: "pin")
            guard case .duplicateCancelled(let kept) = try stack.performBackup(.cancelDuplicate(protected)) else { return XCTFail() }
            XCTAssertEqual(kept.leftovers.first?.path, protected.temporaryVault)
            XCTAssertEqual(kept.leftovers.first?.reason, .protected)
            XCTAssertTrue(try vault.record(protected.job.generation).pinned)
            let (extra, ready) = try duplicate(stack)
            let unknown = extra.temporaryVault.appending(path: "unknown")
            try save("keep", to: unknown)
            guard case .imported(_, let partial) = try stack.performBackup(.confirmImport(ready.review)) else { return XCTFail() }
            XCTAssertEqual(partial.leftovers.first?.path, extra.temporaryVault)
            XCTAssertEqual(try String(contentsOf: unknown, encoding: .utf8), "keep")
            XCTAssertTrue(entryIsMissing(extra.file.file))
        }
    }
}

extension SiteDuplicationTests {
    private func installPHPFixture(_ settings: Settings) throws {
        for (name, output) in [("bin/php", "8.3.1"), ("sbin/php-fpm", "PHP 8.3.1 (fpm-fcgi)")] {
            let file = settings.brewPrefix.appending(path: "opt/php@8.3/" + name)
            try directory(file.deletingLastPathComponent(), privateAccess: true)
            try save("#!/bin/sh\nprintf '%s' '\(output)'\n", to: file)
            XCTAssertEqual(chmod(file.path, 0o700), 0)
        }
    }

    func testPHPFolderAndSingleFileWithoutDatabase() throws {
        try withStaticSite { _, stack, settings in
            try installPHPFixture(settings)
            let sites = [Site(id: "script", name: "Script", path: "script.php", kind: .php, database: nil, php: "8.3"),
                         Site(id: "web", name: "Web", path: "web", kind: .php, database: nil, php: "8.3")]
            try encode(sites, to: settings.sites)
            try directory(settings.htdocs.appending(path: "web"))
            for site in sites {
                let source = settings.htdocs.appending(path: site.path)
                let file = site.id == "script" ? source : source.appending(path: "app.inc")
                try save("<?php new PDO($dsn);", to: file)
                let check = try preview(stack, id: site.id)
                XCTAssertTrue(check.notices.contains(.phpConnection))
                XCTAssertNil(check.target?.schema)
                XCTAssertEqual(check.target?.path, site.id == "script" ? "script_copy.php" : "web_copy")
                let (session, plan) = try duplicate(stack, id: site.id)
                XCTAssertEqual(session.summary.singleFile, site.id == "script")
                XCTAssertTrue(plan.notices.contains(.phpConnection))
                guard case .imported(let created, let cleanup) = try stack.performBackup(.confirmImport(plan.review))
                else { return XCTFail() }
                XCTAssertTrue(created.notices.contains(.phpConnection))
                XCTAssertEqual(cleanup.database, .notRequired)
                XCTAssertEqual(try SiteBackupArchive.inventory(source), try SiteBackupArchive.inventory(plan.destination))
                XCTAssertTrue(entryIsMissing(siteConfig(created.id, layout: stack.layout)))
            }
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.data.path).isEmpty)
        }
    }

    func testWordPressVersionUsesOnlyStandardOutput() throws {
        try withStaticSite { _, stack, settings in
            let bin = settings.brewPrefix.appending(path: "bin")
            try directory(bin)
            let php = bin.appending(path: "php")
            let wp = bin.appending(path: "wp")
            try save("#!/bin/sh\nexec \"$3\" \"$4\" \"$5\"\n", to: php)
            XCTAssertEqual(chmod(php.path, 0o700), 0)
            let site = Site(id: "blog", name: "Blog", path: "blog", kind: .wordpress, database: "lw_blog", php: "8.6")
            func probe(_ script: String) throws -> Bool {
                try save("#!/bin/sh\n[ \"$1 $2\" = '--skip-packages --version' ] || exit 2\n\(script)\n", to: wp)
                XCTAssertEqual(chmod(wp.path, 0o700), 0)
                return try WordPressCLI(settings: settings, layout: stack.layout, site: site, php: php).hasWorkingVersion
            }
            XCTAssertTrue(try probe("echo 'Deprecated: warning' >&2\necho 'WP-CLI 2.12.0'"))
            XCTAssertFalse(try probe("echo 'WP-CLI 2.12.0' >&2"))
            XCTAssertFalse(try probe("echo 'unexpected output'\necho 'WP-CLI 2.12.0'"))
            XCTAssertFalse(try probe("echo 'WP-CLI 2.12.0'\nexit 1"))
        }
    }

    func testWordPressPreflightAndPrivateRewrite() throws {
        try withStaticSite { root, stack, settings in
            try installPHPFixture(settings)
            let folder = settings.htdocs.appending(path: "blog")
            try directory(folder)
            let site = Site(id: "blog", name: "Blog", path: "blog", kind: .wordpress, database: "lw_blog", php: "8.3")
            try encode([site], to: settings.sites)
            func configure(_ declaration: String = "") throws {
                try save("""
                <?php
                \(localWordPressConnectionBlock)
                $table_prefix='wp_';
                \(declaration)
                if (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }
                require_once ABSPATH.'wp-settings.php';
                """, to: folder.appending(path: "wp-config.php"))
            }
            func refused(_ issue: BackupImportConflict) throws {
                let check = try preview(stack, id: "blog")
                XCTAssertTrue(check.refusals.contains(issue))
                XCTAssertThrowsError(try stack.performBackup(.duplicate(check)))
                XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
            }
            try configure("define('MULTISITE', true);")
            try refused(.multisite)
            try configure()
            try refused(.missingCLI)
            let cli = settings.brewPrefix.appending(path: "bin/wp")
            try directory(cli.deletingLastPathComponent())
            try save("#!/bin/sh\nexit 1\n", to: cli)
            XCTAssertEqual(chmod(cli.path, 0o700), 0)
            let php = settings.brewPrefix.appending(path: "opt/php@8.3/bin/php")
            try save("""
            #!/bin/sh
            case "$3" in
                */bin/wp) exec "$3" "$4" "$5" ;;
                *) printf '8.3.1' ;;
            esac
            """, to: php)
            XCTAssertEqual(chmod(php.path, 0o700), 0)
            try refused(.missingCLI)
            try save("#!/bin/sh\necho junk\n", to: cli)
            XCTAssertEqual(chmod(cli.path, 0o700), 0)
            try refused(.missingCLI)
            try save("#!/bin/sh\n[ \"$1 $2\" = '--skip-packages --version' ] || exit 2\necho 'WP-CLI 2.12.0'\n", to: cli)
            XCTAssertEqual(chmod(cli.path, 0o700), 0)
            for declaration in ["define('WP_HOME','http://localhost/blog');", "define('WP_SITEURL', getenv('URL'));"] {
                try configure(declaration)
                try refused(.constants)
            }
            try configure("define('WP_HOME','http://localhost/blog');")
            let sql = root.appending(path: "fixture.sql")
            try save("-- Dump completed\n", to: sql)
            let archive = root.appending(path: "blog.lws")
            let metadata = BackupDatabase(schema: "lw_blog", charset: "utf8mb4", collation: "utf8mb4_general_ci",
                                          version: "11.8", inventory: SiteBackupArchive.emptyHash)
            let manifest = SiteBackupManifest(formatVersion: 1, generation: UUID(), createdAt: "2026-12-01T00:00:00Z",
                appVersion: "1.3.0", siteID: "blog", creationId: UUID(), name: "Blog", kind: .wordpress,
                originalURL: "http://localhost/blog", path: "blog", php: "8.3", hasDatabase: true, database: metadata,
                members: try SiteBackupArchive.inventory(folder) + SiteBackupArchive.inventory(sql, named: "database.sql"),
                exclusions: [:], acquisition: "site-quiesced", checks: [], secretTypes: [], purpose: "manual", multisite: nil)
            try SiteBackupArchive.write(manifest, source: folder, sql: sql, to: archive)
            let imported = try stack.siteBackup(action: "import", site: "copy", file: archive, path: "copy", schema: "lw_copy")
            XCTAssertEqual(imported.conflicts, [BackupImportConflict.constants.message])
            XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: "copy")))
            try configure()
            let file = folder.appending(path: ".htaccess")
            try save("RewriteRule . /blog/index.php [L]", to: file)
            try refused(.rewrite)
            let rules = "# BEGIN WordPress\nRewriteBase /blog/\nRewriteRule . /blog/index.php [L]\n# END WordPress\n"
            try save(rules, to: file)
            let check = try preview(stack, id: "blog")
            XCTAssertEqual(check.refusals, [])
            XCTAssertTrue(check.notices.contains(.rewrite))
            let destination = settings.htdocs.appending(path: "blog_copy")
            let staged = root.appending(path: "stage")
            try fs.copyItem(at: folder, to: staged)
            let revised = try stack.wordpressMove(site, folder: staged, settings: settings, destination: destination, path: "blog_copy")
            XCTAssertEqual(revised, Data(rules.replacingOccurrences(of: "/blog/", with: "/blog_copy/").utf8))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), rules)
            XCTAssertTrue(entryIsMissing(destination))
        }
    }

    func testInterruptedSourceAndPlanningCancellation() throws {
        try withStaticSite { _, stack, settings in
            let journal = try stack.backupJournal("demo")
            try save("", to: journal)
            XCTAssertEqual(try preview(stack).refusals, [.interrupted])
            try fs.removeItem(at: journal)
            let (session, _) = try duplicate(stack)
            let stopped = OSAllocatedUnfairLock(initialState: false)
            let context = BackupContext(progress: { progress in
                if progress.phase == .reading && progress.cancellable { stopped.withLock { $0 = true } }
            }, cancelled: { stopped.withLock { $0 } })
            XCTAssertThrowsError(try stack.performBackup(.replanDuplicate(session, .init(id: "alt", path: "alt")), context: context)) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .cancelled)
                XCTAssertEqual(($0 as? BackupFailure)?.cleanup.sourceAdmission, .completed)
            }
            XCTAssertTrue(entryIsMissing(session.temporaryVault))
            let (changed, plan) = try duplicate(stack)
            try save("[]", to: settings.sites)
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .reviewChanged)
            }
            XCTAssertTrue(entryIsMissing(changed.temporaryVault))
        }
    }
}

extension SiteDuplicationTests {
    func testLivePHPDatabaseDuplicate() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1" else {
            throw XCTSkip("Set LOCALWEB_TEST_LIVE_DUPLICATE=1 to use a private MariaDB fixture")
        }
        try withStaticSite { _, stack, original in
            let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                    sitePort: original.sitePort, healthPort: original.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try stack.createSite(id: "sample", kind: .php, database: true)
            let source = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "sample" })
            let connection = siteConfig(source.id, layout: stack.layout)
            let before = try fileDigest(connection)
            try stack.withBackupDatabase(source, settings: settings) { db in
                let database = try XCTUnwrap(db)
                _ = try database.serverValue("CREATE TABLE lw_sample.probe (n INT PRIMARY KEY) ENGINE=InnoDB")
                _ = try database.serverValue("INSERT INTO lw_sample.probe VALUES (27)")
            }
            let (session, plan) = try duplicate(stack, id: source.id)
            XCTAssertEqual(plan.target.schema, "lw_sample_copy")
            XCTAssertNotNil(plan.source.databaseVersion)
            guard case .imported(let created, let cleanup) = try stack.performBackup(.confirmImport(plan.review))
            else { return XCTFail() }
            XCTAssertTrue(cleanup.leftovers.isEmpty && entryIsMissing(session.temporaryVault))
            let registry = try SiteRegistry(settings)
            XCTAssertTrue(registry.sites.contains(source))
            let copy = try XCTUnwrap(registry.sites.first { $0.id == created.id })
            XCTAssertNotEqual(copy.creationId, source.creationId)
            XCTAssertTrue(try fileDigest(connection).sha256 == before.sha256)
            XCTAssertEqual(try GenerationStore.connectionDatabase(siteConfig(created.id, layout: stack.layout)), copy.database)
            XCTAssertTrue(try GenerationStore(site: copy, settings: settings, layout: stack.layout).state().unsaved)
            try stack.withBackupDatabase(copy, settings: settings) { db in
                let database = try XCTUnwrap(db)
                XCTAssertEqual(try database.serverValue("SELECT n FROM lw_sample_copy.probe"), "27")
                _ = try database.serverValue("UPDATE lw_sample_copy.probe SET n=31")
                XCTAssertEqual(try database.serverValue("SELECT n FROM lw_sample.probe"), "27")
                XCTAssertEqual(try database.serverValue("SELECT n FROM lw_sample_copy.probe"), "31")
                XCTAssertEqual(try database.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_sample_copy' AND Host='localhost'"), "1")
            }
            for service in ["apache", "mariadb", stack.snapshotDatabaseService] {
                XCTAssertNil(readRecord(service, stack.layout))
            }
        }
    }
}

extension SiteDuplicationTests {
    func testNetworkSummaryAndURLConflictBeforeSQLOrWordPress() throws {
        try withStaticSite { root, stack, settings in
            let source = root.appending(path: "network")
            try directory(source, privateAccess: true)
            try save("", to: source.appending(path: ".htaccess"))
            let sql = root.appending(path: "fixture")
            try save("not a dump", to: sql)
            let file = root.appending(path: "network.lws")
            let network = BackupMultisite(mode: .subdomain, siteCount: 3, networkURL: "http://localhost:\(settings.sitePort)/network/")
            let metadata = BackupDatabase(schema: "lw_network", charset: "utf8mb4", collation: "utf8mb4_general_ci",
                                          version: "11.8", inventory: SiteBackupArchive.emptyHash)
            let manifest = SiteBackupManifest(formatVersion: 1, generation: UUID(), createdAt: "2026-12-01T00:00:00Z",
                appVersion: "1.2.0", siteID: "network", creationId: UUID(), name: "Network", kind: .wordpress,
                originalURL: network.networkURL, path: "network", php: "8.3", hasDatabase: true, database: metadata,
                members: try SiteBackupArchive.inventory(source) + SiteBackupArchive.inventory(sql, named: "database.sql"),
                exclusions: [:], acquisition: "site-quiesced", checks: [], secretTypes: [], purpose: "manual", multisite: network)
            try SiteBackupArchive.write(manifest, source: source, sql: sql, to: file)
            guard case .fileVerified(let verified) = try stack.performBackup(.verifyFile(file)) else { return XCTFail() }
            XCTAssertEqual(verified.source.name, "Network")
            XCTAssertEqual(verified.source.network?.siteCount, 3)
            XCTAssertEqual(verified.source.network?.url, network.networkURL)
            XCTAssertEqual(verified.source.network?.subdomain, true)
            XCTAssertEqual(verified.source.php, "8.3")
            XCTAssertEqual(verified.source.databaseVersion, "11.8")
            XCTAssertEqual(verified.source.original.schema, "lw_network")
            var target = verified.source.original
            target.path = "different"
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(verified, target))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.networkURL) && issues.contains(.php))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.data.path).isEmpty)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty)
        }
    }

    func testAdmissionFailureKeepsProtectedJobAndSourceStatus() throws {
        try withStaticSite { _, stack, settings in
            let preview = try preview(stack)
            let journal = try stack.backupJournal("demo")
            let context = BackupContext(progress: { event in
                if event.phase == .admission { try? writePrivateFile(Data(), to: journal) }
            })
            XCTAssertThrowsError(try stack.performBackup(.duplicate(preview), context: context)) {
                let failure = $0 as? BackupFailure
                XCTAssertEqual(failure?.cleanup.sourceAdmission, .failed)
                XCTAssertNil(failure?.committed.imported)
                XCTAssertNil(failure?.committed.captured)
                XCTAssertEqual(failure?.cleanup.leftovers.first?.reason, .interrupted)
                XCTAssertTrue(failure?.cleanup.leftovers.first?.path.lastPathComponent.hasPrefix("duplicate-") == true)
            }
            XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo"])
        }
    }
}

extension SiteDuplicationTests {
    func testCandidateRejectsBrokenParentAndChecksCancellation() throws {
        try withStaticSite { _, stack, settings in
            let legacy = settings.dumps.appending(path: ".redmine")
            try save("wrong type", to: legacy)
            XCTAssertThrowsError(try stack.performBackup(.previewDuplicate("demo"))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .candidateParent)
            }
            try fs.removeItem(at: legacy)
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let stop = BackupContext(progress: { progress in
                if progress.phase == .preflight && progress.cancellable { cancelled.withLock { $0 = true } }
            }, cancelled: { cancelled.withLock { $0 } })
            XCTAssertThrowsError(try stack.performBackup(.previewDuplicate("demo"), context: stop)) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .cancelled)
            }
            XCTAssertNotNil(try preview(stack).target)
            for index in 1...256 {
                try directory(legacy.appending(path: index == 1 ? "demo_copy" : "demo_copy\(index)"))
            }
            XCTAssertThrowsError(try stack.performBackup(.previewDuplicate("demo"))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .candidateLimit)
            }
            XCTAssertEqual(try stack.reviewBackupSite("demo").id, "demo")
        }
    }

    func testPHPCommentDoesNotHideConnection() throws {
        try withStaticSite { root, stack, _ in
            let file = root.appending(path: "index.php")
            try save("<?php // LOCALWEB_SITE_CONFIG\nmysqli_connect($host, $user, $pass);", to: file)
            XCTAssertTrue(stack.phpNeedsReview(file, schema: "lw_demo"))
        }
    }

    func testLiveImportRollbackKeepsForeignFilesAndCredential() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1" else {
            throw XCTSkip("Requires a private MariaDB fixture")
        }
        try withStaticSite { _, stack, original in
            let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                    sitePort: original.sitePort, healthPort: original.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try stack.createSite(id: "sample", kind: .php, database: true)
            let (_, first) = try duplicate(stack, id: "sample")
            let id = first.target.id
            let connection = siteConfig(id, layout: stack.layout)
            let state = stack.layout.state.appending(path: id + ".json")
            let account = stack.layout.account
            var abort = BackupContext()
            abort.beforeImportSwap = { throw CreationMismatch() }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(first.review), context: abort)) {
                XCTAssertTrue(($0 as? BackupFailure)?.cleanup.leftovers.isEmpty == true)
            }
            XCTAssertTrue(entryIsMissing(connection) && entryIsMissing(state) && entryIsMissing(first.destination))
            XCTAssertTrue(try decode(Accounts.self, from: account).sites[id] == nil)
            let (_, plan) = try duplicate(stack, id: "sample")
            XCTAssertEqual(plan.target.id, id)
            let replacement = String(repeating: "a", count: 64)
            var race = BackupContext()
            race.beforeImportSwap = {
                try Data(contentsOf: connection).write(to: connection, options: .atomic)
                try Data("other".utf8).write(to: state)
                var accounts = try decode(Accounts.self, from: account)
                accounts.sites[id] = replacement
                try encode(accounts, to: account)
                throw CreationMismatch()
            }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: race)) {
                let kept = ($0 as? BackupFailure)?.cleanup.leftovers.map(\.path.path) ?? []
                XCTAssertEqual(Set(kept), Set([connection.path, state.path, account.path]))
            }
            XCTAssertFalse(entryIsMissing(connection))
            XCTAssertEqual(try String(contentsOf: state, encoding: .utf8), "other")
            XCTAssertTrue(try decode(Accounts.self, from: account).sites[id] == replacement)
            XCTAssertTrue(entryIsMissing(plan.destination))
        }
    }
}

extension SiteDuplicationTests {
    func testTwoMacBackupImportAndDuplicateDatabase() throws {
        try withTwoMacs { a, b in
            try a.createSite(id: "demo", kind: .php, database: true)
            let settings = try a.settings()
            try save("source", to: settings.htdocs.appending(path: "demo/index.html"))
            try a.start(site: "demo")
            let database = Database(settings: settings, layout: a.layout)
            _ = try database.serverValue("CREATE TABLE lw_demo.marker (n INT) ENGINE=InnoDB")
            _ = try database.serverValue("INSERT INTO lw_demo.marker VALUES (17)")
            try a.stopAndSave()

            // Both test roots are on this Mac. Give A a distinct synthetic volume UUID.
            var row = try configurationObject(SiteRegistry(settings).registration(at: 0))
            var identity = try XCTUnwrap(row["folderIdentity"] as? [String: Any])
            identity["volumeUUID"] = UUID().uuidString
            row["folderIdentity"] = identity
            try JSONSerialization.data(withJSONObject: [row]).write(to: settings.sites)
            try syncShared(from: a, to: b)
            let remote = try b.settings()
            let original = try SiteRegistry(remote).registration(at: 0)
            try b.start(site: "demo")
            try b.stopAndSave()
            let review = try b.reviewBackupSite("demo")
            let folder = try XCTUnwrap(review.folder)
            XCTAssertEqual(review.site.folderIdentity?.relation(to: folder), .notComparable)
            XCTAssertFalse(review.site.ownsFolder(identity: folder))
            _ = try b.performBackup(.createVault)
            let file = b.home.deletingLastPathComponent().appending(path: "test.lws")
            guard case .captured(let receipt, _, _) = try b.performBackup(.create(review, output: file)),
                  case .generationVerified = try b.performBackup(.verifyGeneration(receipt)),
                  case .fileVerified(let verified) = try b.performBackup(.verifyFile(file)),
                  case .importPlanned(.ready(let plan)) = try b.performBackup(.planImport(verified,
                    .init(id: "imported", path: "imported", schema: "lw_imported"))),
                  case .imported(let imported, _) = try b.performBackup(.confirmImport(plan.review))
            else { return XCTFail("Expected a verified import") }
            let (_, copy) = try duplicate(b)
            guard case .imported(let copied, _) = try b.performBackup(.confirmImport(copy.review))
            else { return XCTFail("Expected a duplicate") }
            XCTAssertEqual(Set([review.creationId, imported.creationId, copied.creationId]).count, 3)
            let registry = try SiteRegistry(remote)
            XCTAssertEqual(try registry.registration(at: XCTUnwrap(registry.sites.firstIndex { $0.id == "demo" })), original)
            try b.withStoppedDatabase(remote) { db in
                for id in ["demo", imported.id, copied.id] {
                    XCTAssertEqual(try db.serverValue("SELECT n FROM lw_\(id).marker"), "17")
                    XCTAssertEqual(try String(contentsOf: remote.htdocs.appending(path: "\(id)/index.html"), encoding: .utf8), "source")
                }
            }
            XCTAssertThrowsError(try b.performBackup(.restore(review, receipt, confirmSharedFiles: true))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
            }
        }
    }

    func testSameVolumeReplacementBlocksCaptureAndDuplicate() throws {
        try withStaticSite { root, stack, settings in
            _ = try stack.performBackup(.createVault)
            let path = settings.htdocs.appending(path: "demo")
            try fs.moveItem(at: path, to: root.appending(path: "previous"))
            try directory(path)
            let review = try stack.reviewBackupSite("demo")
            XCTAssertEqual(try review.site.folderIdentity?.relation(to: FolderIdentity(path)), .replaced)
            XCTAssertFalse(review.site.ownsFolder(path))
            XCTAssertThrowsError(try stack.performBackup(.create(review))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
            }
            XCTAssertThrowsError(try stack.siteBackup(action: "create", site: "demo"))
            XCTAssertEqual(try preview(stack).refusals, [.sourceChanged])
            XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
        }
    }

    func testLegacySourceRemainsPinnedUntilPublication() throws {
        try withStaticSite { root, stack, settings in
            var site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            site.folderIdentity = try JSONDecoder().decode(FolderIdentity.self, from:
                Data(#"{"inode":123,"device":12,"birthSeconds":1,"birthNanoseconds":2}"#.utf8))
            try encode([site], to: settings.sites)
            let original = try SiteRegistry(settings).registration(at: 0)
            _ = try stack.performBackup(.createVault)
            let review = try stack.reviewBackupSite("demo")
            let request = try preview(stack)
            XCTAssertTrue(request.refusals.isEmpty)
            let path = settings.htdocs.appending(path: "demo")
            let previous = root.appending(path: "previous")
            let context = BackupContext(progress: { progress in
                guard progress.phase == .publishing, entryIsMissing(previous) else { return }
                do {
                    try fs.moveItem(at: path, to: previous)
                    try fs.copyItem(at: previous, to: path)
                } catch { XCTFail("Cannot replace fixture") }
            })
            XCTAssertThrowsError(try stack.performBackup(.create(review), context: context)) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
                XCTAssertNil(($0 as? BackupFailure)?.committed.captured)
            }
            XCTAssertFalse(entryIsMissing(previous))
            XCTAssertThrowsError(try stack.performBackup(.create(review))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .identityChanged)
            }
            XCTAssertThrowsError(try stack.performBackup(.duplicate(request))) {
                XCTAssertEqual(($0 as? BackupFailure)?.kind, .reviewChanged)
            }
            XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
            let fresh = try stack.reviewBackupSite("demo")
            _ = try stack.performBackup(.create(fresh))
            let (_, plan) = try duplicate(stack)
            _ = try stack.performBackup(.confirmImport(plan.review))
            XCTAssertEqual(try SiteRegistry(settings).registration(at: 0), original)
            XCTAssertFalse(site.ownsFolder(path))
        }
    }
}
