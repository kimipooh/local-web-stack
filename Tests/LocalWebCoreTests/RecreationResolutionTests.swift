import Darwin
import Foundation
import XCTest
import os
@testable import LocalWebCore

#if DEBUG
final class RecreationResolutionTests: XCTestCase {
    private struct Fixture {
        let stack: LocalStack
        let store: GenerationStore
        let old: Site
        let peer: Site
        let head: Generation
        var settings: Settings { store.settings }
        var layout: Layout { stack.layout }
        var fresh: LocalStack { LocalStack(home: layout.root) }
        var db: Database { Database(settings: settings, layout: layout) }
        var manifest: URL { store.folder.appending(path: "\(head.id).json") }
        var dump: URL { store.archive(head.id) }

        func review() throws -> RecreationReview {
            let value = try stack.reviewRecreation(id: "demo")
            XCTAssertTrue(value.optionA.eligible, "\(value.optionA.reasons)")
            return value
        }

        func status() throws -> UnresolvedResolution {
            let pending = try fresh.unresolvedResolutions()
            XCTAssertEqual(pending.count, 1)
            let value = try XCTUnwrap(pending.first)
            XCTAssertEqual(try fresh.unresolvedResolutions().first?.record, value.record)
            try requirePrivateFile(value.record.file(layout), mode: 0o600, type: S_IFREG)
            return value
        }

        func verifyOld() throws {
            let state = try store.state()
            XCTAssertEqual(state.creationId, old.creationId)
            let oldRow = try stack.withStoppedDatabase(settings) { try $0.serverValue("SELECT v FROM lw_demo.marker") }
            XCTAssertTrue(oldRow == "old-row")
            XCTAssertTrue(try review().confirmed)
        }

        func verifyStarted() throws {
            XCTAssertTrue(try stack.unresolvedResolutions().isEmpty)
            XCTAssertTrue(try stack.publicationState().sites.contains("demo"))
            let state = try store.state()
            XCTAssertEqual(state.creationId, store.site.creationId)
            XCTAssertEqual(state.generation, head.id)
            XCTAssertTrue(state.unsaved)
            let database = try XCTUnwrap(store.site.database)
            XCTAssertTrue(try db.serverValue("SELECT v FROM \(database).marker") == "new-row")
            XCTAssertTrue(try db.serverValue("SELECT v FROM lw_peer.marker") == "peer-row")
            if database != "lw_demo" { try db.requireUnusedSchema("lw_demo") }
        }
    }

