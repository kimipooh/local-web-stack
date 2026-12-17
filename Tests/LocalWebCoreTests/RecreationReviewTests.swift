import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class RecreationReviewTests: XCTestCase {
    private let old = UUID(uuidString: "01234567-0000-4000-8000-000000000001")!
    private let new = UUID(uuidString: "01234567-0000-4000-8000-000000000002")!
    private var mismatch: StartBlocker { .differentCreations(local: old, shared: new) }

    private func fixture(local: String? = nil) throws -> (LocalStack, GenerationStore) {
        let root = try local == nil ? canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            : makeServiceTestDirectory()
        addTeardownBlock { try removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: local ?? "local"))
        let layout = stack.layout
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 38091, healthPort: 38092)
        let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3", creationId: new)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        for folder in [layout.config, layout.data, layout.state, layout.run, layout.staging, layout.logs, layout.backups,
                       settings.htdocs.appending(path: site.path), store.folder] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        try encode(GenerationState(generation: "before", creationId: old, database: site.database), to: store.stateFile)
        try pair("after", in: store.folder, creation: new)
        return (stack, store)
    }

    @discardableResult
    private func pair(_ id: String, in folder: URL, creation: UUID, schema: String = "lw_demo",
                      parent: String? = nil, complete: Bool = true, payload: String = "-- Dump completed\n",
                      corrupt: Bool = false) throws -> Generation {
        try directory(folder)
        let dump = folder.appending(path: id + ".sql.gz")
        try removeIfPresent(dump)
        XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-c"], input: payload, outputFile: dump).ok)
        if corrupt { try Data(Data(contentsOf: dump).dropLast(4)).write(to: dump) }
        let digest = try fileDigest(dump)
        let record = Generation(site: "demo", database: schema, id: id, parent: parent, sha256: digest.sha256,
                                size: digest.size, createdAt: Date(timeIntervalSince1970: 1000), host: "source",
                                product: "MariaDB", version: "11.8", appVersion: "1.3.0", complete: complete,
                                creationId: creation)
        try encode(record, to: folder.appending(path: id + ".json"))
        return record
    }

    private func dashboard(_ stack: LocalStack) throws -> DashboardSite {
        try XCTUnwrap(stack.dashboard()?.sites.first)
    }

    private func deny(_ stack: LocalStack, _ reason: StartBlocker, line: UInt = #line) throws {
        let review = try stack.reviewRecreation(id: "demo")
        XCTAssertTrue(review.optionA.reasons.contains(reason), "\(review.optionA.reasons)", line: line)
        XCTAssertTrue(review.optionB.reasons.contains(reason), "\(review.optionB.reasons)", line: line)
        XCTAssertFalse(review.confirmed, line: line)
        XCTAssertNil(review.token, line: line)
    }

    func testFullUUIDComparisonIsPassiveAndLanguageIndependent() throws {
        let (stack, store) = try fixture()
        let before = try Data(contentsOf: store.stateFile)
        for language in ["ja", "en"] {
            let row = try Localization.$languageOverride.withValue(language) { try dashboard(stack) }
            XCTAssertEqual(row.startBlocker, mismatch)
            XCTAssertFalse(row.secondaryBlockers.contains(.missingApplied))
            XCTAssertEqual(row.comparison?.localCreationID, old)
            XCTAssertEqual(row.comparison?.sharedCreationID, new)
            XCTAssertEqual(row.comparison?.appliedID, "before")
            XCTAssertNil(row.comparison?.applied)
            XCTAssertEqual(row.comparison?.head?.id, "after")
            XCTAssertTrue(row.canArchiveLocalData)
            XCTAssertEqual(row.generations?.issues.count, 1)
        }
        try deny(stack, .unregisteredDatadir)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), before)
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: stack.layout.run.path), [])
        XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".lock")))
        XCTAssertTrue(entryIsMissing(stack.databaseRegistrationFile))
        var state = try store.state()
        state.database = "lw_earlier"
        try encode(state, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, mismatch)
        state.creationId = new
        try encode(state, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .databaseMismatch)
        try deny(stack, .sameCreation)
    }

    func testMissingLegacyMalformedAndUnowned() throws {
        let (stack, store) = try fixture()
        var site = store.site
        site.creationOrigin = "legacy"
        try encode([site], to: store.settings.sites)
        XCTAssertEqual(try dashboard(stack).startBlocker, .legacyRegistration)
        try deny(stack, .legacyRegistration)
        site.creationId = nil
        try encode([site], to: store.settings.sites)
        XCTAssertEqual(try dashboard(stack).startBlocker, .missingSharedID)
        try deny(stack, .missingSharedID)
        try encode(GenerationState(unsaved: true), to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .legacyRegistration)
        try deny(stack, .missingLocalID)
        try encode([store.site], to: store.settings.sites)
        XCTAssertEqual(try dashboard(stack).startBlocker, .missingLocalID)
        try save(#"{"creationId":"bad","unsaved":false}"#, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .unreadableState)
        XCTAssertNil(try dashboard(stack).comparison?.unsaved)
        try deny(stack, .unreadableState)
        try removeIfPresent(store.stateFile)
        try save("unknown", to: siteConfig(site.id, layout: stack.layout))
        XCTAssertEqual(try dashboard(stack).startBlocker, .unknownOrigin)
        try encode([Site(id: "demo", name: "Demo", path: "demo", kind: .staticSite, database: nil)], to: store.settings.sites)
        XCTAssertEqual(try dashboard(stack).startBlocker, .unknownOrigin)
        try encode([Site](), to: store.settings.sites)
        XCTAssertThrowsError(try stack.reviewRecreation(id: "demo")) { XCTAssertEqual($0 as? StartBlocker, .registrationChanged) }
    }

    func testInterruptedOperationsSuppressConfirmationAndBusyWins() throws {
        let (stack, _) = try fixture()
        for (file, reason) in [(".restore.json", StartBlocker.interruptedRestore),
                               (".deletion-\(UUID()).json", .interruptedDeletion),
                               (".full-restore-demo.json", .interruptedFullRestore),
                               (".site-resolution-\(UUID()).json", .interruptedResolution)] {
            let url = stack.layout.state.appending(path: file)
            try save("interrupted", to: url)
            let row = try dashboard(stack)
            XCTAssertEqual(row.startBlocker, reason)
            XCTAssertFalse(row.secondaryBlockers.contains(mismatch))
            XCTAssertEqual(row.comparison?.localCreationID, old)
            try deny(stack, reason)
            try removeIfPresent(url)
        }
        try stack.locked {
            XCTAssertThrowsError(try stack.reviewRecreation(id: "demo")) { XCTAssertEqual($0 as? StartBlocker, .busy) }
        }
        let reasons: [StartBlocker] = [.unsaved, mismatch, .busy, .interruptedDeletion, .invalidPending, .missingManifest,
                                       .unregisteredDatadir, .interruptedRestore, .pendingDump, .serviceUnavailable, .busy]
        XCTAssertEqual(StartBlocker.ordered(reasons), [.busy, .interruptedDeletion, .interruptedRestore, .invalidPending,
                                                      .missingManifest, mismatch, .unsaved, .pendingDump,
                                                      .unregisteredDatadir, .serviceUnavailable])
        XCTAssertEqual(StartBlocker.ordered([.multipleHeads, .pendingDump]), [.pendingDump, .multipleHeads])
    }

    func testReadOnlyQueriesWithoutRootLockRejectAnInterveningWriter() throws {
        let (stack, store) = try fixture()
        try encode([Site](), to: store.settings.sites)
        let lock = stack.home.appending(path: ".lock")
        XCTAssertTrue(try XCTUnwrap(stack.dashboard()).sites.isEmpty)
        XCTAssertNoThrow(try stack.backupVaultDestination())
        XCTAssertTrue(entryIsMissing(lock))
        XCTAssertThrowsError(try stack.withLocalLock(at: lock, deadline: .now, existingOnly: true) {
            try stack.locked {}
        }) { XCTAssertTrue($0 is LocalLockTimeout) }
        let vaultLock = stack.layout.backups.appending(path: ".lock")
        XCTAssertThrowsError(try stack.withLocalLock(at: vaultLock, existingOnly: true) { XCTFail("missing vault lock") })
        XCTAssertTrue(entryIsMissing(vaultLock))
    }

    func testOwnerAndSaveRisksAreIndependent() throws {
        let (stack, store) = try fixture()
        var state = try store.state()
        state.unsaved = true
        state.pendingWhilePublished = true
        state.selectedHistory = "selection"
        try encode(state, to: store.stateFile)
        let row = try dashboard(stack)
        XCTAssertEqual(row.startBlocker, mismatch)
        XCTAssertTrue(row.secondaryBlockers.contains(.unsaved))
        XCTAssertEqual(state.deletionRisks(saveFailed: true), [.unsaved, .pendingWhilePublished, .branchChoice, .saveFailure])
        let peer = Site(id: "peer", name: "Peer", path: "peer", kind: .php, database: "lw_demo", php: "8.3")
        try encode([store.site, peer], to: store.settings.sites)
        XCTAssertEqual(try dashboard(stack).startBlocker, .sharedDatabase)
        try deny(stack, .sharedDatabase)
        try encode([store.site], to: store.settings.sites)
        try encode(state, to: stack.layout.state.appending(path: "peer.json"))
        try deny(stack, .sharedDatabase)
        try encode(PublishedSites(sites: ["demo"]), to: stack.publicationFile)
        try deny(stack, .published)
        try writePrivateFile(JSONEncoder().encode(["lw_demo": "demo:" + old.uuidString]), to: stack.databaseSaveFile)
        try deny(stack, .adminWrites)
    }

    func testOldPendingMustBeExclusiveAndVerified() throws {
        let (stack, store) = try fixture()
        var state = try store.state()
        let id = UUID().uuidString
        state.pending = try pair(id, in: stack.layout.staging, creation: old, parent: state.generation)
        try encode(state, to: store.stateFile)
        XCTAssertTrue(store.pendingIsVerified(state, full: true))
        XCTAssertEqual(state.deletionRisks(saveFailed: false), [.pendingDump])
        let row = try dashboard(stack)
        XCTAssertEqual(row.startBlocker, mismatch)
        XCTAssertTrue(row.secondaryBlockers.contains(.pendingDump))
        let peer = stack.layout.state.appending(path: "peer.json")
        try encode(state, to: peer)
        try deny(stack, .invalidPending)
        try removeIfPresent(peer)
        try save("damaged", to: store.staged(id))
        try deny(stack, .invalidPending)
        state.pending?.creationId = new
        try encode(state, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .invalidPending)
        try deny(stack, .invalidPending)
    }

    func testRecreatedHistoryPrecedesMismatch() throws {
        let (stack, store) = try fixture()
        let manifest = store.folder.appending(path: "after.json")
        let dump = store.archive("after")
        func check(_ kind: StartBlocker, line: UInt = #line) throws {
            let row = try dashboard(stack)
            XCTAssertEqual(row.startBlocker, kind, line: line)
            XCTAssertTrue(row.secondaryBlockers.contains(mismatch), line: line)
            try deny(stack, kind, line: line)
        }
        try removeIfPresent(dump)
        try check(.missingDump)
        try removeIfPresent(manifest)
        try check(.noHead)
        try save("fixture", to: dump)
        try check(.missingManifest)
        try save("invalid", to: manifest)
        try check(.invalidManifest)
        try pair("after", in: store.folder, creation: new, complete: false)
        try check(.incompleteGeneration)
        try pair("after", in: store.folder, creation: new, schema: "lw_peer")
        try check(.invalidManifest)
        try pair("after", in: store.folder, creation: old)
        try check(.foreignGeneration)
        try pair("after", in: store.folder, creation: new, parent: "missing")
        try check(.invalidHistory)
        try pair("after", in: store.folder, creation: new)
        try save("changed", to: dump)
        try check(.corruptDump)
        try save("short", to: dump)
        try check(.corruptDump)
        try pair("after", in: store.folder, creation: new)
        let placeholder = store.folder.appending(path: ".file.icloud")
        try save("", to: placeholder)
        try check(.syncIncomplete)
        try removeIfPresent(placeholder)
        try save("", to: store.folder.appending(path: ".DS_Store"))
        XCTAssertEqual(try dashboard(stack).startBlocker, mismatch)
        let unknown = store.folder.appending(path: "other")
        try save("", to: unknown)
        try check(.invalidHistory)
        try removeIfPresent(unknown)
        try pair("branch", in: store.folder, creation: new)
        try check(.multipleHeads)
        XCTAssertNil(try dashboard(stack).comparison?.head)
    }

    func testOrdinaryHistoryRetainsSelectedBranchAndPrunedAncestor() throws {
        let (stack, store) = try fixture()
        var state = try store.state()
        state.creationId = new
        try encode(state, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .missingApplied)
        let ancestor = try pair("before", in: store.folder, creation: new)
        try pair("after", in: store.folder, creation: new, parent: ancestor.id)
        state.unsaved = true
        try encode(state, to: store.stateFile)
        XCTAssertEqual(try dashboard(stack).startBlocker, .unsaved)
        XCTAssertTrue(try dashboard(stack).generations?.canStartFromLatest == true)
        let marker = store.folder.appending(path: ancestor.pruningMarker)
        try save("", to: marker)
        XCTAssertEqual(try store.scan().recreationBlockers, [.invalidHistory])
        try removeIfPresent(store.archive(ancestor.id))
        XCTAssertEqual(try store.scan().recreationBlockers, [])
        try save("bad", to: marker)
        XCTAssertEqual(try store.scan().recreationBlockers, [.invalidHistory])
        try save("", to: marker)
        try pair("other", in: store.folder, creation: new)
        state.generation = "after"
        state.unsaved = false
        state.selectedHistory = try store.scan().fingerprint
        try encode(state, to: store.stateFile)
        let selected = try dashboard(stack)
        XCTAssertEqual(selected.generations?.adoptedBranch?.id, "after")
        XCTAssertEqual(selected.startBlocker, .serviceUnavailable) // no PHP in this fixture
        let head = try XCTUnwrap(store.scan().records["after"])
        try save("", to: store.folder.appending(path: head.pruningMarker))
        try removeIfPresent(store.archive(head.id))
        XCTAssertEqual(try dashboard(stack).startBlocker, .invalidHistory)
    }

    func testAppliedManifestRequiresUniqueVerifiedPairAndExactDirectory() throws {
        let (stack, store) = try fixture()
        let state = try store.state()
        let deleted = store.settings.sharedRoot.appending(path: "deleted-site-generations")
        let first = deleted.appending(path: "demo-\(UUID())-\(UUID())")
        try pair("before", in: deleted.appending(path: "demo-not-a-uuid"), creation: old)
        try pair("before", in: deleted.appending(path: "demo-peer-\(UUID())"), creation: old)
        XCTAssertNil(try store.appliedManifest(state))
        try pair("before", in: first, creation: new)
        XCTAssertNil(try stack.reviewRecreation(id: "demo").comparison.applied)
        try pair("before", in: first, creation: old, schema: "lw_other")
        XCTAssertNil(try stack.reviewRecreation(id: "demo").comparison.applied)
        let original = try pair("before", in: first, creation: old)
        try pair("child", in: first, creation: old, parent: "before")
        try fs.setAttributes([.modificationDate: Date()], ofItemAtPath: first.appending(path: "before.json").path)
        let found = try XCTUnwrap(stack.reviewRecreation(id: "demo").comparison.applied)
        XCTAssertEqual(found.createdAt, original.createdAt)
        XCTAssertEqual(found.host, original.host)
        let second = deleted.appending(path: "demo-\(UUID())")
        try pair("before", in: second, creation: old)
        XCTAssertNil(try store.appliedManifest(state))
        try removeIfPresent(second)
        try removeIfPresent(first.appending(path: "before.sql.gz"))
        XCTAssertNil(try store.appliedManifest(state))
        try save("", to: first.appending(path: original.pruningMarker))
        XCTAssertNil(try store.appliedManifest(state))
        try removeIfPresent(first)
        try pair("before", in: store.folder, creation: old)
        XCTAssertEqual(try store.appliedManifest(state)?.id, "before")
        try fs.createSymbolicLink(at: first, withDestinationURL: store.folder)
        XCTAssertNil(try stack.reviewRecreation(id: "demo").comparison.applied)
    }

    private func cleanFixture(local: String? = nil) throws -> (LocalStack, GenerationStore) {
        let (stack, store) = try fixture(local: local)
        let settings = store.settings
        let layout = stack.layout
        func executable(_ url: URL, _ script: String) throws {
            try directory(url.deletingLastPathComponent())
            try save("#!/bin/sh\n" + script + "\n", to: url)
            XCTAssertEqual(chmod(url.path, 0o700), 0)
        }
        try executable(settings.formula("php@8.3").appending(path: "bin/php"), "printf '8.3.0'")
        try executable(settings.formula("php@8.3").appending(path: "sbin/php-fpm"), "echo 'PHP 8.3.0 (fpm-fcgi)'")
        try executable(settings.httpd, "exit 1")
        try stack.locked {}
        try executable(settings.maria.appending(path: "bin/mariadb-dump"), "exit 1")
        try executable(settings.client, #"""
            case "$(cat)" in
              'SELECT @@datadir;') echo "$HOME/mariadb/" ;;
              *'mysql.db'*) printf '1\t1\t1\t0\n' ;;
              *'mysql.user'*) echo 1 ;;
              *) exit 1 ;;
            esac
            """#)
        try encode(ServiceRecord(process: try XCTUnwrap(identity(getpid())), dataDirectory: FolderIdentity(layout.data)),
                   to: layout.record("mariadb"))
        try stack.registerVerifiedDatabase(Database(settings: settings, layout: layout))
        let password = randomSecret()
        let accounts = Accounts(admin: randomSecret(), monitor: randomSecret(), sites: ["demo": password])
        try writePrivateFile(JSONEncoder().encode(accounts), to: layout.account)
        let connection = siteConfig("demo", layout: layout)
        try save("""
            <?php
            return [
                'socket' => '\(layout.socket("mariadb").path)',
                'database' => 'lw_demo',
                'user' => 'lw_demo',
                'password' => '\(password)',
            ];
            """, to: connection)
        return (stack, store)
    }

    func testStaleSaveConfigurationDoesNotBlockReviewButUnknownProcessDoes() throws {
        let (stack, _) = try cleanFixture(local: "local")
        XCTAssertLessThanOrEqual(stack.layout.socket(stack.snapshotDatabaseService).path.utf8CString.count,
                                 MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        let config = stack.layout.config.appending(path: "my-save.cnf")
        try writePrivateFile(Data(), to: config)
        XCTAssertTrue(try stack.reviewRecreation(id: "demo").optionA.eligible)
        XCTAssertFalse(entryIsMissing(config))
        try writePrivateFile(Data(), to: stack.layout.record(stack.snapshotDatabaseService))
        XCTAssertTrue(try stack.reviewRecreation(id: "demo").optionA.reasons.contains(.busy))
    }

    #if DEBUG
    func testSnapshotCleanupRequiresIdleLauncherAndSameConfig() throws {
        let (stack, _) = try cleanFixture(local: "local")
        let config = stack.layout.config.appending(path: "my-save.cnf")
        for fault in ["launching", "unknown", "replaced"] {
            try writePrivateFile(Data("original".utf8), to: config)
            var checking = stack
            checking.snapshotLauncherCheck = { path in
                XCTAssertEqual(path, config)
                if fault == "unknown" { throw POSIXError(.EIO) }
                if fault == "replaced" { try writePrivateFile(Data("replacement".utf8), to: path) }
                return fault == "launching"
            }
            XCTAssertThrowsError(try checking.removeStoppedSnapshotConfiguration(), fault)
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), fault == "replaced" ? "replacement" : "original")
        }
        for path in [stack.layout.pid(stack.snapshotDatabaseService), stack.layout.record(stack.snapshotDatabaseService),
                     stack.layout.state.appending(path: ".full-db-lease")] {
            try writePrivateFile(Data(), to: path)
            XCTAssertThrowsError(try stack.removeStoppedSnapshotConfiguration())
            XCTAssertFalse(entryIsMissing(config))
            try fs.removeItem(at: path)
        }
        try stack.removeStoppedSnapshotConfiguration()
        XCTAssertTrue(entryIsMissing(config))
    }
    #endif

    func testReviewRefusesLongSocketWithShorterFolderGuidance() throws {
        let (stack, _) = try cleanFixture(local: String(repeating: "長", count: 38))
        let path = stack.layout.socket(stack.snapshotDatabaseService).path
        XCTAssertGreaterThan(path.utf8CString.count, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        let config = stack.layout.config.appending(path: "my-save.cnf")
        try writePrivateFile(Data(), to: config)
        XCTAssertThrowsError(try stack.requireSnapshotStopped())
        let option = try stack.reviewRecreation(id: "demo").optionA
        XCTAssertFalse(option.eligible)
        for (language, word) in [("ja", "短い"), ("en", "shorter")] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertTrue(option.reasons.contains { $0.guidance.contains(word) })
            }
        }
        XCTAssertFalse(entryIsMissing(config))
    }

    func testUnrelatedRedmineRowAndLegacyFolderAllowBothChoices() throws {
        let (stack, store) = try cleanFixture()
        var site = store.site
        site.createdFolder = true
        let recorded = Data(#"{"device":123,"inode":456,"birthSeconds":789,"birthNanoseconds":12}"#.utf8)
        site.folderIdentity = try JSONDecoder().decode(FolderIdentity.self, from: recorded)
        let peer = Site(id: "peer", name: "Peer", path: "peer", kind: .staticSite, database: nil)
        let foreign = #"{"id":"other","kind":"redmine","database":"lw_other","path":"other","redmine":{"format":1}}"#
        let bytes = try Data("[".utf8) + SiteRegistry.registration(for: site) + Data(",".utf8)
            + SiteRegistry.registration(for: peer) + Data(",\(foreign)]".utf8)
        try bytes.write(to: store.settings.sites)
        let review = try stack.reviewRecreation(id: "demo")
        XCTAssertEqual(review.comparison.localCreationID, old)
        XCTAssertEqual(review.comparison.sharedCreationID, new)
        XCTAssertEqual(review.optionA.reasons, [], "A \(review.optionA.reasons)")
        XCTAssertEqual(review.optionB.reasons, [], "B \(review.optionB.reasons)")
        guard let token = review.token else { return }
        let facts = try token.consume()
        XCTAssertEqual(facts.registrySHA256, SiteBackupArchive.digest(bytes))
        var journal = try ResolutionJournal(facts, choice: .archiveAndUseNew, layout: stack.layout)
        XCTAssertEqual(try journal.store(stack).site, site)
        // A resume can accept a freshly reviewed registry digest, never a new owner of the schema.
        let conflicting = Data(String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "lw_other", with: "LW_DEMO").utf8)
        try conflicting.write(to: store.settings.sites)
        journal.registrySHA256 = SiteBackupArchive.digest(conflicting)
        XCTAssertThrowsError(try journal.store(stack)) {
            XCTAssertEqual($0 as? ResolutionFailureKind, .reviewChanged)
        }
    }

    func testUnsupportedRowsReserveBothSchemasAndPathComponents() throws {
        let (stack, store) = try fixture()
        let site = Site(id: "demo", name: "Demo", path: "group/demo", kind: .php,
                        database: "lw_demo", php: "8.3", creationId: new)
        var state = try store.state()
        state.database = "lw_earlier"
        try encode(state, to: store.stateFile)
        let target = try configurationObject(SiteRegistry.registration(for: site))
        let row: [String: Any] = ["id": "other", "kind": "redmine", "path": "group/demo2", "database": NSNull()]
        func check(_ fields: [String: Any], _ reason: StartBlocker, line: UInt = #line) throws {
            var foreign = row
            for (key, value) in fields { foreign[key] = value }
            try JSONSerialization.data(withJSONObject: [target, foreign]).write(to: store.settings.sites)
            try deny(stack, reason, line: line)
        }
        for name in ["LW_Earlier", "lW_DeMo"] {
            try check(["database": name], .sharedDatabase)
            try check(["redmine": ["settings": [["schema": name]]]], .sharedDatabase)
        }
        try check(["id": "EARLIER"], .sharedDatabase)
        for path in ["group", "group/demo", "Group/DEMO/child"] {
            try check(["path": path], .sharedFolder("other"))
        }
        try check(["database": 7], .unrecognizedRegistration("other"))
        try check(["path": NSNull()], .unrecognizedRegistration("other"))
        var missing = row
        missing.removeValue(forKey: "database")
        try JSONSerialization.data(withJSONObject: [target, missing]).write(to: store.settings.sites)
        try deny(stack, .unrecognizedRegistration("other"))
        try JSONSerialization.data(withJSONObject: [target, row]).write(to: store.settings.sites)
        XCTAssertEqual(try stack.reviewRecreation(id: "demo").optionA.reasons, [.unregisteredDatadir])
    }

    func testRegistryChangesAndFolderReplacementInvalidateConfirmation() throws {
        let (stack, store) = try cleanFixture()
        let file = store.settings.sites
        let original = try Data(contentsOf: file)
        let target = String(decoding: try SiteRegistry.registration(for: store.site), as: UTF8.self)
        for invalid in ["[]", "[\(target),\(target)]",
                        #"[\#(target),{"id":"other","kind":"redmine","path":"other","database":null,"data":{"key":1,"k\u0065y":2}}]"#] {
            try Data(invalid.utf8).write(to: file)
            XCTAssertThrowsError(try stack.reviewRecreation(id: "demo")) {
                XCTAssertEqual($0 as? StartBlocker, .registrationChanged)
            }
        }
        try original.write(to: file)
        for replacement in [original + Data([10]), Data("[\(target.dropLast()),\"extra\":true}]".utf8)] {
            let review = try stack.reviewRecreation(id: "demo")
            XCTAssertTrue(review.confirmed)
            try replacement.write(to: file)
            XCTAssertThrowsError(try stack.resolveRecreation(review: review, choice: .archiveAndUseNew)) {
                XCTAssertEqual(($0 as? ResolutionFailure)?.kind, .reviewChanged)
            }
            try original.write(to: file)
        }
        let review = try stack.reviewRecreation(id: "demo")
        XCTAssertTrue(review.confirmed)
        let folder = store.settings.htdocs.appending(path: "demo")
        try fs.moveItem(at: folder, to: store.settings.htdocs.appending(path: "previous"))
        try directory(folder)
        XCTAssertThrowsError(try stack.resolveRecreation(review: review, choice: .deleteAndUseNew)) {
            XCTAssertEqual(($0 as? ResolutionFailure)?.kind, .reviewChanged)
        }
        XCTAssertTrue(try stack.unresolvedResolutions().isEmpty)
    }

    func testCleanReviewAndEachOptionBRiskWithoutLiveServices() throws {
        let (stack, store) = try cleanFixture()
        let settings = store.settings
        let layout = stack.layout
        let connection = siteConfig("demo", layout: layout)
        let clean = try stack.reviewRecreation(id: "demo")
        XCTAssertTrue(clean.optionA.eligible, "\(clean.optionA.reasons)")
        XCTAssertTrue(clean.optionB.eligible, "\(clean.optionB.reasons)")
        let token = try XCTUnwrap(clean.token)
        let facts = try token.consume()
        XCTAssertThrowsError(try token.consume())
        XCTAssertEqual(facts.localCreationID, old)
        XCTAssertEqual(facts.sharedCreationID, new)
        XCTAssertEqual(facts.rowSHA256, try SiteBackupArchive.digest(SiteRegistry(settings).registration(at: 0)))
        XCTAssertEqual(facts.headID, "after")
        XCTAssertEqual(facts.manifestSHA256, try fileDigest(store.folder.appending(path: "after.json")).sha256)
        XCTAssertTrue(try facts.plan.matches(stack.localArchivePlan(id: "demo")))
        let original = try store.state()
        func onlyA(_ state: GenerationState, _ reason: StartBlocker, retry: Bool = false, line: UInt = #line) throws {
            try encode(state, to: store.stateFile)
            let review = try stack.reviewRecreation(id: "demo", retryingSave: retry)
            XCTAssertTrue(review.optionA.eligible, "\(review.optionA.reasons)", line: line)
            XCTAssertEqual(review.optionB.reasons, [reason], line: line)
            let token = try XCTUnwrap(review.token)
            token.discard()
            XCTAssertThrowsError(try token.consume())
        }
        var state = original
        state.unsaved = true
        try onlyA(state, .unsaved)
        state = original
        state.pending = try pair(UUID().uuidString, in: layout.staging, creation: old, parent: state.generation)
        try onlyA(state, .pendingDump)
        for corrupt in [true, false] {
            state.pending = try pair(UUID().uuidString.lowercased(), in: layout.staging, creation: old,
                                     parent: state.generation, payload: corrupt ? "-- Dump completed\n" : "SELECT 1;\n",
                                     corrupt: corrupt)
            try encode(state, to: store.stateFile)
            XCTAssertTrue(store.pendingIsVerified(state))
            try deny(stack, .invalidPending)
        }
        state = original
        state.pendingWhilePublished = true
        try onlyA(state, .pendingWhilePublished)
        state = original
        state.selectedHistory = "reviewed"
        try onlyA(state, .branchChoice)
        try onlyA(original, .saveFailure, retry: true)
        var fields = try configurationObject(at: store.stateFile)
        fields.removeValue(forKey: "unsaved")
        try JSONSerialization.data(withJSONObject: fields).write(to: store.stateFile)
        let passive = try dashboard(stack)
        XCTAssertEqual(passive.startBlocker, mismatch)
        XCTAssertTrue(passive.secondaryBlockers.contains(.unknownSaveState))
        XCTAssertNil(passive.comparison?.unsaved)
        let unknown = try stack.reviewRecreation(id: "demo")
        XCTAssertNil(unknown.comparison.unsaved)
        XCTAssertTrue(unknown.optionA.eligible)
        XCTAssertEqual(unknown.optionB.reasons, [.unknownSaveState])
        var publication = PublishedSites()
        publication.errors["demo"] = "legacy error"
        try encode(publication, to: stack.publicationFile)
        try onlyA(original, .unknownSaveState)
        publication.errorMessages = ["demo": StoredMessage(SaveFailure.key, "retry")]
        try encode(publication, to: stack.publicationFile)
        try onlyA(original, .unknownSaveState)
        publication.setSaveError(.text("retry"), for: "demo")
        try encode(publication, to: stack.publicationFile)
        try onlyA(original, .saveFailure)
        let changed = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_new", php: "8.3", creationId: new)
        try encode([changed], to: settings.sites)
        try pair("after", in: store.folder, creation: new, schema: "lw_new")
        try deny(stack, .sharedDatabase)
        try save("invalid", to: connection)
        try deny(stack, .invalidConnection)
    }
}