    // B holds the former registration. Move the synthetic history to the
    // deleted area and let A register the replacement through its normal API.
    private func withFixture(differentSchema: Bool = false, _ body: (Fixture) throws -> Void) throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] != nil,
              let brew = Discovery.brewPrefix(),
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Requires isolated MariaDB, Apache and PHP-FPM") }
        let root = try makeServiceTestDirectory()
        let shared = root.appending(path: "s")
        let a = LocalStack(home: root.appending(path: "a"))
        let b = LocalStack(home: root.appending(path: "b"))
        defer {
            do {
                _ = try b.stop()
                _ = try a.stop()
                try removeIfPresent(root)
            } catch { XCTFail("Fixture cleanup failed") }
        }
        try b.initialize(sharedRoot: shared)
        try a.initialize(sharedRoot: shared)
        try b.setPorts(site: 38509, health: 38510)
        try a.setPorts(site: 38511, health: 38512)
        let settings = try b.settings()
        try b.createSite(id: "demo", kind: .php, database: true)
        try b.createSite(id: "peer", kind: .php, database: true)
        let registry = try SiteRegistry(settings)
        let old = try XCTUnwrap(registry.sites.first { $0.id == "demo" })
        let peer = try XCTUnwrap(registry.sites.first { $0.id == "peer" })
        let db = Database(settings: settings, layout: b.layout)
        var started: [String] = []
        try b.startDatabase(db, started: &started, purpose: .saveExisting)
        for (schema, value) in [("lw_demo", "old-row"), ("lw_peer", "peer-row")] {
            _ = try db.serverValue("CREATE TABLE \(schema).marker (v varchar(24)) ENGINE=InnoDB")
            _ = try db.serverValue("INSERT INTO \(schema).marker VALUES ('\(value)')")
        }
        _ = try b.save()
        let deleted = shared.appending(path: "deleted-site-generations")
        try directory(deleted)
        try fs.moveItem(at: settings.dumps.appending(path: "demo"), to: deleted.appending(path: "demo-\(UUID())"))
        try encode([peer], to: settings.sites)
        let schema = differentSchema ? "lw_next" : "lw_demo"
        try a.addSite(id: "demo", path: "demo", kind: .php, php: nil, database: true, databaseName: schema)
        try a.start(site: "demo")
        let source = try Database(settings: a.settings(), layout: a.layout)
        _ = try source.serverValue("CREATE TABLE \(schema).marker (v varchar(24)) ENGINE=InnoDB")
        _ = try source.serverValue("INSERT INTO \(schema).marker VALUES ('new-row')")
        _ = try a.stopAndSave()
        let new = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "demo" })
        let store = GenerationStore(site: new, settings: settings, layout: b.layout)
        let head = try store.verified(XCTUnwrap(store.scan().heads.first))
        XCTAssertNotEqual(old.creationId, new.creationId)
        try body(Fixture(stack: b, store: store, old: old, peer: peer, head: head))
    }

    private func inventory(_ roots: [URL]) throws -> [String: String] {
        var result: [String: String] = [:]
        func visit(_ url: URL) throws {
            let flags = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard flags.isSymbolicLink != true else { throw CreationMismatch() }
            if flags.isDirectory == true {
                result[url.path] = "directory"
                for child in try fs.contentsOfDirectory(atPath: url.path) {
                    try visit(url.appending(path: child))
                }
            } else { result[url.path] = try fileDigest(url).sha256 }
        }
        for root in roots { try visit(root) }
        return result
    }

    private func failure(_ body: () throws -> ResolutionResult, line: UInt = #line) throws -> ResolutionFailure {
        do {
            _ = try body()
            XCTFail("Expected a resolution failure", line: line)
            throw CreationMismatch()
        } catch let error as ResolutionFailure { return error }
    }

    private func happy(_ choice: ResolutionChoice) throws {
        try withFixture(differentSchema: choice == .deleteAndUseNew) { f in
            let other = f.layout.backups.appending(path: "detached-peer-\(UUID())")
            try directory(other, privateAccess: true)
            try save("-- Dump completed\n", to: other.appending(path: "database.sql"))
            let saved = [f.settings.sharedRoot, f.layout.data.appending(path: "lw_peer"),
                         f.layout.state.appending(path: "peer.json"), siteConfig("peer", layout: f.layout), other]
            let before = try inventory(saved)
            let cancelRoots = [f.layout.state, f.layout.config, f.layout.backups, f.layout.staging, f.settings.sharedRoot]
            let cancel = try inventory(cancelRoots)
            let declined = try f.review()
            declined.token?.discard()
            XCTAssertEqual(try inventory(cancelRoots), cancel)
            let review = try f.review()
            XCTAssertTrue(review.optionB.eligible)
            let oldPassword = try decode(Accounts.self, from: f.layout.account).sites["demo"]
            let phases = OSAllocatedUnfairLock(initialState: [ResolutionProgress]())
            let removed = OSAllocatedUnfairLock(initialState: false)
            var stack = f.stack
            let layout = f.layout
            let settings = f.settings
            stack.deletionCheckpoint = { name in
                if name == "after-account" {
                    try Database(settings: settings, layout: layout).requireUnusedSchema("lw_demo")
                    removed.withLock { $0 = true }
                }
            }
            let context = ResolutionContext { phase in phases.withLock { $0.append(phase) } }
            let result = try stack.resolveRecreation(review: review, choice: choice, context: context)
            XCTAssertEqual(phases.withLock { $0 }, ResolutionProgress.allCases)
            XCTAssertTrue(removed.withLock { $0 })
            XCTAssertTrue(result.started && result.newDBRestored)
            try f.verifyStarted()
            XCTAssertTrue(try decode(Accounts.self, from: f.layout.account).sites["demo"] != oldPassword)
            XCTAssertEqual(try inventory(saved), before)
            XCTAssertEqual(try f.store.scan().heads, [f.head.id])
            let archives = try stack.listLocalArchives().filter { $0.siteID == "demo" }
            if choice == .archiveAndUseNew {
                let entry = try XCTUnwrap(archives.first)
                XCTAssertEqual(archives.count, 1)
                XCTAssertEqual(entry.purpose, .recreationResolution)
                XCTAssertEqual(entry.operationID, result.operationID)
                XCTAssertEqual(entry.integrity, .verified)
                XCTAssertNil(entry.protection)
                let metadata = try decodeUniqueRecord(LocalArchiveManifest.self, from: entry.location.appending(path: "archive.json"))
                XCTAssertTrue(metadata.sealed)
                XCTAssertEqual(metadata.creationId, f.old.creationId)
                let sql = try XCTUnwrap(result.archiveSQL)
                XCTAssertTrue(try String(contentsOf: sql, encoding: .utf8).contains("old-row"))
            } else {
                XCTAssertNil(result.archiveSQL)
                XCTAssertTrue(archives.isEmpty)
                XCTAssertFalse(try fs.contentsOfDirectory(atPath: f.layout.backups.path).contains {
                    $0.hasPrefix("detached-demo-") || $0.hasPrefix(".retiring-")
                })
            }
            XCTAssertEqual(try failure { try stack.resolveRecreation(review: review, choice: choice) }.kind, .reviewChanged)
        }
    }

    func testArchiveAndCancel() throws { try happy(.archiveAndUseNew) }
    func testDeleteAndCancel() throws { try happy(.deleteAndUseNew) }

    func testPassiveRefreshPreservesOldGrantAndFiles() throws {
        try withFixture { f in
            let stack = f.stack
            try stack.start(site: "peer")
            let grant = ["lw_demo": "demo:" + (try XCTUnwrap(f.old.creationId)).uuidString,
                         "lw_peer": "peer:" + (try XCTUnwrap(f.peer.creationId)).uuidString]
            try writePrivateFile(JSONEncoder().encode(grant), to: stack.databaseGrantScopeFile)
            let principal = DatabaseAdminAccount.principal
            XCTAssertTrue(try f.db.databaseAdminQuery("""
                CREATE USER IF NOT EXISTS \(principal) ACCOUNT LOCK;
                GRANT SELECT ON `lw\\_demo`.* TO \(principal);
                GRANT SELECT ON `lw\\_peer`.* TO \(principal);
                """).ok)
            let query = "SELECT COUNT(*) FROM mysql.db WHERE User='_lws_db_admin' AND Host='localhost';"
            let prior = try f.db.databaseAdminQuery(query)
            XCTAssertTrue(prior.ok)
            XCTAssertEqual(prior.text.trimmingCharacters(in: .whitespacesAndNewlines), "2")
            let roots = [f.layout.state, f.layout.config, f.layout.staging, f.layout.backups, stack.publicationFile,
                         stack.databaseGrantScopeFile, f.settings.sites]
            let files = try inventory(roots)
            func runChanged() throws -> Date? {
                try fs.attributesOfItem(atPath: f.layout.run.path)[.modificationDate] as? Date
            }
            let run = try runChanged()
            _ = try stack.dashboard()
            _ = stack.stopSavesDatabase(retrying: [])
            let finished = DispatchSemaphore(value: 0)
            Task.detached {
                defer { finished.signal() }
                do { _ = try await stack.status() } catch { XCTFail("Passive status failed") }
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
            XCTAssertEqual(try inventory(roots), files)
            XCTAssertEqual(try runChanged(), run)
            _ = try stack.observeDatabaseAdmin()
            XCTAssertEqual(try f.db.databaseAdminQuery(query).text, prior.text)
            _ = try stack.databaseAdminStatus()
            let remaining = try f.db.databaseAdminQuery("""
                SELECT COUNT(*), SUM('lw_demo' LIKE Db), SUM('lw_peer' LIKE Db)
                FROM mysql.db WHERE User='_lws_db_admin' AND Host='localhost';
                """)
            XCTAssertTrue(remaining.ok)
            XCTAssertEqual(remaining.text.trimmingCharacters(in: .newlines), "1\t0\t1")
        }
    }

    func testDestinationGrantRefusesDifferentSchemaBeforeDrop() throws {
        try withFixture(differentSchema: true) { f in
            try f.stack.start(site: "peer")
            let review = try f.review()
            let principal = DatabaseAdminAccount.principal
            XCTAssertTrue(try f.db.databaseAdminQuery("""
                CREATE USER IF NOT EXISTS \(principal) ACCOUNT LOCK;
                GRANT SELECT ON `lw\\_next`.* TO \(principal);
                """).ok)
            try f.db.requireUnusedSchema("lw_next")
            let blocked = try f.stack.reviewRecreation(id: "demo")
            XCTAssertTrue(blocked.optionA.reasons.contains(.sharedDatabase))
            let error = try failure { try f.stack.resolveRecreation(review: review, choice: .deleteAndUseNew) }
            XCTAssertEqual(error.blocker, .sharedDatabase)
            XCTAssertEqual(try f.db.serverValue("SELECT v FROM lw_demo.marker"), "old-row")
            XCTAssertEqual(try f.db.serverValue("SELECT v FROM lw_peer.marker"), "peer-row")
            XCTAssertTrue(try f.stack.unresolvedResolutions().isEmpty)
            XCTAssertTrue(try f.db.databaseAdminQuery("""
                REVOKE ALL PRIVILEGES ON `lw\\_next`.* FROM \(principal);
                GRANT SELECT ON `lw\\_n%`.* TO \(principal);
                """).ok)
            XCTAssertThrowsError(try f.db.requireResolutionDestination("lw_next")) {
                XCTAssertEqual($0 as? StartBlocker, .sharedDatabase)
            }
            try f.db.requireResolutionDestination("lw_other")
        }
    }

    func testLateWritePreventsArchiveAndRecreationDrop() throws {
        for standalone in [true, false] {
            try withFixture { f in
                var stack = f.stack
                let db = f.db
                stack.backupCheckpoint = { point in
                    if point == "archiveBeforeSeal" {
                        do { _ = try db.serverValue("UPDATE lw_demo.marker SET v='late'") }
                        catch { XCTFail("Could not update archive fixture") }
                    }
                }
                if standalone {
                    XCTAssertThrowsError(try stack.archiveLocalData(id: "demo", confirmedPlan: stack.localArchivePlan(id: "demo")))
                } else {
                    let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
                    XCTAssertEqual(error.kind, .reviewChanged)
                    XCTAssertEqual(error.oldDBPresent, true)
                    XCTAssertEqual(error.nextAction, .closeRecord)
                }
                XCTAssertEqual(try stack.withStoppedDatabase(f.settings) { try $0.serverValue("SELECT v FROM lw_demo.marker") }, "late")
            }
        }
    }

    func testSameSchemaTableGrantRefusesBeforeDrop() throws {
        try withFixture { f in
            try f.stack.start(site: "peer")
            let db = f.db
            XCTAssertTrue(try db.databaseAdminQuery("GRANT SELECT ON lw_demo.marker TO 'lw_demo'@'localhost';").ok)
            let review = try f.review()
            var stack = f.stack
            stack.deletionCheckpoint = { point in
                if point == "before-database" {
                    XCTAssertTrue(try db.databaseAdminQuery("GRANT SELECT ON lw_demo.marker TO 'lw_peer'@'localhost';").ok)
                }
            }
            let error = try failure { try stack.resolveRecreation(review: review, choice: .deleteAndUseNew) }
            XCTAssertEqual(error.blocker, .sharedDatabase)
            XCTAssertEqual(error.oldDBPresent, true)
            XCTAssertEqual(error.nextAction, .closeRecord)
            XCTAssertEqual(try db.serverValue("SELECT v FROM lw_demo.marker"), "old-row")
            XCTAssertEqual(try db.serverValue("SELECT v FROM lw_peer.marker"), "peer-row")
            try db.requireRestoredConnection(f.old)
            _ = try f.fresh.continueResolution(f.status(), action: .closeRecord)
            let blocked = try stack.reviewRecreation(id: "demo")
            XCTAssertTrue(blocked.optionA.reasons.contains(.sharedDatabase))
            XCTAssertTrue(blocked.optionB.reasons.contains(.sharedDatabase))
        }
    }

    func testPostDropGrantRetainsBlockerWithoutCompensation() throws {
        try withFixture { f in
            try f.stack.start(site: "peer")
            let db = f.db
            var stack = f.stack
            stack.deletionCheckpoint = { point in
                if point == "after-database" {
                    XCTAssertTrue(try db.databaseAdminQuery("GRANT SELECT ON `lw\\_demo`.* TO 'lw_peer'@'localhost';").ok)
                }
            }
            let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            XCTAssertEqual(error.blocker, .sharedDatabase)
            XCTAssertEqual(error.phase, .detaching)
            XCTAssertEqual(error.oldDBPresent, false)
            XCTAssertEqual(error.sqlVerified, true)
            XCTAssertFalse(error.newDBRestored)
            try db.requireUnusedSchema("lw_demo")
            XCTAssertEqual(try db.serverValue("SELECT v FROM lw_peer.marker"), "peer-row")
        }
    }

    func testLockedMonitorCannotPassPassiveStatus() throws {
        try withFixture { f in
            try f.stack.start(site: "peer")
            XCTAssertTrue(f.db.observedPing())
            XCTAssertTrue(try f.db.databaseAdminQuery("ALTER USER 'lw_monitor'@'localhost' ACCOUNT LOCK;").ok)
            defer { _ = try? f.db.databaseAdminQuery("ALTER USER 'lw_monitor'@'localhost' ACCOUNT UNLOCK;") }
            XCTAssertFalse(try f.db.checkedPing())
            XCTAssertEqual(try f.db.serverValue("SELECT v FROM lw_peer.marker"), "peer-row")
            let before = try fs.attributesOfItem(atPath: f.layout.run.path)[.modificationDate] as? Date
            let status = f.stack.serviceStatus("mariadb", f.settings, busy: false)
            XCTAssertFalse(status.responding)
            XCTAssertNotEqual(status.state, .running)
            XCTAssertEqual(try fs.attributesOfItem(atPath: f.layout.run.path)[.modificationDate] as? Date, before)
        }
    }

    func testCredentialBoundariesAndPeerRepublication() throws {
        try withFixture { f in
            try f.stack.start(site: "peer")
            let review = try f.review()
            for point in [ResolutionFault.credentialIntent, .accountFile, .sqlAccount, .connectionFile, .beforeExchange, .apache] {
                var interrupted = f.fresh
                interrupted.resolutionFault = { if $0 == point { throw ResolutionInterruption() } }
                let error = try failure {
                    if point == .credentialIntent {
                        return try interrupted.resolveRecreation(review: review, choice: .archiveAndUseNew)
                    }
                    let current = try f.status()
                    return try interrupted.continueResolution(current, action: current.nextAction)
                }
                XCTAssertEqual(error.peersRepublished, true, "\(point)")
                XCTAssertEqual(try f.stack.publicationState().sites, ["peer"])
                XCTAssertTrue(f.stack.healthy("apache", f.settings))
                XCTAssertEqual(try f.db.serverValue("SELECT v FROM lw_peer.marker"), "peer-row")
                XCTAssertNotNil(try f.status().record.preparedConnectionHash)
                if point == .accountFile {
                    var accounts = try decode(Accounts.self, from: f.layout.account)
                    let saved = accounts
                    accounts.sites["demo"] = randomSecret()
                    try writePrivateFile(JSONEncoder().encode(accounts), to: f.layout.account)
                    XCTAssertThrowsError(try f.fresh.continueResolution(f.status(), action: .restoreAndStart))
                    XCTAssertTrue(try decode(Accounts.self, from: f.layout.account).sites["demo"] == accounts.sites["demo"])
                    try writePrivateFile(JSONEncoder().encode(saved), to: f.layout.account)
                }
            }
            _ = try f.fresh.continueResolution(f.status(), action: .start)
            try f.verifyStarted()
        }
    }

    func testInvalidSQLRepublishesOnlyPreviouslyRunningPeer() throws {
        try withFixture { f in
            try f.stack.start(site: "peer")
            let gzip = URL(fileURLWithPath: "/usr/bin/gzip")
            try fs.removeItem(at: f.dump)
            XCTAssertTrue(command(gzip, ["-c"], input: "INVALID SQL;\n-- Dump completed\n", outputFile: f.dump).ok)
            let digest = try fileDigest(f.dump)
            var manifest = try configurationObject(at: f.manifest)
            manifest["sha256"] = digest.sha256
            manifest["size"] = digest.size
            try JSONSerialization.data(withJSONObject: manifest).write(to: f.manifest)
            let error = try failure { try f.stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            XCTAssertEqual(error.kind, .restore)
            XCTAssertEqual(error.peersRepublished, true)
            XCTAssertEqual(try f.stack.publicationState().sites, ["peer"])
            XCTAssertTrue(f.stack.healthy("apache", f.settings))
            XCTAssertEqual(error.sqlVerified, true)
        }
    }

    func testRegistryReconfirmationExcludesForeignRestoreAndTargetChanges() throws {
        try withFixture { f in
            var interrupted = f.stack
            interrupted.resolutionCheckpoint = { if $0 == .detached && $1 == .after { throw ResolutionInterruption() } }
            _ = try failure { try interrupted.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            let first = try f.status()
            let before = try Data(contentsOf: f.settings.sites)
            let candidate = f.layout.backups.appending(path: "restore-\(UUID())")
            try directory(candidate, privateAccess: true)
            let tx = RestoreTransaction(site: "peer", candidate: candidate.lastPathComponent,
                                        originalInode: try f.stack.inode(f.layout.data), candidateInode: try f.stack.inode(candidate),
                                        state: GenerationState(creationId: f.peer.creationId, database: f.peer.database))
            try encode(tx, to: f.stack.restoreFile)
            XCTAssertEqual(try f.status().nextAction, .inspect)
            XCTAssertThrowsError(try f.fresh.continueResolution(first, action: .restoreAndStart))
            XCTAssertFalse(entryIsMissing(f.stack.restoreFile) || entryIsMissing(candidate))
            try fs.removeItem(at: f.stack.restoreFile)
            try fs.removeItem(at: candidate)
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: before) as? [[String: Any]])
            let target = try XCTUnwrap(rows.firstIndex { $0["id"] as? String == "demo" })
            rows[target]["extensionField"] = true
            try JSONSerialization.data(withJSONObject: rows).write(to: f.settings.sites)
            XCTAssertEqual(try f.status().nextAction, .inspect)
            try (before + Data([10])).write(to: f.settings.sites)
            let whitespace = try f.status()
            XCTAssertTrue(whitespace.registrationChanged)
            XCTAssertThrowsError(try f.fresh.continueResolution(first, action: .restoreAndStart))
            try directory(f.settings.htdocs.appending(path: "extra"))
            try f.stack.addSite(id: "extra", path: "extra", kind: .staticSite, php: nil, database: false)
            XCTAssertThrowsError(try f.fresh.continueResolution(whitespace, action: .restoreAndStart))
            let changed = try f.status()
            XCTAssertTrue(changed.registrationChanged)
            _ = try f.fresh.continueResolution(changed, action: .restoreAndStart)
            try f.verifyStarted()
        }
    }

    func testArchiveManifestCannotReauthorizeChangedMember() throws {
        try withFixture { f in
            var interrupted = f.stack
            let stack = f.stack
            interrupted.resolutionFault = { point in
                guard point == .beforeExchange else { return }
                let record = try XCTUnwrap(stack.resolutionRecords().first)
                let folder = stack.layout.backups.appending(path: record.archiveName)
                let file = folder.appending(path: "archive.json")
                let state = folder.appending(path: "demo.json")
                let bytes = try Data(contentsOf: state) + Data([10])
                try writePrivateFile(bytes, to: state)
                var manifest = try configurationObject(at: file)
                var members = try XCTUnwrap(manifest["members"] as? [[String: Any]])
                let index = try XCTUnwrap(members.firstIndex { $0["name"] as? String == "demo.json" })
                members[index]["sha256"] = SiteBackupArchive.digest(bytes)
                members[index]["bytes"] = bytes.count
                manifest["members"] = members
                try writePrivateFile(JSONSerialization.data(withJSONObject: manifest), to: file)
            }
            let result = try failure { try interrupted.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            XCTAssertFalse(result.newDBRestored)
            XCTAssertTrue(entryIsMissing(f.store.stateFile))
            XCTAssertThrowsError(try f.fresh.continueResolution(f.status(), action: .restoreAndStart))
            XCTAssertTrue(entryIsMissing(f.store.stateFile))
        }
    }

    func testInterruptedCopyCanBeInspectedAndDeletedOnlyIfComplete() throws {
        for checkpoint in ["archiveRetired", "archiveMemberRemoved"] {
            try withFixture { f in
                var interrupted = f.stack
                let backups = f.layout.backups
                interrupted.backupCheckpoint = { point in
                    guard point == checkpoint, let leaf = try? fs.contentsOfDirectory(atPath: backups.path)
                        .first(where: { $0.hasPrefix(".retiring-") }) else { return }
                    try? save("stop", to: backups.appending(path: leaf + "/unexpected"))
                }
                let error = try failure { try interrupted.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
                XCTAssertEqual(error.kind, .removeCopy)
                let folder = try XCTUnwrap(error.archiveSQL).deletingLastPathComponent()
                let unexpected = folder.appending(path: "unexpected")
                try fs.removeItem(at: unexpected)
                if checkpoint == "archiveRetired" { try directory(unexpected) }
                else { try fs.createSymbolicLink(at: unexpected, withDestinationURL: f.layout.state) }
                let unsafe = try f.status()
                XCTAssertEqual(unsafe.nextAction, .inspect)
                XCTAssertThrowsError(try f.fresh.continueResolution(unsafe, action: .keepCopyAndClose))
                XCTAssertEqual(try f.status().record, unsafe.record)
                XCTAssertFalse(entryIsMissing(unexpected))
                try fs.removeItem(at: unexpected)
                _ = try f.fresh.continueResolution(f.status(), action: .keepCopyAndClose)
                let copy = try XCTUnwrap(f.fresh.listLocalArchives().first)
                XCTAssertEqual(copy.kind, .interruptedRemoval)
                XCTAssertEqual(copy.location.path, folder.path)
                let checked = try f.fresh.inspectLocalArchive(copy)
                XCTAssertTrue(checked.members.contains { $0.name == "database.sql" })
                if checkpoint == "archiveRetired" {
                    XCTAssertEqual(copy.integrity, .verified)
                    guard case .deleted = f.fresh.deleteLocalArchive(copy, confirmed: true) else { return XCTFail() }
                    XCTAssertTrue(entryIsMissing(folder))
                } else {
                    XCTAssertEqual(copy.integrity, .mismatch)
                    guard case .stopped = f.fresh.deleteLocalArchive(copy, confirmed: true) else { return XCTFail() }
                }
            }
        }
    }

    func testPreflightAndChangedReview() throws {
        try withFixture { f in
            let before = try inventory([f.layout.backups, f.layout.state, f.layout.config, f.settings.sharedRoot])
            let registration = try Data(contentsOf: f.settings.sites)
            let manifest = try Data(contentsOf: f.manifest)
            let dump = try Data(contentsOf: f.dump)
            let base = try f.review()
            var registry = try XCTUnwrap(JSONSerialization.jsonObject(with: registration) as? [[String: Any]])
            let index = try XCTUnwrap(registry.firstIndex { $0["id"] as? String == "demo" })
            registry[index]["extensionField"] = "changed"
            try JSONSerialization.data(withJSONObject: registry).write(to: f.settings.sites)
            XCTAssertEqual(try failure { try f.stack.resolveRecreation(review: base, choice: .archiveAndUseNew) }.kind, .reviewChanged)
            try registration.write(to: f.settings.sites)
            for (file, bytes, replacement) in [(f.manifest, manifest, manifest + Data([10])), (f.manifest, manifest, nil),
                                              (f.dump, dump, nil), (f.dump, dump, Data([42]))] {
                let review = try f.review()
                if let replacement { try replacement.write(to: file) } else { try fs.removeItem(at: file) }
                let error = try failure { try f.stack.resolveRecreation(review: review, choice: .archiveAndUseNew) }
                XCTAssertEqual(error.kind, .reviewChanged)
                XCTAssertNil(error.oldDBPresent)
                XCTAssertNil(error.archiveSQL)
                XCTAssertNil(error.sqlVerified)
                try bytes.write(to: file)
            }
            // Correct size and digest but not a gzip stream. This must pass
            // review and fail only in the full preflight.
            var fields = try configurationObject(manifest)
            let bad = Data("invalid compressed input".utf8)
            fields["size"] = bad.count
            fields["sha256"] = SiteBackupArchive.digest(bad)
            try bad.write(to: f.dump)
            try JSONSerialization.data(withJSONObject: fields).write(to: f.manifest)
            let invalid = try f.review()
            XCTAssertEqual(try failure { try f.stack.resolveRecreation(review: invalid, choice: .archiveAndUseNew) }.kind, .invalidHead)
            try dump.write(to: f.dump)
            try manifest.write(to: f.manifest)
            var full = f.stack
            full.resolutionFreeSpace = { 0 }
            XCTAssertEqual(try failure { try full.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }.kind, .insufficientSpace)
            let clean = try f.review()
            XCTAssertEqual(chmod(f.layout.backups.path, 0o500), 0)
            defer { chmod(f.layout.backups.path, 0o700) }
            XCTAssertEqual(try failure { try f.stack.resolveRecreation(review: clean, choice: .archiveAndUseNew) }.kind, .permissions)
            XCTAssertEqual(chmod(f.layout.backups.path, 0o700), 0)
            XCTAssertEqual(try inventory([f.layout.backups, f.layout.state, f.layout.config, f.settings.sharedRoot]), before)
            try f.verifyOld()
        }
    }

    func testDeleteRefusesUnsavedAndPendingButArchiveKeepsBoth() throws {
        try withFixture { f in
            var state = try f.store.state()
            state.unsaved = true
            try encode(state, to: f.store.stateFile)
            var review = try f.review()
            XCTAssertEqual(review.optionB.reasons, [.unsaved])
            XCTAssertEqual(try failure { try f.stack.resolveRecreation(review: review, choice: .deleteAndUseNew) }.kind, .ineligible)
            let id = UUID().uuidString.lowercased()
            let oldDump = try XCTUnwrap(try fs.contentsOfDirectory(at: f.settings.sharedRoot.appending(path: "deleted-site-generations"),
                                                                   includingPropertiesForKeys: nil).first)
                .appending(path: "\(try XCTUnwrap(state.generation)).sql.gz")
            let pending = f.store.staged(id)
            try fs.copyItem(at: oldDump, to: pending)
            let digest = try fileDigest(pending)
            state.unsaved = false
            state.pending = Generation(site: "demo", database: "lw_demo", id: id, parent: state.generation, sha256: digest.sha256,
                                       size: digest.size, createdAt: Date(), host: "fixture", product: "MariaDB",
                                       version: "11.8", appVersion: LocalStack.version, complete: true, creationId: f.old.creationId)
            try encode(state, to: f.store.stateFile)
            review = try f.review()
            XCTAssertEqual(review.optionB.reasons, [.pendingDump])
            XCTAssertEqual(try failure { try f.stack.resolveRecreation(review: review, choice: .deleteAndUseNew) }.kind, .ineligible)
            XCTAssertTrue(try f.stack.unresolvedResolutions().isEmpty)
            state.unsaved = true
            try encode(state, to: f.store.stateFile)
            let shared = try inventory([f.settings.sharedRoot])
            var interrupted = f.stack
            interrupted.resolutionCheckpoint = { if $0 == .detached && $1 == .after { throw ResolutionInterruption() } }
            _ = try failure { try interrupted.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            let status = try f.status()
            XCTAssertEqual(status.record.pendingName, pending.lastPathComponent)
            XCTAssertEqual(status.record.pendingHash, digest.sha256)
            XCTAssertTrue(entryIsMissing(pending))
            try fs.copyItem(at: oldDump, to: pending)
            XCTAssertThrowsError(try f.fresh.continueResolution(status, action: .restoreAndStart))
            XCTAssertEqual(try fileDigest(pending).sha256, digest.sha256)
            try fs.removeItem(at: pending)
            _ = try f.fresh.continueResolution(f.status(), action: .restoreAndStart)
            let archive = try XCTUnwrap(f.stack.listLocalArchives().first)
            XCTAssertEqual(archive.unsaved, true)
            XCTAssertEqual(archive.pending, true)
            XCTAssertEqual(try fileDigest(archive.location.appending(path: pending.lastPathComponent)).sha256, digest.sha256)
            XCTAssertTrue(entryIsMissing(pending))
            XCTAssertEqual(try inventory([f.settings.sharedRoot]), shared)
            try f.verifyStarted()
        }
    }

    func testArchiveFailuresAndLastDropChecks() throws {
        try withFixture { f in
            let root = f.layout.backups
            let sites = f.settings.sites
            let registration = try Data(contentsOf: sites)
            let manifest = f.manifest
            let original = try Data(contentsOf: manifest)
            let next = UUID().uuidString
            let additional = f.store.folder.appending(path: "\(next).json")
            let compressed = f.store.archive(next)
            let dump = try Data(contentsOf: f.dump)
            var fields = try configurationObject(original)
            fields["parent"] = f.head.id
            fields["id"] = next
            let extra = try JSONSerialization.data(withJSONObject: fields)
            for kind in ["dump", "seal", "space", "registration", "sameID", "head"] {
                var stack = f.stack
                let review = try f.review()
                let calls = OSAllocatedUnfairLock(initialState: 0)
                stack.resolutionFreeSpace = {
                    calls.withLock { $0 += 1; return kind == "space" && $0 > 1 ? 0 : UInt64.max }
                }
                stack.resolutionFault = { if $0 == .dump && kind == "dump" { throw POSIXError(.EIO) } }
                stack.backupCheckpoint = { point in
                    if kind == "seal" && point == "archiveBeforeSeal" {
                        let folders = try? fs.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        for dir in folders ?? [] where dir.lastPathComponent.hasPrefix("detached-") {
                            let record = dir.appending(path: "archive.json")
                            if (try? fileDigest(record).size) == 0 {
                                try? save("-- Dump completed\n", to: dir.appending(path: "database.sql"))
                            }
                        }
                    }
                }
                stack.deletionCheckpoint = { point in
                    if point == "before-database" {
                        switch kind {
                        case "registration": try (registration + Data([10])).write(to: sites)
                        case "sameID": try (original + Data([10])).write(to: manifest)
                        case "head":
                            try dump.write(to: compressed)
                            try extra.write(to: additional)
                        default: break
                        }
                    }
                }
                let error = try failure { try stack.resolveRecreation(review: review, choice: .archiveAndUseNew) }
                let expected: ResolutionFailureKind = switch kind {
                case "dump": .archive
                case "seal": .verification
                case "space": .insufficientSpace
                default: .reviewChanged
                }
                XCTAssertEqual(error.kind, expected, kind)
                XCTAssertEqual(error.oldDBPresent, true, kind)
                XCTAssertFalse(error.newDBRestored)
                XCTAssertEqual(error.nextAction, .closeRecord)
                if kind == "dump" {
                    XCTAssertNil(error.archiveSQL)
                    XCTAssertNil(error.sqlVerified)
                } else {
                    XCTAssertNotNil(error.archiveSQL)
                    XCTAssertEqual(error.sqlVerified, kind != "seal")
                }
                let status = try f.status()
                XCTAssertEqual(status.record.failure, expected)
                XCTAssertEqual(status.record.failedPhase, error.phase)
                try registration.write(to: sites)
                try original.write(to: manifest)
                try removeIfPresent(additional)
                try removeIfPresent(compressed)
                _ = try f.fresh.continueResolution(status, action: .closeRecord)
                try f.verifyOld()
            }
        }
    }

    private func interruptWithOwnerGrant(_ f: Fixture, dropped: Bool) throws -> UnresolvedResolution {
        let before = try f.stack.withBackupDatabase(f.old, settings: f.settings) { database in
            let db = try XCTUnwrap(database)
            XCTAssertTrue(try db.databaseAdminQuery("GRANT SELECT ON lw_demo.marker TO 'lw_demo'@'localhost';").ok)
            return try XCTUnwrap(db.deletionAccountSQL("lw_demo"))
        }
        var stack = f.stack
        stack.resolutionCheckpoint = { phase, edge in
            if !dropped, phase == .detaching, edge == .after { throw ResolutionInterruption() }
        }
        stack.deletionCheckpoint = { if dropped, $0 == "after-database" { throw DeletionInterruption() } }
        let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
        XCTAssertEqual(error.kind, .interrupted)
        let status = try f.status()
        XCTAssertEqual(status.record.phase, .detaching)
        XCTAssertEqual(status.record.oldDBPresent, !dropped)
        let data = try Data(contentsOf: status.record.file(f.layout))
        let digest = SiteBackupArchive.digest(Data(before.utf8))
        let fields = try configurationObject(data)
        XCTAssertTrue(fields["accountDigest"] as? String == digest)
        let password = try XCTUnwrap(decode(Accounts.self, from: f.layout.account).sites["demo"])
        for value in ["CREATE USER", "GRANT ", password, try DatabaseAdminAccount.hash(password)] {
            XCTAssertNil(data.range(of: Data(value.utf8)))
        }
        try f.stack.withStoppedDatabase(f.settings) { db in
            XCTAssertEqual(try db.contains(f.old), !dropped)
            let current = try XCTUnwrap(db.deletionAccountSQL("lw_demo"))
            XCTAssertEqual(current.components(separatedBy: ";\n").count, before.components(separatedBy: ";\n").count)
            XCTAssertTrue(SiteBackupArchive.digest(Data(current.utf8)) == digest)
        }
        return status
    }

    func testInterruptedOwnerGrantResumesAtBothBoundaries() throws {
        for dropped in [false, true] {
            try withFixture { f in
                let status = try interruptWithOwnerGrant(f, dropped: dropped)
                let sql = try XCTUnwrap(status.archiveSQL)
                let digest = try fileDigest(sql).sha256
                XCTAssertEqual(status.nextAction, dropped ? .restoreAndStart : .closeRecord)
                do {
                    let result = try f.fresh.continueResolution(status, action: status.nextAction)
                    XCTAssertEqual(result.started, dropped)
                } catch {
                    let count = try f.stack.withStoppedDatabase(f.settings) {
                        try $0.deletionAccountSQL("lw_demo")?.components(separatedBy: ";\n").count
                    }
                    XCTFail("Resume refused, dropped=\(dropped), definition lines=\(count ?? 0), kind=\((error as? ResolutionFailure)?.kind.rawValue ?? "unknown")")
                    return
                }
                XCTAssertEqual(try fileDigest(sql).sha256, digest)
                XCTAssertTrue(try f.fresh.unresolvedResolutions().isEmpty)
                if dropped { try f.verifyStarted() }
                else {
                    XCTAssertFalse(try f.stack.publicationState().sites.contains("demo"))
                    try f.verifyOld()
                }
            }
        }
    }

    func testInterruptedOwnerGrantRejectsChangesAndLegacyEvidence() throws {
        for change in ["grant", "legacy", "authentication", "shared"] {
            try withFixture { f in
                let dropped = change == "authentication"
                let status = try interruptWithOwnerGrant(f, dropped: dropped)
                let file = status.record.file(f.layout)
                let sql = try XCTUnwrap(status.archiveSQL)
                let before = try inventory([f.store.stateFile, siteConfig("demo", layout: f.layout), sql])
                if change == "legacy" {
                    var fields = try configurationObject(Data(contentsOf: file))
                    fields["accountDigest"] = "invalid"
                    try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: file)
                    XCTAssertThrowsError(try ResolutionJournal.read(file, layout: f.layout))
                    fields["accountDigest"] = nil
                    try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: file)
                } else {
                    try f.stack.withStoppedDatabase(f.settings) { db in
                        let statement: String
                        switch change {
                        case "grant": statement = "REVOKE SELECT ON lw_demo.marker FROM 'lw_demo'@'localhost';"
                        case "shared": statement = "GRANT SELECT ON lw_demo.marker TO 'lw_peer'@'localhost';"
                        default: statement = "ALTER USER 'lw_demo'@'localhost' IDENTIFIED BY '\(randomSecret())';"
                        }
                        XCTAssertTrue(try db.databaseAdminQuery(statement).ok)
                    }
                }
                let current = try f.status()
                XCTAssertThrowsError(try f.fresh.continueResolution(current, action: current.nextAction), change)
                XCTAssertEqual(try f.status().record.phase, .detaching)
                if change == "legacy" { XCTAssertNil(try configurationObject(Data(contentsOf: file))["accountDigest"]) }
                XCTAssertEqual(try inventory([f.store.stateFile, siteConfig("demo", layout: f.layout), sql]), before)
                try f.stack.withStoppedDatabase(f.settings) { db in
                    XCTAssertTrue(try db.accountExists("lw_demo"))
                    XCTAssertEqual(try db.contains(f.old), !dropped)
                }
            }
        }
    }

    func testLegacyDetachAllowsOnlyOriginalStandardAccount() throws {
        try withFixture { f in
            var stack = f.stack
            stack.deletionCheckpoint = { if $0 == "after-database" { throw DeletionInterruption() } }
            _ = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            let file = try f.status().record.file(f.layout)
            var fields = try configurationObject(Data(contentsOf: file))
            fields["accountDigest"] = nil
            try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: file)
            _ = try f.fresh.continueResolution(f.status(), action: .restoreAndStart)
            try f.verifyStarted()
        }
    }

    func testDetachRefusesChangedAccountAndKeepsLocalState() throws {
        try withFixture { f in
            var stack = f.stack
            stack.deletionCheckpoint = { if $0 == "after-database" { throw DeletionInterruption() } }
            _ = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
            let status = try f.status()
            let files = [f.store.stateFile, siteConfig("demo", layout: f.layout), try XCTUnwrap(status.archiveSQL)]
            let before = try inventory(files)
            try f.stack.withStoppedDatabase(f.settings) { db in
                _ = try db.serverValue("ALTER USER 'lw_demo'@'localhost' ACCOUNT LOCK")
            }
            XCTAssertThrowsError(try f.fresh.continueResolution(status, action: .restoreAndStart))
            XCTAssertEqual(try f.status().record.phase, .detaching)
            XCTAssertEqual(try inventory(files), before)
            try f.stack.withStoppedDatabase(f.settings) { db in
                XCTAssertTrue(try db.accountExists("lw_demo"))
                XCTAssertFalse(try db.contains(f.old))
            }
        }
    }

    func testInterruptedDetachFinishesOnlyVerifiedRemainders() throws {
        for point in ["after-database", "after-account", "before-detached"] {
            try withFixture { f in
                var stack = f.stack
                stack.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                stack.resolutionCheckpoint = { phase, edge in
                    if point == "before-detached", phase == .detached, edge == .before { throw ResolutionInterruption() }
                }
                _ = try failure { try stack.resolveRecreation(review: f.review(), choice: .archiveAndUseNew) }
                let status = try f.status()
                let sql = try XCTUnwrap(status.archiveSQL)
                let digest = try fileDigest(sql).sha256
                XCTAssertEqual(status.nextAction, .restoreAndStart, point)
                _ = try f.fresh.continueResolution(status, action: .restoreAndStart)
                try f.verifyStarted()
                XCTAssertEqual(try fileDigest(sql).sha256, digest)
            }
        }
    }

    func testChangedSharedHeadAfterRestoreAllowsClosingWithoutStarting() throws {
        try withFixture { f in
            var stack = f.stack
            stack.resolutionFault = { if $0 == .apache { throw POSIXError(.EIO) } }
            _ = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
            let state = try Data(contentsOf: f.store.stateFile)
            let next = Generation(site: f.head.site, database: f.head.database, id: UUID().uuidString,
                parent: f.head.id, sha256: f.head.sha256, size: f.head.size, createdAt: Date(), host: "peer",
                product: f.head.product, version: f.head.version, appVersion: f.head.appVersion,
                complete: true, creationId: f.head.creationId)
            try fs.copyItem(at: f.dump, to: f.store.archive(next.id))
            try encode(next, to: f.store.folder.appending(path: next.id + ".json"))
            let status = try f.status()
            XCTAssertEqual(status.currentHead?.id, next.id)
            XCTAssertEqual(status.nextAction, .closeRecord)
            let sql = try XCTUnwrap(status.archiveSQL)
            _ = try f.fresh.continueResolution(status, action: .closeRecord)
            XCTAssertTrue(try f.fresh.unresolvedResolutions().isEmpty)
            XCTAssertFalse(try f.stack.publicationState().sites.contains("demo"))
            XCTAssertEqual(try Data(contentsOf: f.store.stateFile), state)
            XCTAssertFalse(entryIsMissing(sql))
        }
    }

    func testInterruptedDropKeepsSQLAndDoesNotRetryDestruction() throws {
        try withFixture { f in
            var stack = f.stack
            stack.deletionCheckpoint = { if $0 == "after-database" { throw DeletionInterruption() } }
            let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
            XCTAssertEqual(error.kind, .interrupted)
            XCTAssertEqual(error.phase, .detaching)
            XCTAssertEqual(error.oldDBPresent, false)
            XCTAssertFalse(error.started || error.newDBRestored)
            XCTAssertTrue(try String(contentsOf: XCTUnwrap(error.archiveSQL), encoding: .utf8).contains("old-row"))
            let status = try f.status()
            XCTAssertEqual(status.nextAction, .restoreAndStart)
            XCTAssertEqual(try f.stack.listLocalArchives().first?.purpose, .resolutionFailed)
            let connection = siteConfig("demo", layout: f.layout)
            let original = try Data(contentsOf: connection)
            try writePrivateFile(original + Data([10]), to: connection)
            XCTAssertThrowsError(try f.fresh.continueResolution(status, action: .restoreAndStart))
            try f.stack.withStoppedDatabase(f.settings) { database in
                XCTAssertFalse(try database.contains(f.old))
                XCTAssertEqual(try database.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_demo'"), "1")
            }
            try writePrivateFile(original, to: connection)
            _ = try f.fresh.continueResolution(f.status(), action: .restoreAndStart)
            try f.verifyStarted()
            XCTAssertFalse(entryIsMissing(try XCTUnwrap(error.archiveSQL)))
        }
    }

    func testRestoreFailureThenExplicitContinuationAndChangedHead() throws {
        try withFixture { f in
            var stack = f.stack
            stack.resolutionFault = { if $0 == .prepared { throw POSIXError(.EIO) } }
            let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
            XCTAssertEqual(error.kind, .restore)
            XCTAssertEqual(error.phase, .restoring)
            XCTAssertEqual(error.oldDBPresent, false)
            XCTAssertFalse(error.newDBRestored || error.started)
            let sql = try XCTUnwrap(error.archiveSQL)
            let hash = try fileDigest(sql).sha256
            let retry = try f.status()
            XCTAssertEqual(retry.nextAction, .restoreAndStart)
            XCTAssertEqual(try f.stack.listLocalArchives().first?.purpose, .resolutionFailed)
            // Leave an unswapped DB transaction alongside the resolution
            // journal. A fresh explicit retry must recover it first.
            var held = f.fresh
            held.resolutionFault = { if $0 == .beforeExchange { throw CreationMismatch() } }
            let pending = try failure { try held.continueResolution(retry, action: .restoreAndStart) }
            XCTAssertFalse(pending.newDBRestored)
            XCTAssertNotNil(try f.fresh.restoreEntry(id: "demo"))
            XCTAssertThrowsError(try f.fresh.resumeRestore(id: "demo"))
            let withTransaction = try f.status()
            let manifest = f.manifest
            let contents = try Data(contentsOf: manifest)
            var interrupted = f.fresh
            interrupted.resolutionFault = { point in
                if point == .beforeExchange { try (contents + Data([10])).write(to: manifest) }
            }
            let changed = try failure { try interrupted.continueResolution(withTransaction, action: .restoreAndStart) }
            XCTAssertNil(try f.fresh.restoreEntry(id: "demo"))
            XCTAssertEqual(changed.kind, .reviewChanged)
            XCTAssertFalse(changed.newDBRestored)
            XCTAssertTrue(entryIsMissing(f.store.stateFile))
            XCTAssertEqual(try fileDigest(sql).sha256, hash)
            let confirm = try f.status()
            XCTAssertEqual(confirm.nextAction, .confirmChangedHead)
            XCTAssertThrowsError(try f.fresh.continueResolution(confirm, action: .restoreAndStart))
            _ = try f.fresh.continueResolution(confirm, action: .confirmChangedHead)
            try f.verifyStarted()
            XCTAssertEqual(try fileDigest(sql).sha256, hash)
            XCTAssertEqual(try f.stack.listLocalArchives().first?.purpose, .resolutionFailed)
        }
    }

    func testApacheFailureStartOnlyAndQuitSkipsTarget() throws {
        try withFixture(differentSchema: true) { f in
            var stack = f.stack
            stack.resolutionFault = { if $0 == .apache { throw POSIXError(.EIO) } }
            let error = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
            XCTAssertEqual(error.kind, .start)
            XCTAssertTrue(error.newDBRestored)
            XCTAssertFalse(error.started)
            XCTAssertEqual(error.nextAction, .start)
            let sql = try XCTUnwrap(error.archiveSQL)
            let target = try inventory([f.store.stateFile, f.store.folder, sql])
            let status = try f.status()
            XCTAssertEqual(status.record.phase, .starting)
            XCTAssertEqual(status.nextAction, .start)
            let fresh = f.fresh
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            var isolated = commandEnvironment
            isolated["LOCALWEB_PREFERENCES_FILE"] = f.layout.root.appending(path: "test-prefs.json").path
            for args in [["start", "demo"], ["site", "archive-local", "--id", "demo", "--dry-run"],
                         ["site", "delete", "--id", "demo", "--dry-run"]] {
                let result = command(cli, ["--home", f.layout.root.path] + args, environment: isolated, timeout: 30)
                XCTAssertEqual(result.code, 1)
                XCTAssertTrue(["ja", "en"].contains { language in
                    result.text.contains(Localization.$languageOverride.withValue(language) { coreText("resolution.pending") })
                })
            }
            XCTAssertEqual(try fresh.dashboard()?.sites.first { $0.id == "demo" }?.startBlocker, .interruptedResolution)
            XCTAssertThrowsError(try fresh.save(site: "demo"))
            XCTAssertThrowsError(try fresh.saveKeepingServices(site: "demo"))
            XCTAssertThrowsError(try fresh.localAdoptionPlan(id: "demo"))
            XCTAssertThrowsError(try fresh.restore(site: "demo", generation: f.head.id))
            XCTAssertThrowsError(try fresh.backupGuards(f.store.site, settings: f.settings))
            XCTAssertThrowsError(try fresh.startHtdocs())
            let parent = f.layout.root.deletingLastPathComponent()
            let prefs = LocalEnvironmentPreferences(file: parent.appending(path: "prefs.json"), defaultHome: f.layout.root)
            let targetHome = parent.appending(path: "next")
            try directory(targetHome, privateAccess: true)
            try prefs.schedule(targetHome, from: f.layout.root)
            let deferred = prefs.prepareForLaunch()
            XCTAssertTrue(deferred.warning?.contains(coreText("resolution.pending")) == true)
            XCTAssertEqual(deferred.current.path, f.layout.root.path)
            XCTAssertEqual(deferred.pending?.path, targetHome.path)
            for schema in ["lw_demo", "lw_next"] {
                let other = Site(id: "new", name: "new", path: "new", kind: .php, database: schema)
                XCTAssertThrowsError(try fresh.requireNoDeletion(other))
                let preview = try fresh.duplicatePreview("peer", target: .init(id: "new", path: "new", schema: schema),
                                                         settings: f.settings)
                XCTAssertTrue(preview.refusals.contains(.resolution))
            }
            let archive = try XCTUnwrap(fresh.listLocalArchives().first)
            guard case .stopped(.referenced, _, _, _) = fresh.deleteLocalArchive(archive, confirmed: true) else {
                return XCTFail("Referenced archive was not protected")
            }
            let peer = GenerationStore(site: f.peer, settings: f.settings, layout: f.layout)
            let initial = try peer.scan().heads
            try fresh.start(site: "peer")
            _ = try f.db.serverValue("INSERT INTO lw_peer.marker VALUES ('quit')")
            XCTAssertTrue(try fresh.save().contains { $0.contains(coreText("resolution.pending")) })
            XCTAssertNotEqual(try peer.scan().heads, initial)
            let beforeQuit = try peer.scan().heads
            try fresh.start(site: "peer")
            _ = try f.db.serverValue("INSERT INTO lw_peer.marker VALUES ('quit-again')")
            try fresh.shutDown(saveChanges: true, retrying: ["demo"])
            XCTAssertNotEqual(try peer.scan().heads, beforeQuit)
            XCTAssertEqual(try inventory([f.store.stateFile, f.store.folder, sql]), target)
            var retry = f.fresh
            retry.resolutionFault = { if $0 == .prepared || $0 == .dump { throw POSIXError(.EIO) } }
            _ = try retry.continueResolution(status, action: .start)
            XCTAssertTrue(try retry.publicationState().sites.contains("demo"))
            XCTAssertTrue(try f.db.serverValue("SELECT v FROM lw_next.marker") == "new-row")
            XCTAssertEqual(try retry.listLocalArchives().first?.purpose, .resolutionFailed)
        }
    }

    func testBusyDuringRunAndFailedRemovalKeepsCopy() throws {
        try withFixture { f in
            let review = try f.review()
            var stack = f.stack
            let second = f.fresh
            let attempted = OSAllocatedUnfairLock(initialState: false)
            let state = f.layout.state
            let blocker = state.appending(path: ".delete-plan-unrelated.json")
            stack.resolutionCheckpoint = { phase, boundary in
                if phase == .archived && boundary == .after {
                    do {
                        _ = try second.resolveRecreation(review: review, choice: .archiveAndUseNew)
                        XCTFail("Second run entered the locked operation")
                    } catch {
                        XCTAssertEqual((error as? ResolutionFailure)?.kind, .busy)
                        attempted.withLock { $0 = true }
                    }
                }
                if phase == .removingCopy && boundary == .after {
                    let record = try XCTUnwrap(second.resolutionRecords().first)
                    try writePrivateFile(JSONEncoder().encode(["reference": record.archiveID]), to: blocker)
                }
            }
            let error = try failure { try stack.resolveRecreation(review: review, choice: .deleteAndUseNew) }
            XCTAssertTrue(attempted.withLock { $0 })
            XCTAssertEqual(error.kind, .removeCopy)
            XCTAssertTrue(error.started && error.newDBRestored)
            let sql = try XCTUnwrap(error.archiveSQL)
            let status = try f.status()
            XCTAssertEqual(status.nextAction, .keepCopyAndClose)
            XCTAssertTrue(error.localizedDescription.contains(sql.path))
            try fs.removeItem(at: blocker)
            _ = try f.fresh.continueResolution(status, action: .keepCopyAndClose)
            try f.verifyStarted()
            XCTAssertEqual(try stack.listLocalArchives().first?.purpose, .resolutionFailed)
            XCTAssertTrue(try String(contentsOf: sql, encoding: .utf8).contains("old-row"))
        }
    }

    func testPublishedStartingRecordRestartsStoppedApache() throws {
        try withFixture { f in
            var stack = f.stack
            stack.resolutionCheckpoint = { if $0 == .started && $1 == .before { throw ResolutionInterruption() } }
            _ = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
            let status = try f.status()
            XCTAssertEqual(status.record.phase, .starting)
            XCTAssertTrue(try f.fresh.publicationState().sites.contains("demo"))
            try f.fresh.stop("apache")
            let sql = try XCTUnwrap(status.archiveSQL)
            let hash = try fileDigest(sql).sha256
            _ = try f.fresh.continueResolution(status, action: .start)
            try f.verifyStarted()
            XCTAssertTrue(f.fresh.healthy("apache", f.settings))
            XCTAssertEqual(try fileDigest(sql).sha256, hash)
        }
    }

    func testCheckpointReviewed() throws { try checkCheckpoint(.reviewed) }
    func testCheckpointArchiving() throws { try checkCheckpoint(.archiving) }
    func testCheckpointArchived() throws { try checkCheckpoint(.archived) }
    func testCheckpointDetaching() throws { try checkCheckpoint(.detaching) }
    func testCheckpointDetached() throws { try checkCheckpoint(.detached) }
    func testCheckpointRestoring() throws { try checkCheckpoint(.restoring) }
    func testCheckpointRestored() throws { try checkCheckpoint(.restored) }
    func testCheckpointStarting() throws { try checkCheckpoint(.starting) }
    func testCheckpointStarted() throws { try checkCheckpoint(.started) }
    func testCheckpointRemovingCopy() throws { try checkCheckpoint(.removingCopy) }
    func testCheckpointComplete() throws { try checkCheckpoint(.complete) }

    private func checkCheckpoint(_ phase: ResolutionPhase) throws {
        let phases = ResolutionPhase.allCases
        let actions: [ResolutionAction] = [.closeRecord, .closeRecord, .closeRecord, .inspect,
                                           .restoreAndStart, .restoreAndStart, .start, .start,
                                           .keepCopyAndClose, .keepCopyAndClose, .keepCopyAndClose]
        XCTAssertEqual(phases.count, actions.count)
        let index = try XCTUnwrap(phases.firstIndex(of: phase))
        for edge in ResolutionBoundary.allCases {
            try withFixture { f in
                var stack = f.stack
                stack.resolutionCheckpoint = { current, boundary in
                    if current == phase, edge == boundary { throw ResolutionInterruption() }
                }
                let failure = try failure { try stack.resolveRecreation(review: f.review(), choice: .deleteAndUseNew) }
                let point = "\(phase) \(edge)"
                XCTAssertEqual(failure.kind, .interrupted, point)
                let saved = edge == .before ? index - 1 : index
                if saved < 0 {
                    XCTAssertTrue(try f.fresh.unresolvedResolutions().isEmpty)
                    try f.verifyOld()
                    return
                }
                let status = try f.status()
                XCTAssertEqual(status.record.phase, phases[saved], point)
                let expected: ResolutionAction = phases[saved] == .detaching
                    ? (edge == .after ? .closeRecord : .restoreAndStart) : actions[saved]
                XCTAssertEqual(status.nextAction, expected, point)
                XCTAssertEqual(status.record.failure, .interrupted, point)
                XCTAssertEqual(status.record.failedPhase, phases[saved], point)
                XCTAssertEqual(status.archiveSQL, failure.archiveSQL, point)
                XCTAssertEqual(try f.fresh.dashboard()?.sites.first { $0.id == "demo" }?.startBlocker,
                               .interruptedResolution, point)
                if saved >= 2 && phase != .complete {
                    XCTAssertNotNil(status.archiveSQL, point)
                }
                if phase == .complete { XCTAssertNil(status.archiveSQL, point) }
                if (phase == .restored && edge == .before) || status.record.phase == .starting {
                    let sql = try XCTUnwrap(status.archiveSQL)
                    let hash = try fileDigest(sql).sha256
                    let apache = owned(readRecord("apache", f.layout))
                    let publication = try Data(contentsOf: f.stack.publicationFile)
                    _ = try f.fresh.continueResolution(status, action: status.nextAction)
                    try f.verifyStarted()
                    XCTAssertEqual(try fileDigest(sql).sha256, hash)
                    if phase == .started {
                        XCTAssertNotNil(apache)
                        XCTAssertEqual(owned(readRecord("apache", f.layout)), apache)
                        XCTAssertEqual(try Data(contentsOf: f.stack.publicationFile), publication)
                    }
                }
            }
        }
    }

    func testSpaceArithmeticAndLocalizedStates() throws {
        XCTAssertEqual(try ResolutionRun.requiredBytes(old: 3, datadir: 11, compressed: 7), 512 * 1024 * 1024 + 87)
        XCTAssertEqual(try ResolutionRun.requiredBytes(old: 0, datadir: 6_000_000_001, compressed: 0), 6_600_000_002)
        XCTAssertThrowsError(try ResolutionRun.requiredBytes(old: .max, datadir: 0, compressed: 0))
        XCTAssertThrowsError(try ResolutionRun.requiredBytes(old: 0, datadir: .max, compressed: 1))
        XCTAssertThrowsError(try ResolutionRun.requiredBytes(old: 0, datadir: 0, compressed: .max))
        XCTAssertEqual(StartBlocker.ordered([.busy, .interruptedRestore, .interruptedResolution]).first, .interruptedResolution)
        for language in ["ja", "en"] {
            let bundle = try XCTUnwrap(Localization.resourceBundle(in: Localization.bundle, language: language))
            let file = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: String])
            Localization.$languageOverride.withValue(language) {
                for value in ResolutionProgress.allCases {
                    XCTAssertEqual(value.label, table["resolution.progress." + value.rawValue])
                }
                for value in ResolutionFailureKind.allCases {
                    XCTAssertEqual(value.message, table["resolution.failure." + value.rawValue])
                }
                for value in ResolutionAction.allCases {
                    XCTAssertEqual(value.label, table["resolution.action." + value.rawValue])
                }
                XCTAssertEqual(coreText("resolution.pending"), table["resolution.pending"])
                XCTAssertTrue(coreText("resolution.copyKept", "fixture").contains("fixture"))
            }
        }
    }
}
extension RecreationResolutionTests {
    func testTwoMacArchiveAndReturnAfterManifestFirst() throws {
        try twoMacResolution(.archiveAndUseNew)
    }

    func testTwoMacDeleteAndReturnAfterDumpFirst() throws {
        try twoMacResolution(.deleteAndUseNew)
    }

    private func twoMacResolution(_ choice: ResolutionChoice) throws {
        try withTwoMacs { a, b in
            let source = try a.settings()
            let remote = try b.settings()
            let first = Database(settings: source, layout: a.layout)
            let second = Database(settings: remote, layout: b.layout)
            let query = "SELECT v FROM lw_demo.marker"
            func site(_ settings: Settings) throws -> Site {
                try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "demo" })
            }
            func create(_ value: Int) throws {
                try a.createSite(id: "demo", kind: .php, database: true)
                try a.start(site: "demo")
                _ = try first.serverValue("CREATE TABLE lw_demo.marker (v INT) ENGINE=InnoDB")
                _ = try first.serverValue("INSERT INTO lw_demo.marker VALUES (\(value))")
                try a.stopAndSave()
            }

            try a.createSite(id: "peer", kind: .staticSite)
            try save("untouched", to: source.htdocs.appending(path: "peer/index.html"))
            try create(1)
            let old = try site(source)
            try syncShared(from: a, to: b)
            try b.start(site: "demo")
            XCTAssertEqual(try second.serverValue(query), "1")
            _ = try second.serverValue("UPDATE lw_demo.marker SET v=2")
            try b.stopAndSave()
            try syncShared(from: b, to: a)
            try a.start(site: "demo")
            XCTAssertEqual(try first.serverValue(query), "2")
            try a.stopAndSave()

            try a.deleteSite(id: "demo", deleteFolder: true) { folder in
                let kept = a.layout.backups.appending(path: "former")
                try fs.moveItem(at: folder, to: kept)
                return kept
            }
            try syncShared(from: a, to: b)
            XCTAssertTrue(entryIsMissing(remote.htdocs.appending(path: "demo")))
            XCTAssertTrue(entryIsMissing(remote.dumps.appending(path: "demo")))
            try create(3)
            for value in 4...5 {
                try a.start(site: "demo")
                _ = try first.serverValue("UPDATE lw_demo.marker SET v=\(value)")
                try a.stopAndSave()
            }
            let replacement = try site(source)
            XCTAssertNotEqual(old.creationId, replacement.creationId)
            let store = GenerationStore(site: replacement, settings: source, layout: a.layout)
            XCTAssertGreaterThanOrEqual(try store.scan().records.count, 3)
            let head = try XCTUnwrap(store.state().generation)
            let manifest = store.folder.appending(path: head + ".json")
            let dump = store.archive(head)
            let foreign = #"{"id":"other", "kind":"redmine","database":"lw_other","path":"other","redmine":{"format":1}}"#
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: source.sites)) as? [[String: Any]])
            let index = try XCTUnwrap(rows.firstIndex { $0["id"] as? String == "demo" })
            var identity = try XCTUnwrap(rows[index]["folderIdentity"] as? [String: Any])
            identity.removeValue(forKey: "volumeUUID")
            rows[index]["folderIdentity"] = identity
            var bytes = try JSONSerialization.data(withJSONObject: rows)
            bytes.removeLast()
            bytes.append(Data(",\(foreign)]".utf8))
            try bytes.write(to: source.sites)

            let files = choice == .archiveAndUseNew ? [manifest, dump] : [dump, manifest]
            try syncShared(from: a, to: b, last: files) { item in
                if item.lastPathComponent == files[0].lastPathComponent {
                    let partial = try b.reviewRecreation(id: "demo")
                    let reason: StartBlocker = choice == .archiveAndUseNew ? .missingDump : .missingManifest
                    XCTAssertTrue(partial.optionA.reasons.contains(reason))
                    XCTAssertTrue(partial.optionB.reasons.contains(reason))
                    XCTAssertNil(partial.token)
                }
            }
            XCTAssertFalse(try site(remote).ownsFolder(remote.htdocs.appending(path: "demo")))
            let unchanged = [source.sharedRoot, remote.sharedRoot, a.layout.state, a.layout.config]
            let before = try inventory(unchanged)
            let cancel = try b.reviewRecreation(id: "demo")
            XCTAssertTrue(cancel.confirmed)
            let all = [a.home, b.home, source.sharedRoot, remote.sharedRoot]
            let original = try inventory(all)
            cancel.token?.discard()
            XCTAssertEqual(try inventory(all), original)
            let stale = try b.reviewRecreation(id: "demo")
            let folder = remote.htdocs.appending(path: "demo")
            let moved = remote.htdocs.appending(path: "moved")
            try fs.moveItem(at: folder, to: moved)
            try directory(folder)
            XCTAssertThrowsError(try b.resolveRecreation(review: stale, choice: choice)) {
                XCTAssertEqual(($0 as? ResolutionFailure)?.kind, .reviewChanged)
            }
            try removeEmptyDirectory(folder)
            try fs.moveItem(at: moved, to: folder)
            let review = try b.reviewRecreation(id: "demo")
            XCTAssertEqual(review.comparison.localCreationID, old.creationId)
            XCTAssertEqual(review.comparison.sharedCreationID, replacement.creationId)
            XCTAssertEqual(review.comparison.head?.id, head)
            XCTAssertTrue(review.optionA.eligible, "\(review.optionA.reasons)")
            XCTAssertTrue(review.optionB.eligible, "\(review.optionB.reasons)")
            let result = try b.resolveRecreation(review: review, choice: choice)
            XCTAssertTrue(result.started && result.newDBRestored)
            XCTAssertEqual(try second.serverValue(query), "5")
            XCTAssertEqual(try inventory(unchanged), before)
            XCTAssertEqual(try Data(contentsOf: remote.sites), bytes)
            if choice == .archiveAndUseNew {
                let sql = try XCTUnwrap(result.archiveSQL)
                XCTAssertTrue(try String(contentsOf: sql, encoding: .utf8).contains("(2)"))
            } else {
                XCTAssertNil(result.archiveSQL)
                XCTAssertTrue(try b.listLocalArchives().filter { $0.siteID == "demo" }.isEmpty)
            }
            _ = try second.serverValue("UPDATE lw_demo.marker SET v=6")
            try b.stopAndSave()
            try syncShared(from: b, to: a)
            try a.start(site: "demo")
            XCTAssertEqual(try first.serverValue(query), "6")
            XCTAssertEqual(try Data(contentsOf: source.sites), bytes)
        }
    }
}
#endif
