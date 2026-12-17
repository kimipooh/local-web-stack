import Darwin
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
        let ports = (UInt16(48450)...48500).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
        var available = ports.makeIterator()
        try stack.setPorts(site: XCTUnwrap(available.next()), health: XCTUnwrap(available.next()))
        try body(stack, stack.settings(), php)
    }

    func testServiceFixtureChoosesAvailablePorts() throws {
        try withServiceFixture { _, settings, _ in
            XCTAssertNotEqual(settings.sitePort, settings.healthPort)
            for port in [settings.sitePort, settings.healthPort] {
                guard (48450...48500).contains(port) else { return XCTFail("Outside the fixture port range") }
                try Endpoint.tcp(port).checkUnused()
            }
        }
    }

    func testBackupChecksTargetBeforeMaintenanceEvenWhenOffline() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: "demo")
            var target = store.site
            target.creationId = UUID()
            try encode([target], to: settings.sites)
            for serving in [true, false] {
                if !serving { try stack.stop() }
                var began = false
                XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, begin: { began = true }) {}) {
                    XCTAssertTrue($0.localizedDescription.contains("demo"))
                }
                XCTAssertFalse(began)
            }
        }
    }

    func testBackupRepublishesOnlyMatchingOwnersAfterBody() throws {
        for failed in [false, true] {
            try withServiceFixture { stack, settings, php in
                let store = try makeSaveSite(stack, settings: settings, php: php)
                try stack.createSite(id: "plain", kind: .staticSite)
                try stack.start(site: "demo")
                try stack.start(site: "plain")
                let target = try failed ? store.site : stack.reviewBackupSite("plain").site
                let run = BackupRun(.init())
                // Change ownership after preflight, even if Apache draining itself fails.
                XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, run: run, begin: {
                    var state = try store.state()
                    state.creationId = UUID()
                    try encode(state, to: store.stateFile)
                }) {
                    if failed { throw POSIXError(.EIO) }
                }) {
                    XCTAssertTrue($0.localizedDescription.contains("demo"))
                    XCTAssertTrue(run.failure($0).safeDetail.contains("demo"))
                }
                XCTAssertEqual(try stack.publicationState().sites, ["plain"])
                let config = try String(contentsOf: stack.layout.apache, encoding: .utf8)
                XCTAssertFalse(config.contains(settings.htdocs.appending(path: "demo").path))
                XCTAssertTrue(config.contains(settings.htdocs.appending(path: "plain").path))
            }
        }
    }

    func testBackupRefusesRecreatedPeerBeforeMaintenance() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "plain", kind: .staticSite)
            try stack.start(site: "demo")
            try stack.start(site: "plain")
            let plain = try stack.reviewBackupSite("plain").site
            var peer = store.site
            peer.creationId = UUID()
            try encode([peer, plain], to: settings.sites)
            let publication = try Data(contentsOf: stack.publicationFile)
            var began = false
            XCTAssertThrowsError(try stack.withBackupMaintenance(plain, settings: settings, begin: { began = true }) {}) {
                XCTAssertTrue($0.localizedDescription.contains("demo"))
                XCTAssertTrue(BackupFailure.safeMessage($0)?.display.contains("demo") == true)
            }
            XCTAssertFalse(began)
            XCTAssertEqual(try Data(contentsOf: stack.publicationFile), publication)
        }
    }

    private func assertPublished(_ ids: Set<String>, stack: LocalStack, settings: Settings,
                                 paths: [String], line: UInt = #line) throws {
        XCTAssertNotNil(owned(readRecord("apache", stack.layout)), line: line)
        XCTAssertEqual(try stack.publicationState().sites, ids, line: line)
        let config = try String(contentsOf: stack.layout.apache, encoding: .utf8)
        for path in paths {
            XCTAssertEqual(config.contains(settings.htdocs.appending(path: path).path), ids.contains(path), path, line: line)
        }
    }

    func testMaintenanceRejectsReplacedFolderEvenAfterFailure() throws {
        try withServiceFixture { stack, settings, php in
            let demo = try makeSaveSite(stack, settings: settings, php: php).site
            try stack.createSite(id: "plain", kind: .staticSite)
            try stack.start()
            let folder = settings.htdocs.appending(path: "demo")
            XCTAssertThrowsError(try stack.withBackupMaintenance(demo, settings: settings, begin: {
                try fs.moveItem(at: folder, to: settings.sharedRoot.appending(path: "old"))
                try directory(folder)
            }) { throw POSIXError(.EIO) }) {
                XCTAssertTrue($0.localizedDescription.contains("demo"))
            }
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
        }
    }

    func testMaintenanceExcludesChangedPeerAndRejectedTarget() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "peer", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            let target = try stack.reviewBackupSite("demo").site
            let run = BackupRun(.init(progress: { event in
                guard event.phase == .admission else { return }
                do {
                    var sites = try SiteRegistry(settings).sites
                    let index = try XCTUnwrap(sites.firstIndex { $0.id == "peer" })
                    sites[index].creationId = UUID()
                    try encode(sites, to: settings.sites)
                    try save("php_flag display_errors on", to: settings.htdocs.appending(path: "demo/.htaccess"))
                } catch { XCTFail(error.localizedDescription) }
            }))
            XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, run: run, begin: {}) {}) {
                XCTAssertTrue(run.failure($0).safeDetail.contains("peer"))
            }
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "peer", "plain"])
            XCTAssertEqual(try stack.dashboard()?.sites.filter(\.published).map(\.id), ["plain"])
        }
    }

    func testMaintenanceRejectsSymlinkMissingAndMovedRegistration() throws {
        try withServiceFixture { stack, settings, _ in
            let ids = ["demo", "link", "gone", "moved", "plain"]
            for id in ids { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            let target = try stack.reviewBackupSite("demo").site
            let run = BackupRun(.init(progress: { event in
                guard event.phase == .admission else { return }
                do {
                    var sites = try SiteRegistry(settings).sites
                    let index = try XCTUnwrap(sites.firstIndex { $0.id == "moved" })
                    sites[index] = Site(id: "moved", name: "moved", path: "new", kind: .staticSite,
                                        database: nil, creationId: sites[index].creationId)
                    try directory(settings.htdocs.appending(path: "new"))
                    try encode(sites, to: settings.sites)
                    let link = settings.htdocs.appending(path: "link")
                    let old = settings.sharedRoot.appending(path: "original")
                    try fs.moveItem(at: link, to: old)
                    try fs.createSymbolicLink(at: link, withDestinationURL: old)
                    try fs.moveItem(at: settings.htdocs.appending(path: "gone"), to: settings.sharedRoot.appending(path: "gone"))
                } catch { XCTFail(error.localizedDescription) }
            }))
            XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, run: run, begin: {}) {}) {
                let detail = run.failure($0).safeDetail
                for id in ["link", "gone", "moved"] { XCTAssertTrue(detail.contains(id), detail) }
            }
            try assertPublished(["demo", "plain"], stack: stack, settings: settings, paths: ids + ["new"])
            let dashboard = try XCTUnwrap(stack.dashboard())
            XCTAssertEqual(Set(dashboard.sites.filter(\.published).map(\.id)), ["demo", "plain"])
            XCTAssertFalse(dashboard.recoveryProblems.isEmpty)
            XCTAssertThrowsError(try SiteRegistry(settings))
        }
    }

    func testMaintenanceKeepsVerifiedBackupWhenFolderChangesAtAdmission() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            _ = try stack.performBackup(.createVault)
            let target = try stack.reviewBackupSite("demo")
            // A sandbox can prohibit /bin/ps. In that environment also prove
            // capture is refused while serving, then exercise the same admission
            // failure with an actual receipt from a quiescent capture.
            let census = command(URL(fileURLWithPath: "/bin/ps"), ["-p", String(getpid())]).ok
            if census { try stack.start() }
            guard case .captured(let first, _, _) = try stack.performBackup(.create(target)) else { return XCTFail() }
            if !census {
                try stack.start()
                XCTAssertThrowsError(try stack.performBackup(.create(target))) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind, .maintenance)
                    XCTAssertNil(($0 as? BackupFailure)?.committed.captured)
                }
            }
            try assertPublished(["demo", "plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
            let context = BackupContext(progress: { event in
                guard event.phase == .admission else { return }
                do {
                    try fs.moveItem(at: target.location, to: settings.sharedRoot.appending(path: "original"))
                    try directory(target.location)
                } catch { XCTFail(error.localizedDescription) }
            })
            var failure: BackupFailure?
            if census {
                XCTAssertThrowsError(try stack.performBackup(.create(target), context: context)) { failure = $0 as? BackupFailure }
            } else {
                _ = try stack.stop()
                let run = BackupRun(context)
                let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false, mode: .openExisting)
                _ = try stack.captureBackup(target.site, settings: settings, vault: vault, db: nil, purpose: "manual",
                                            run: run, capture: target)
                try stack.start()
                XCTAssertThrowsError(try stack.withBackupMaintenance(target.site, settings: settings, run: run, begin: {}) {}) {
                    failure = run.failure($0)
                }
            }
            XCTAssertEqual(failure?.cleanup.admission, .failed)
            XCTAssertTrue(failure?.safeDetail.contains("demo") == true)
            let saved = try XCTUnwrap(failure?.committed.captured)
            XCTAssertNotEqual(saved.generation, first.generation)
            for receipt in [first, saved] { _ = try stack.siteBackup(action: "verify", generation: receipt.generation) }
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
        }
    }

    func testMaintenanceStopsApacheIfVerifiedSubsetCannotBeApplied() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "peer", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            let target = try stack.reviewBackupSite("demo").site
            let run = BackupRun(.init(progress: { event in
                guard event.phase == .admission else { return }
                do {
                    try fs.moveItem(at: settings.htdocs.appending(path: "peer"), to: settings.sharedRoot.appending(path: "old"))
                    try save("InvalidDirective", to: stack.layout.config.appending(path: "shared-apache.conf"))
                } catch { XCTFail(error.localizedDescription) }
            }))
            XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, run: run, begin: {}) {}) {
                XCTAssertTrue(run.failure($0).safeDetail.contains("peer"))
            }
            XCTAssertNil(owned(readRecord("apache", stack.layout)))
            XCTAssertTrue(try stack.publicationState().sites.isEmpty)
            XCTAssertTrue(entryIsMissing(stack.layout.apache))
            XCTAssertTrue(try stack.dashboard()?.sites.allSatisfy { !$0.published } == true)
        }
    }

    func testPublishedCommitFailureDoesNotRollbackToExcludedPeer() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            var sites = try SiteRegistry(settings).sites
            let index = try XCTUnwrap(sites.firstIndex { $0.id == "demo" })
            sites[index] = Site(id: "demo", name: "demo", path: "new", kind: .staticSite, database: nil,
                                creationId: sites[index].creationId)
            try directory(settings.htdocs.appending(path: "new"))
            try encode(sites, to: settings.sites)
            var started: [String] = []
            var reachedCommit = false
            XCTAssertThrowsError(try stack.applyPublication(stack.publicationState(), sites: sites, settings: settings,
                                                           available: [:], started: &started, beforeCommit: {
                reachedCommit = true
                throw POSIXError(.EIO)
            }))
            XCTAssertTrue(reachedCommit)
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "new", "plain"])
        }
    }

    #if DEBUG
    func testRejectedHtaccessStartCannotRestorePreviousConfigOnCommitFailure() throws {
        try withServiceFixture { original, settings, _ in
            for id in ["demo", "plain"] { try original.createSite(id: id, kind: .staticSite) }
            try original.start()
            let child = settings.htdocs.appending(path: "demo/child")
            try directory(child)
            try save("php_flag display_errors on", to: child.appending(path: ".htaccess"))
            var stack = original
            stack.publicationCommitCheck = {
                let config = try String(contentsOf: original.layout.apache, encoding: .utf8)
                XCTAssertFalse(config.contains(settings.htdocs.appending(path: "demo").path))
                throw POSIXError(.EIO)
            }
            XCTAssertThrowsError(try stack.start(site: "demo"))
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
            XCTAssertNotNil(try stack.publicationState().htaccessProblems?["demo"])
        }
    }
    #endif

    func testRejectedStartStopsApacheOnRegistryReloadFailure() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            var active = try stack.publicationState()
            let sites = try SiteRegistry(settings).sites
            active.sites.remove("demo")
            let saved = try Data(contentsOf: settings.sites)
            defer { try? saved.write(to: settings.sites, options: .atomic) }
            try save("[", to: settings.sites)
            var started = [String]()
            XCTAssertThrowsError(try stack.applyPublication(active, sites: sites, settings: settings, available: [:],
                                                           started: &started, rejectedStart: true))
            XCTAssertNil(owned(readRecord("apache", stack.layout)))
            XCTAssertTrue(try stack.publicationState().sites.isEmpty)
            XCTAssertTrue(entryIsMissing(stack.layout.apache))
        }
    }

    #if DEBUG
    func testMaintenanceSingleFileRestorePreservesSyncedReplacement() throws {
        for afterCheck in [false, true] {
            try withServiceFixture { original, settings, php in
                var stack = original
                let file = settings.htdocs.appending(path: "demo.php")
                try save("original", to: file)
                try stack.addSite(id: "demo", path: "demo.php", kind: .php, php: php, database: false)
                _ = try stack.performBackup(.createVault)
                guard case .captured(let saved, _, _) = try stack.performBackup(.create(stack.reviewBackupSite("demo")))
                else { return XCTFail() }
                try save("later", to: file)
                try stack.start()
                let request = BackupRequest.restore(try stack.reviewBackupSite("demo"), saved, confirmSharedFiles: true)
                let incoming = settings.sharedRoot.appending(path: "incoming")
                try save("synced", to: incoming)
                let identity = try MaintenanceFile(incoming)
                let context = BackupContext(progress: { event in
                    if !afterCheck, event.phase == .switchingFiles, event.count == 0, event.totalCount == 1 {
                        XCTAssertEqual(rename(incoming.path, file.path), 0)
                    }
                })
                stack.backupCheckpoint = { phase in
                    if afterCheck, phase == "before-single-file-swap" {
                        XCTAssertEqual(rename(incoming.path, file.path), 0)
                    }
                }
                XCTAssertThrowsError(try stack.performBackup(request, context: context)) {
                    let failure = $0 as? BackupFailure
                    XCTAssertEqual(failure?.kind, .identityChanged)
                    XCTAssertEqual(failure?.cleanup.admission, .failed)
                    XCTAssertNotNil(failure?.cleanup.retained)
                }
                XCTAssertFalse(try stack.publicationState().sites.contains("demo"))
                XCTAssertFalse(try String(contentsOf: stack.layout.apache, encoding: .utf8).contains(file.path))
                let record = try stack.backupJournal("demo")
                guard !entryIsMissing(record) else { return XCTFail("Restore journal removed") }
                let journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: record)
                let work = stack.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
                let retained = afterCheck ? work.appending(path: "materialized/site") : file
                XCTAssertFalse(entryIsMissing(work))
                XCTAssertEqual(try MaintenanceFile(retained), identity)
                XCTAssertEqual(try String(contentsOf: retained, encoding: .utf8), "synced")
                XCTAssertThrowsError(try original.siteBackup(action: "restore", site: "demo",
                                                            confirmSharedFiles: true, recovery: "rollback"))
                XCTAssertEqual(try MaintenanceFile(retained), identity)
            }
        }
    }
    #endif

    func testMaintenanceSingleFileRestoreAcceptsInstalledInode() throws {
        try withServiceFixture { stack, settings, php in
            let file = settings.htdocs.appending(path: "demo.php")
            try save("original", to: file)
            try stack.addSite(id: "demo", path: "demo.php", kind: .php, php: php, database: false)
            _ = try stack.performBackup(.createVault)
            guard case .captured(let saved, _, _) = try stack.performBackup(.create(stack.reviewBackupSite("demo")))
            else { return XCTFail() }
            try save("later", to: file)
            let before = try BackupFileStamp(file)
            let census = command(URL(fileURLWithPath: "/bin/ps"), ["-p", String(getpid())]).ok
            if census { try stack.start() }
            let request = BackupRequest.restore(try stack.reviewBackupSite("demo"), saved, confirmSharedFiles: true)
            guard case .restored(.restored, _, .completed) = try stack.performBackup(request) else { return XCTFail() }
            XCTAssertNotEqual(try BackupFileStamp(file).inode, before.inode)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
            if !census { try stack.start() }
            XCTAssertEqual(try stack.publicationState().sites, ["demo"])
            XCTAssertNotNil(owned(readRecord("apache", stack.layout)))
        }
    }

    func testPublishedRegistrationSurvivesSyncButRequiresExplicitStartAfterRecreation() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "plain", "gone"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            let folder = settings.htdocs.appending(path: "demo")
            try fs.moveItem(at: folder, to: settings.sharedRoot.appending(path: "old"))
            try directory(folder)
            let reopened = LocalStack(home: stack.home)
            try reopened.start(site: "plain")
            try assertPublished(["demo", "plain", "gone"], stack: reopened, settings: settings, paths: ["demo", "plain", "gone"])
            var sites = try SiteRegistry(settings).sites.filter { $0.id != "gone" }
            let index = try XCTUnwrap(sites.firstIndex { $0.id == "demo" })
            sites[index].creationId = UUID()
            try encode(sites, to: settings.sites)
            XCTAssertThrowsError(try reopened.start(site: "plain")) {
                XCTAssertTrue($0.localizedDescription.contains("demo"))
                XCTAssertTrue($0.localizedDescription.contains("gone"))
            }
            try assertPublished(["plain"], stack: reopened, settings: settings, paths: ["demo", "plain", "gone"])
            try reopened.start(site: "demo")
            try assertPublished(["demo", "plain"], stack: reopened, settings: settings, paths: ["demo", "plain"])
        }
    }

    func testPublishedLegacyAdoptionAndBackupRejectsRecreatedPeer() throws {
        try withServiceFixture { stack, settings, _ in
            for id in ["demo", "plain"] { try stack.createSite(id: id, kind: .staticSite) }
            try stack.start()
            try save(#"{"sites":["demo","plain"],"errors":{}}"#, to: stack.publicationFile)
            try stack.start(site: "plain")
            try assertPublished(["demo", "plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
            struct Legacy: Decodable { let sites: Set<String>; let errors: [String: String] }
            XCTAssertEqual(try decode(Legacy.self, from: stack.publicationFile).sites, ["demo", "plain"])
            var sites = try SiteRegistry(settings).sites
            let index = try XCTUnwrap(sites.firstIndex { $0.id == "demo" })
            let file = try String(contentsOf: stack.publicationFile, encoding: .utf8)
            XCTAssertTrue(file.contains(try XCTUnwrap(sites[index].creationId).uuidString))
            XCTAssertFalse(file.contains("inode"))
            sites[index].creationId = UUID()
            try encode(sites, to: settings.sites)
            let target = try stack.reviewBackupSite("plain").site
            XCTAssertThrowsError(try stack.withBackupMaintenance(target, settings: settings, begin: {}) {}) {
                XCTAssertTrue($0.localizedDescription.contains("demo"))
            }
            try assertPublished(["plain"], stack: stack, settings: settings, paths: ["demo", "plain"])
        }
    }

    func testBatchSaveSkipsOnlyFullRestoreAndReportsIt() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "peer", kind: .php, php: php, database: true)
            let peer = try XCTUnwrap(stack.readSites(settings).first { $0.id == "peer" })
            let other = GenerationStore(site: peer, settings: settings, layout: stack.layout)
            try stack.start(site: "demo")
            try stack.stop()
            let state = try Data(contentsOf: store.stateFile)
            try writePrivateFile(Data(), to: stack.backupJournal("demo"))
            XCTAssertThrowsError(try stack.save(site: "demo"))
            for mode in ["quit", "stop", "save"] {
                let before = try other.scan().heads
                try stack.start(site: "peer")
                _ = try Database(settings: settings, layout: stack.layout).serverValue(
                    "CREATE TABLE lw_peer.marker_\(mode) (n INT)")
                let text: String
                if mode == "save" { text = try stack.save().joined() }
                else {
                    let report = try mode == "quit" ? stack.shutDown(saveChanges: true) : stack.stopAndSave()
                    XCTAssertTrue(report.requiresAttention)
                    text = try XCTUnwrap(report.text)
                }
                XCTAssertTrue(text.contains("demo") && text.contains(coreText("backupRecovery.pending")))
                XCTAssertNotEqual(try other.scan().heads, before)
                XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
                XCTAssertTrue(try store.state().unsaved)
            }
        }
    }

    func testQuitKeepsOnlyInterruptedOwnersManagedWriteMarker() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "peer", kind: .php, php: php, database: true)
            try stack.start()
            try stack.setDatabaseAdminPassword(password: randomSecret())
            let marks = try stack.databaseSaveRegistrations()
            XCTAssertEqual(marks.count, 2)
            let state = try Data(contentsOf: store.stateFile)
            let site = store.site
            let journal = BackupRestoreJournal(site: site, parent: try FolderIdentity(settings.htdocs),
                folder: site.folderIdentity, vault: UUID(), candidate: UUID(), before: UUID(), workID: UUID(),
                state: nil, rollingBack: false, phase: "quiescing")
            try writePrivateFile(backupJSON(journal), to: stack.backupJournal(site.id))
            XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").state, .unverified)
            let report = try stack.shutDown(saveChanges: true)
            XCTAssertTrue(report.requiresAttention)
            XCTAssertEqual(try stack.databaseSaveRegistrations(), marks.filter { $0.key == "lw_demo" })
            XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
        }
    }

    func testQuitReleasesOnlyVerifiedBackupSnapshotAndSavesPeer() throws {
        struct Lease: Encodable {
            let service: String
            let process: ProcessIdentity
            let directory: DatabaseDirectoryRegistration
        }
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "peer", kind: .php, php: php, database: true)
            let peer = try XCTUnwrap(stack.readSites(settings).first { $0.id == "peer" })
            let layout = stack.layout
            let other = GenerationStore(site: peer, settings: settings, layout: layout)
            try stack.start()
            try stack.setDatabaseAdminPassword(password: randomSecret())
            let marks = try stack.databaseSaveRegistrations()
            XCTAssertEqual(marks.count, 2)
            _ = try Database(settings: settings, layout: layout).serverValue(
                "CREATE TABLE lw_peer.marker (n INT); INSERT INTO lw_peer.marker VALUES (1842)")
            try stack.stop()
            let state = try Data(contentsOf: store.stateFile)
            XCTAssertTrue(try store.state().unsaved)
            let journal = BackupRestoreJournal(site: store.site, parent: try FolderIdentity(settings.htdocs),
                folder: store.site.folderIdentity, vault: UUID(), candidate: UUID(), before: UUID(), workID: UUID(),
                state: nil, rollingBack: false, phase: "quiescing")
            let recovery = try stack.backupJournal(store.site.id)
            let saved = try backupJSON(journal)
            try writePrivateFile(saved, to: recovery)
            let service = stack.snapshotDatabaseService
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: layout, service: service),
                                    started: &started, purpose: .saveExisting)
            let child = try XCTUnwrap(owned(stack.verifiedStopRecord(service)))
            let lease = layout.state.appending(path: ".full-db-lease")
            let config = layout.config.appending(path: "my-save.cnf")
            let directory = try DatabaseDirectoryRegistration(layout: layout, settings: settings)
            let good = try backupJSON(Lease(service: service, process: child, directory: directory))
            for fault in ["missing", "malformed", "normal", "pid", "unknown", "local", "shared", "data"] {
                var fields = try configurationObject(good)
                switch fault {
                case "missing": break
                case "malformed": try writePrivateFile(Data(), to: lease)
                case "normal":
                    fields["service"] = "mariadb"
                    try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: lease)
                case "pid", "unknown":
                    let other = try fault == "pid" ? XCTUnwrap(identity(getpid())) :
                        ProcessIdentity(pid: child.pid, start: 0, executable: child.executable)
                    try writePrivateFile(backupJSON(Lease(service: service, process: other, directory: directory)), to: lease)
                default:
                    var dirs = try XCTUnwrap(fields["directory"] as? [String: Any])
                    dirs[fault] = dirs[fault == "data" ? "shared" : "data"]
                    fields["directory"] = dirs
                    try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: lease)
                }
                let prior = try DeletionRecord.hash(lease)
                XCTAssertThrowsError(try stack.shutDown(saveChanges: true), fault)
                XCTAssertEqual(try DeletionRecord.hash(lease), prior, fault)
                XCTAssertEqual(owned(readRecord(service, layout)), child, fault)
                XCTAssertFalse(entryIsMissing(config))
                XCTAssertEqual(try stack.databaseSaveRegistrations(), marks)
            }
            try writePrivateFile(good, to: lease)
            let report = try stack.shutDown(saveChanges: true)
            XCTAssertTrue(report.requiresAttention)
            XCTAssertEqual(serviceProcessState(child), .stopped)
            for file in [lease, config, layout.pid(service), layout.record(service)] { XCTAssertTrue(entryIsMissing(file)) }
            XCTAssertEqual(try Data(contentsOf: recovery), saved)
            XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
            XCTAssertEqual(try stack.databaseSaveRegistrations(), marks.filter { $0.key == "lw_demo" })
            let head = try XCTUnwrap(other.scan().heads.first)
            XCTAssertEqual(try other.state().generation, head)
            let dump = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", other.archive(head).path])
            XCTAssertTrue(dump.ok && dump.text.contains("(1842)"))
        }
    }

    func testRunningLegacyDatabaseRegistersBeforeAdminWrites() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            let directory = try FolderIdentity(stack.layout.data)
            try fs.removeItem(at: stack.databaseRegistrationFile)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            try stack.requireRegisteredDatabase(settings)
            XCTAssertTrue(try stack.hasManagedSaveCandidate(store.site))
            try stack.stop()
            try stack.start(site: store.site.id)
            XCTAssertEqual(try FolderIdentity(stack.layout.data), directory)
            XCTAssertTrue(try Database(settings: settings, layout: stack.layout).contains(store.site))
        }
    }

    func testStartingAndStoppingStaticSitePreservesDatabaseSiteServices() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "plain", kind: .staticSite)
            try stack.stop()
            try stack.start(site: "plain")
            XCTAssertNil(owned(readRecord("mariadb", stack.layout)))
            XCTAssertNil(owned(readRecord("php-fpm-\(php)", stack.layout)))
            try stack.start(site: store.site.id)
            let database = try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
            let pool = try XCTUnwrap(owned(readRecord("php-fpm-\(php)", stack.layout)))
            _ = try stack.save(site: "plain")
            try stack.start(site: "plain")
            XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), database)
            XCTAssertEqual(owned(readRecord("php-fpm-\(php)", stack.layout)), pool)
            XCTAssertTrue(try store.state().unsaved)
        }
    }

    func testManagedDatabasePreservesStoppedSchemaUntilQuiescedQuit() throws {
        try withServiceFixture { stack, settings, php in
            defer { try? stack.stopDatabaseAdmin(); try? stack.stopDatabaseService(target: "stack") }
            let active = try makeSaveSite(stack, settings: settings, php: php)
            try stack.createSite(id: "second", kind: .php, php: php, database: true)
            let second = try XCTUnwrap(stack.readSites(settings).first { $0.id == "second" })
            let store = GenerationStore(site: second, settings: settings, layout: stack.layout)
            try stack.start(site: active.site.id)
            let password = randomSecret()
            try stack.setDatabaseAdminPassword(password: password)
            let utility = try XCTUnwrap(Discovery.php(in: settings.brewPrefix).first { $0.series == php }?.cli)
            func adminWrite(_ sql: String) throws -> Bool {
                let input = try JSONEncoder().encode([stack.layout.socket("mariadb").path, password, sql])
                return try command(utility, ["-n", "-r", """
                    mysqli_report(MYSQLI_REPORT_OFF);
                    [$sock,$pass,$sql] = json_decode(stream_get_contents(STDIN), true);
                    $db = mysqli_connect("localhost","_lws_db_admin",$pass,"lw_second",0,$sock);
                    if (!$db) exit(2);
                    mysqli_query($db,"SET SESSION lock_wait_timeout=1");
                    if (!mysqli_query($db,"SELECT 1")) exit(3);
                    if (mysqli_query($db,$sql)) exit(0);
                    exit(mysqli_errno($db) === 1205 ? 1 : 4);
                    """], input: String(decoding: input, as: UTF8.self)).checkedWrite()
            }
            XCTAssertTrue(try adminWrite("CREATE TABLE admin_marker (n INT)"))
            try stack.startDatabaseService(target: "stack")
            let held = try Data(contentsOf: stack.databaseHoldFile)
            try stack.startDatabaseService(target: "stack")
            XCTAssertEqual(try Data(contentsOf: stack.databaseHoldFile), held)
            XCTAssertThrowsError(try stack.stopDatabaseService(target: "stack"))
            XCTAssertThrowsError(try stack.deleteSite(id: second.id))
            try stack.stopAndSave()
            let first = try XCTUnwrap(store.state().generation)
            XCTAssertTrue(try adminWrite("INSERT INTO admin_marker VALUES (1840)"))
            XCTAssertNotNil(try stack.startHtdocs())
            XCTAssertNotNil(try stack.stop())
            let running = try stack.databaseServiceStatus(target: "stack")
            XCTAssertEqual(running.state, .running, running.reason ?? "")
            XCTAssertNil(running.stopBlock, running.users.joined(separator: ", "))
            let record = try XCTUnwrap(readRecord("mariadb", stack.layout))
            let process = try XCTUnwrap(owned(record))
            XCTAssertEqual(try stack.databaseHold()?.process, process)
            XCTAssertEqual(try stack.databaseHold()?.directory, try DatabaseDirectoryRegistration(layout: stack.layout, settings: settings))
            try requireServiceOrigin("mariadb", files: stack.layout, process: process)
            try requireDatabasePeer(stack.layout.socket("mariadb"), process: process)
            try stack.stopDatabaseService(target: "stack")
            XCTAssertFalse(try stack.databaseSaveRegistrations().isEmpty)
            try stack.startDatabaseService(target: "stack")
            var attempted = false
            var afterDump = false
            var beforeStop = false
            try stack.shutDown(saveChanges: true, afterDump: { _ in
                if !afterDump {
                    afterDump = true
                    XCTAssertEqual(try? adminWrite("INSERT INTO admin_marker VALUES (99999)"), false)
                }
            }) { phase in
                if case .saving = phase, !attempted {
                    attempted = true
                    XCTAssertFalse((try? adminWrite("INSERT INTO admin_marker VALUES (99999)")) ?? true)
                } else if case .stopping = phase {
                    beforeStop = true
                    XCTAssertEqual(try? adminWrite("INSERT INTO admin_marker VALUES (99999)"), false)
                }
            }
            XCTAssertTrue(attempted)
            XCTAssertTrue(afterDump && beforeStop)
            XCTAssertTrue(entryIsMissing(stack.layout.record("mariadb")))
            let last = try XCTUnwrap(store.state().generation)
            XCTAssertNotEqual(last, first)
            let dump = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", store.archive(last).path])
            XCTAssertTrue(dump.ok && dump.text.contains("(1840)") && !dump.text.contains("(99999)"))
            try stack.startDatabaseService(target: "stack")
            try stack.shutDown(saveChanges: true)
            XCTAssertEqual(try store.state().generation, last)
        }
    }

    func testSharedLockContentionReleasesSQLLockAndPreservesCandidate() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            _ = try stack.saveKeepingServices(site: store.site.id)
            let before = try store.scan().heads
            let marks = try stack.databaseSaveRegistrations()
            try writeMarker("changed", stack: stack, settings: settings)
            let fd = open(store.folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX), 0)
            let released = DispatchGroup()
            released.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                _ = flock(fd, LOCK_UN)
                released.leave()
            }
            defer { released.wait() }
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true))
            XCTAssertEqual(try store.scan().heads, before)
            XCTAssertEqual(try stack.databaseSaveRegistrations(), marks)
            try writeMarker("lock released", stack: stack, settings: settings)
        }
    }

    func testDeletionRetiresOnlyProvenCandidateAndAllowsNewOwnerToSave() throws {
        try withServiceFixture { stack, settings, php in
            let old = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: old.site.id)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            try stack.stop()
            try stack.trackWritableDatabases(["lw_unresolved": "other:"])
            try stack.deleteSite(id: old.site.id, deleteFolder: true) { folder in
                let archived = stack.layout.backups.appending(path: "test-deleted-site")
                try fs.moveItem(at: folder, to: archived)
                return archived
            }
            XCTAssertEqual(try stack.databaseSaveRegistrations(), ["lw_unresolved": "other:"])
            try stack.createSite(id: old.site.id, kind: .php, php: php, database: true)
            try stack.start(site: old.site.id)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            try writeMarker("new", stack: stack, settings: settings)
            XCTAssertNotNil(try stack.saveKeepingServices(site: old.site.id))
        }
    }

    func testLostFreezeAfterDumpPreservesPreviousGenerationAndCandidate() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            _ = try stack.saveKeepingServices(site: store.site.id)
            let head = try XCTUnwrap(store.state().generation)
            let db = Database(settings: settings, layout: stack.layout)
            let schema = try XCTUnwrap(store.site.database)
            XCTAssertTrue(try db.databaseAdminQuery("CREATE TABLE \(schema).after_freeze_probe(n INT);").ok)
            let marks = try stack.databaseSaveRegistrations()
            var disconnected = false
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true, afterDump: { lock in
                guard let lock, !disconnected else { return }
                disconnected = true
                lock.release()
            })) { XCTAssertTrue($0 is ShutdownSaveFailure) }
            XCTAssertTrue(disconnected)
            XCTAssertEqual(try store.scan().heads, [head])
            XCTAssertEqual(try stack.databaseSaveRegistrations(), marks)
            try stack.shutDown(saveChanges: true)
            XCTAssertNotEqual(try store.state().generation, head)
        }
    }

    func testStopAndSaveThenQuitReusesUnchangedGeneration() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try writeMarker("saved by Stop", stack: stack, settings: settings)
            let stopReport = try stack.stopAndSave()
            let first = try XCTUnwrap(store.state().generation)
            XCTAssertTrue(stopReport.text?.contains(first) == true)
            XCTAssertTrue(stopReport.text?.contains("同期の完了は未確認") == true)
            XCTAssertNil(try stack.shutDown(saveChanges: true).text)
            XCTAssertTrue(try stack.publicationState().sites.isEmpty)

            // A snapshot on a running site may be followed by further writes, so retain its unsaved marker.
            try stack.start(site: store.site.id)
            XCTAssertNil(try stack.saveForDashboard(site: store.site.id, keepingServices: true).text)
            XCTAssertTrue(try store.state().unsaved)
            try stack.stopAndSave()
            XCTAssertEqual(try store.scan().heads, [first])
            XCTAssertEqual(try store.scan().records.count, 1)
            XCTAssertEqual(try store.state().generation, first)
            XCTAssertFalse(try store.state().unsaved)
            XCTAssertNil(try store.state().pending)
        }
    }

    func testQuitSavesStoppedUnsavedDatabaseAndStopRetriesFailedSave() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try writeMarker("stopped before quit", stack: stack, settings: settings)
            try stack.stop()
            XCTAssertTrue(try stack.publicationState().sites.isEmpty)
            XCTAssertTrue(try store.state().unsaved)
            let report = try stack.shutDown(saveChanges: true)
            let first = try XCTUnwrap(store.state().generation)
            XCTAssertTrue(report.text?.contains(first) == true)

            try stack.start(site: store.site.id)
            try writeMarker("retry this", stack: stack, settings: settings)
            let incomplete = store.archive("interrupted")
            try save("archive has arrived", to: incomplete)
            let blockedBackup = stack.layout.backups.appending(path: "unpublished")
            try save("backup unavailable", to: blockedBackup)
            XCTAssertThrowsError(try stack.stopAndSave()) { error in
                XCTAssertTrue(error.localizedDescription.contains("\(store.site.name) (\(store.site.id))"))
            }
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertEqual(try store.state().generation, first)
            XCTAssertNotNil(try stack.dashboard()?.sites.first?.saveFailure)
            try removeIfPresent(incomplete)
            try removeIfPresent(blockedBackup)
            try stack.stopAndSave()
            XCTAssertNil(try stack.dashboard()?.sites.first?.saveFailure)
            XCTAssertFalse(try store.state().unsaved)
            try stack.start(site: store.site.id)
            XCTAssertEqual(try marker(stack, settings: settings), "retry this")
        }
    }

    func testStopAndQuitSkipCreationMismatchAndPreserveRecordedError() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            var active = try stack.publicationState()
            active.setError(.text("previous ownership error"), for: store.site.id)
            try encode(active, to: stack.publicationFile)
            try encode(GenerationState(unsaved: true, creationId: UUID()), to: store.stateFile)
            let original = try Data(contentsOf: store.stateFile)
            for report in [try stack.stopAndSave(), try stack.shutDown(saveChanges: true)] {
                let text = try XCTUnwrap(report.text)
                XCTAssertTrue(text.contains(store.site.name))
                XCTAssertTrue(text.contains(store.site.id))
                XCTAssertTrue(text.contains(CreationMismatch().localizedDescription))
            }
            XCTAssertEqual(try stack.publicationState().recordedError(for: store.site.id)?.display, "previous ownership error")
            XCTAssertEqual(try Data(contentsOf: store.stateFile), original)
            XCTAssertTrue(try store.scan().records.isEmpty)
        }
    }

    func testManagedChangesBlockAutomaticRestoreAndProtectExplicitRestore() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            let site = store.site
            try store.write(GenerationState(generation: old))
            try stack.trackWritableDatabases([try XCTUnwrap(site.database): site.id + ":" + (try XCTUnwrap(site.creationId)).uuidString])
            XCTAssertThrowsError(try stack.start(site: site.id)) { error in
                XCTAssertTrue(error.localizedDescription.contains(coreText("generations.there-are-unsaved-local-changes")))
            }
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertEqual(try store.state().generation, old)
            let data = try stack.inode(stack.layout.data)
            try stack.restore(site: site.id, generation: latest)
            let protected = try XCTUnwrap(stack.retentionOverview().sites.first?.protectedBackups.first)
            XCTAssertEqual(try stack.inode(stack.layout.backups.appending(path: protected)), data)
        }
    }

    func testExplicitRestoreOfVerifiedGenerationWithIncompleteSibling() throws {
        try withRecoveryFixture { stack, _, store, _, latest in
            try save("syncing", to: store.archive("incomplete"))
            let info = try XCTUnwrap(stack.dashboard()?.sites.first?.generations)
            XCTAssertFalse(info.issues.isEmpty)
            XCTAssertTrue(info.entries.contains { $0.id == latest && !$0.pruned })
            try stack.restore(site: store.site.id, generation: latest)
            XCTAssertEqual(try store.state().generation, latest)
            XCTAssertNil(try store.state().selectedHistory)
        }
    }

    func testExplicitRestoreProtectsUnsavedBackupBeyondRetentionLimit() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            let id = store.site.id
            // Keep the ordinary backups until the manual prune under test.
            try stack.setRetentionLimits(site: id, shared: 7, backups: 3)
            let original = try stack.inode(stack.layout.data)
            XCTAssertTrue(try store.state().unsaved)
            try stack.restore(site: id, generation: latest)
            XCTAssertFalse(try store.state().unsaved)

            let restored = try XCTUnwrap(stack.retentionOverview().sites.first)
            let protected = try XCTUnwrap(restored.protectedBackups.first)
            let backup = stack.layout.backups.appending(path: protected)
            XCTAssertEqual(try stack.inode(backup), original)

            for generation in [old, latest, old] {
                try stack.restore(site: id, generation: generation)
            }
            try stack.setRetentionLimits(site: id, shared: 7, backups: 1)
            let preview = try XCTUnwrap(stack.retentionOverview().sites.first)
            XCTAssertEqual(preview.backups, 4)
            XCTAssertEqual(preview.protectedBackups, [protected])
            XCTAssertEqual(preview.backupCandidates.count, 2)
            XCTAssertFalse(preview.backupCandidates.contains(protected))
            try stack.prune(site: id, reviewed: preview)
            let remaining = try XCTUnwrap(stack.retentionOverview().sites.first)
            XCTAssertEqual(remaining.backups, 2)
            XCTAssertEqual(remaining.protectedBackups, [protected])
            XCTAssertTrue(remaining.backupCandidates.isEmpty)
            XCTAssertEqual(try stack.inode(backup), original)
        }
    }

    func testExplicitRestoreProtectsBackupAfterRecordedSaveFailure() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            try store.write(GenerationState(generation: old))
            var active = try stack.publicationState()
            active.setSaveError(.text("fixture save failure"), for: store.site.id)
            try encode(active, to: stack.publicationFile)
            let original = try stack.inode(stack.layout.data)

            try stack.restore(site: store.site.id, generation: latest)

            let usage = try XCTUnwrap(stack.retentionOverview().sites.first)
            let protected = try XCTUnwrap(usage.protectedBackups.first)
            XCTAssertEqual(try stack.inode(stack.layout.backups.appending(path: protected)), original)
        }
    }

    func testAutomaticRestoreProtectsBackupAfterFinishingPendingSave() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            try store.write(GenerationState(generation: old, pending: store.verified(old)))
            XCTAssertThrowsError(try stack.restore(site: store.site.id, generation: latest)) { error in
                XCTAssertEqual(error.localizedDescription, coreText("stack.save-incomplete-retry-save-first"))
            }
            let original = try stack.inode(stack.layout.data)

            try stack.start(site: store.site.id)
            try stack.stop()

            XCTAssertEqual(try store.state().generation, latest)
            XCTAssertNil(try store.state().pending)
            let usage = try XCTUnwrap(stack.retentionOverview().sites.first)
            let protected = try XCTUnwrap(usage.protectedBackups.first)
            XCTAssertEqual(try stack.inode(stack.layout.backups.appending(path: protected)), original)
        }
    }

    func testOtherMacPrunedLocalGenerationStartsLatestOrProtectsUnsavedBackup() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            let b = LocalStack(home: stack.home.deletingLastPathComponent().appending(path: "second-local"))
            try b.initialize(sharedRoot: settings.sharedRoot)
            try b.setRetentionLimits(site: store.site.id, shared: 1, backups: 1)
            try b.confirmSharedPruning(true)
            try b.prune(site: store.site.id)
            XCTAssertEqual(try store.scan().pruned, [old])
            XCTAssertTrue(try XCTUnwrap(stack.dashboard()?.sites.first?.generations).canStartFromLatest)
            let original = try stack.inode(stack.layout.data)
            let backup = try stack.startFromLatest(site: store.site.id, local: old, latest: latest)
            XCTAssertEqual(try stack.inode(backup), original)
            XCTAssertEqual(try marker(stack, settings: settings), "latest shared")
            try writeMarker("older clean database", stack: stack, settings: settings)
            try stack.stop()
            try store.write(GenerationState(generation: old))
            try stack.start(site: store.site.id)
            XCTAssertEqual(try store.state().generation, latest)
            XCTAssertEqual(try marker(stack, settings: settings), "latest shared")
            try stack.stop()
            let afterAutomaticRestore = try XCTUnwrap(stack.retentionOverview().sites.first)
            XCTAssertEqual(afterAutomaticRestore.backups, 2)
            XCTAssertEqual(afterAutomaticRestore.protectedBackups, [backup.lastPathComponent])
            try stack.restore(site: store.site.id, generation: latest)
            try stack.setRetentionLimits(site: store.site.id, shared: 1, backups: 1)
            let usage = try XCTUnwrap(stack.retentionOverview().sites.first)
            XCTAssertGreaterThan(usage.backups, 1)
            XCTAssertFalse(usage.backupCandidates.contains(backup.lastPathComponent))
            try stack.prune(site: store.site.id)
            XCTAssertEqual(try stack.inode(backup), original)
        }
    }

    func testStopSavesWhenPreviousDumpCannotBeCompared() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try writeMarker("same contents", stack: stack, settings: settings)
            try stack.stopAndSave()
            let first = try XCTUnwrap(store.state().generation)
            let previous = try store.verified(first)
            let differentVersion = Generation(
                site: previous.site, database: previous.database, id: previous.id, parent: previous.parent,
                sha256: previous.sha256, size: previous.size, createdAt: previous.createdAt, host: previous.host,
                product: previous.product, version: "different version", appVersion: previous.appVersion,
                complete: previous.complete, collation: previous.collation, creationId: previous.creationId)
            try encode(differentVersion, to: store.folder.appending(path: "\(first).json"))
            try stack.start(site: store.site.id)
            try stack.stopAndSave()
            let new = try XCTUnwrap(store.state().generation)
            XCTAssertNotEqual(first, new)
            XCTAssertEqual(try store.verified(new).parent, first)
            XCTAssertEqual(try store.scan().records.count, 2)
        }
    }

    func testStartFromLatestBacksUpOriginalDatabaseAndStartsSite() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            XCTAssertThrowsError(try stack.start(site: store.site.id))
            let info = try XCTUnwrap(stack.dashboard()?.sites.first?.generations)
            XCTAssertTrue(info.canStartFromLatest)
            XCTAssertNotNil(info.blocked)
            XCTAssertEqual(info.latest?.id, latest)
            XCTAssertEqual(info.entries.first { $0.id == old }?.host, try store.verified(old).host)
            let original = try stack.inode(stack.layout.data)
            let backup = try stack.startFromLatest(site: store.site.id, local: old, latest: latest)
            XCTAssertEqual(backup.deletingLastPathComponent().path, stack.layout.backups.path)
            XCTAssertTrue(backup.lastPathComponent.hasPrefix("restore-"))
            XCTAssertEqual(try stack.inode(backup), original)
            XCTAssertEqual(try marker(stack, settings: settings), "latest shared")
            XCTAssertEqual(try store.state().generation, latest)
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertTrue(try stack.publicationState().sites.contains(store.site.id))
        }
    }

    func testStopReusesUnchangedLocalGenerationWithoutSelectingNewerHead() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started)
            try writeMarker("previous shared", stack: stack, settings: settings)
            let before = try store.scan()
            let report = try stack.stopAndSave()
            XCTAssertTrue(report.text?.contains(coreText("stack.stale-unchanged", store.site.name, store.site.id)) == true)
            let after = try store.scan()
            XCTAssertEqual(after.fingerprint, before.fingerprint)
            XCTAssertEqual(after.heads, [latest])
            XCTAssertEqual(try store.state().generation, old)
            XCTAssertFalse(try store.state().unsaved)
            XCTAssertNil(try store.state().pending)

            try store.write(GenerationState(generation: old, unsaved: true, selectedHistory: before.fingerprint))
            try stack.stopAndSave()
            XCTAssertNil(try store.state().selectedHistory)
            XCTAssertEqual(try after.decision(store.state(), databaseExists: true), .restore(latest))
            XCTAssertEqual(try store.scan().fingerprint, before.fingerprint)
        }
    }

    func testStopProtectsChangedDumpAndQuitProtectsUnverifiableDump() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            let before = try store.scan()
            let original = try stack.inode(stack.layout.data)
            let previous = try store.verified(old)
            for pruned in [false, true] {
                if pruned {
                    try save("", to: store.folder.appending(path: previous.pruningMarker))
                    try removeIfPresent(store.archive(old))
                }
                let report = try pruned ? stack.shutDown(saveChanges: true) : stack.stopAndSave()
                XCTAssertTrue(report.text?.contains("共有には保存していません") == true)
                let parent = stack.layout.backups.appending(path: "unpublished")
                let folders = try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                let backup = try XCTUnwrap(folders.first { report.text?.contains(parent.appending(path: $0.lastPathComponent).path) == true })
                let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: backup.appending(path: "backup.json"))) as? [String: Any]
                XCTAssertEqual(metadata?["savedGeneration"] as? String, old)
                XCTAssertNotNil(metadata?["reason"])
                XCTAssertNotNil(metadata?["host"])
                XCTAssertNotNil(metadata?["createdAt"])
                XCTAssertEqual((metadata?["generation"] as? [String: Any])?["site"] as? String, store.site.id)
                let contents = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", backup.appending(path: "pending.sql.gz").path])
                XCTAssertTrue(contents.ok)
                XCTAssertTrue(contents.text.contains("local unsaved"))
                XCTAssertEqual(try store.scan().heads, [latest])
                XCTAssertEqual(try store.scan().fingerprint, before.fingerprint)
                XCTAssertTrue(try store.state().unsaved)
                XCTAssertNil(try store.state().pending)
                XCTAssertEqual(try stack.inode(stack.layout.data), original)
                try stack.setRetentionLimits(site: store.site.id, shared: 1, backups: 1)
                try stack.prune(site: store.site.id, sharedAllowed: false)
                XCTAssertFalse(entryIsMissing(backup))
            }
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started)
            XCTAssertEqual(try marker(stack, settings: settings), "local unsaved")
        }
    }

    func testQuitBackupFailurePreservesDirtyDatabaseAndRetryProtectsPendingAndCurrentDumps() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            let original = try stack.inode(stack.layout.data)
            let root = stack.layout.backups.appending(path: "unpublished")
            try save("blocked", to: root)
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true)) { XCTAssertTrue($0 is ShutdownSaveFailure) }
            let pending = try XCTUnwrap(store.state().pending)
            XCTAssertEqual(pending.parent, old)
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertEqual(try stack.inode(stack.layout.data), original)
            XCTAssertEqual(try store.scan().heads, [latest])
            XCTAssertEqual(try store.scan().records.count, 2)
            try removeIfPresent(root)
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started)
            XCTAssertEqual(try marker(stack, settings: settings), "local unsaved")
            try writeMarker("modified after failure", stack: stack, settings: settings)
            let report = try stack.stopAndSave()
            let backup = try XCTUnwrap(fs.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
            XCTAssertTrue(report.text?.contains(root.appending(path: backup.lastPathComponent).path) == true)
            XCTAssertEqual(try fileDigest(backup.appending(path: "pending.sql.gz")).sha256, pending.sha256)
            XCTAssertTrue(try String(contentsOf: backup.appending(path: "current.sql"), encoding: .utf8).contains("modified after failure"))
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertNil(try store.state().pending)
            XCTAssertEqual(try store.scan().records.count, 2)
        }
    }

    func testAlreadyPublishedPendingCompletesAfterHeadAdvances() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            let pending = try store.verified(old)
            for snapshot in [true, false] {
                try store.write(GenerationState(pending: pending))
                if snapshot { XCTAssertEqual(try stack.saveKeepingServices(site: store.site.id)?.id, old) }
                else { _ = try stack.stopAndSave() }
                XCTAssertNil(try store.state().pending)
                XCTAssertEqual(try store.state().generation, old)
                XCTAssertEqual(try store.scan().heads, [latest])
                XCTAssertEqual(try store.scan().records.count, 2)
            }
        }
    }

    func testLatestRecoveryKeepsOriginalDatabaseOnBackupOrTrialRestoreFailure() throws {
        try withRecoveryFixture { stack, settings, store, old, latest in
            let data = stack.layout.data
            let original = try stack.inode(data)
            let state = try Data(contentsOf: store.stateFile)
            let backups = stack.layout.backups
            try removeIfPresent(backups)
            try save("blocks backup directory creation", to: backups)
            XCTAssertThrowsError(try stack.startFromLatest(site: store.site.id, local: old, latest: latest))
            XCTAssertEqual(try stack.inode(data), original)
            XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
            try removeIfPresent(backups)
            try directory(backups)
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started)
            XCTAssertEqual(try marker(stack, settings: settings), "local unsaved")

            let tags = stack.layout.state.appending(path: "restore-backups")
            try save("cannot record protection", to: tags)
            XCTAssertThrowsError(try stack.startFromLatest(site: store.site.id, local: old, latest: latest))
            XCTAssertEqual(try stack.inode(data), original)
            XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
            XCTAssertEqual(try marker(stack, settings: settings), "local unsaved")
            try removeIfPresent(tags)

            let invalid = stack.layout.staging.appending(path: "invalid.sql")
            try save("THIS IS INVALID SQL;\n-- Dump completed\n", to: invalid)
            let previous = try store.verified(latest)
            try removeIfPresent(store.archive(latest))
            XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-c", invalid.path], outputFile: store.archive(latest)).ok)
            let digest = try fileDigest(store.archive(latest))
            let invalidGeneration = Generation(site: previous.site, database: previous.database, id: latest, parent: old,
                sha256: digest.sha256, size: digest.size, createdAt: previous.createdAt, host: previous.host,
                product: previous.product, version: previous.version, appVersion: previous.appVersion, complete: true,
                collation: previous.collation, creationId: previous.creationId)
            try encode(invalidGeneration, to: store.folder.appending(path: "\(latest).json"))
            XCTAssertThrowsError(try stack.startFromLatest(site: store.site.id, local: old, latest: latest)) {
                XCTAssertTrue($0.localizedDescription.contains("SQL"), $0.localizedDescription)
            }
            XCTAssertEqual(try stack.inode(data), original)
            XCTAssertEqual(try Data(contentsOf: store.stateFile), state)
            XCTAssertEqual(try marker(stack, settings: settings), "local unsaved")
        }
    }

    func testLatestRecoveryIsUnavailableForBranchOrIncompleteSync() throws {
        try withRecoveryFixture { stack, _, store, old, latest in
            let originalState = try Data(contentsOf: store.stateFile)
            let branch = "other-branch"
            let previous = try store.verified(latest)
            try fs.copyItem(at: store.archive(latest), to: store.archive(branch))
            XCTAssertFalse(try XCTUnwrap(stack.dashboard()?.sites.first?.generations).canStartFromLatest)
            XCTAssertThrowsError(try stack.startFromLatest(site: store.site.id, local: old, latest: latest))
            let other = Generation(site: previous.site, database: previous.database, id: branch, parent: old,
                sha256: previous.sha256, size: previous.size, createdAt: previous.createdAt, host: previous.host,
                product: previous.product, version: previous.version, appVersion: previous.appVersion, complete: true,
                collation: previous.collation, creationId: previous.creationId)
            try encode(other, to: store.folder.appending(path: "\(branch).json"))
            let info = try XCTUnwrap(stack.dashboard()?.sites.first?.generations)
            XCTAssertTrue(info.branched)
            XCTAssertFalse(info.canStartFromLatest)
            XCTAssertThrowsError(try stack.startFromLatest(site: store.site.id, local: old, latest: latest))
            XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
            XCTAssertEqual(Set(info.heads), [branch, latest])
            let fingerprint = try XCTUnwrap(info.fingerprint)
            let transfer = store.folder.appending(path: ".other.upload")
            try save("another writer is preparing a generation", to: transfer)
            XCTAssertFalse(try XCTUnwrap(stack.dashboard()?.sites.first?.generations).issues.isEmpty)
            XCTAssertThrowsError(try stack.restore(site: store.site.id, generation: branch, reviewedBranch: fingerprint))
            try removeIfPresent(transfer)
            XCTAssertThrowsError(try stack.restore(site: store.site.id, generation: old, reviewedBranch: fingerprint))
            XCTAssertThrowsError(try stack.restore(site: store.site.id, generation: branch, reviewedBranch: "old fingerprint"))
            XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
            try stack.restore(site: store.site.id, generation: branch, reviewedBranch: fingerprint)
            let backup = try XCTUnwrap(stack.retentionOverview().sites.first?.protectedBackups.first)
            _ = try stack.save(site: store.site.id)
            let resolved = try store.verified(XCTUnwrap(store.state().generation))
            XCTAssertEqual(resolved.supersedes, [latest])
            XCTAssertEqual(resolved.parent, branch)
            XCTAssertNoThrow(try store.verified(latest))
            XCTAssertEqual(try store.scan().heads, [resolved.id])
            try stack.setRetentionLimits(site: store.site.id, shared: 1, backups: 1)
            try stack.prune(site: store.site.id, sharedAllowed: false)
            XCTAssertFalse(entryIsMissing(stack.layout.backups.appending(path: backup)))
        }
    }

    func testCLIStopAndSaveReportCleanupAndReuseUnchangedGenerations() throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            let cli = Bundle(for: CreationHandoffTests.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            func run(_ args: [String]) -> CommandResult {
                var isolated = commandEnvironment
                isolated["LOCALWEB_PREFERENCES_FILE"] = stack.layout.root.appending(path: "test-preferences.json").path
                return command(cli, ["--home", stack.layout.root.path] + args, environment: isolated, timeout: 45)
            }
            try stack.start(site: store.site.id)
            try writeMarker("CLI draft", stack: stack, settings: settings)
            let stopped = run(["stop"])
            XCTAssertEqual(stopped.code, 0, stopped.text)
            XCTAssertEqual(stopped.text, "")
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertTrue(try store.scan().heads.isEmpty)
            let saved = run(["save", store.site.id])
            let generation = try XCTUnwrap(store.state().generation, saved.text)
            XCTAssertEqual(saved.code, 0, saved.text)
            XCTAssertTrue(saved.text.contains(coreText("retention.removed", store.site.name, "0", "0")))
            XCTAssertTrue(saved.text.contains(Localization.syncReminder))
            XCTAssertTrue(saved.text.contains(generation))
            XCTAssertFalse(try store.state().unsaved)
            let repeated = run(["save", store.site.id])
            XCTAssertEqual(repeated.code, 0)
            XCTAssertEqual(repeated.text, "")
            try stack.start(site: store.site.id)
            let unchanged = run(["save", store.site.id])
            XCTAssertEqual(unchanged.code, 0)
            XCTAssertTrue(unchanged.text.contains(coreText("stack.saved-unchanged", store.site.name, store.site.id)))
            XCTAssertEqual(try store.scan().records.count, 1)
            try stack.start(site: store.site.id)
            XCTAssertEqual(run(["save", "--keep-running", store.site.id]).code, 0)
            XCTAssertEqual(try store.state().generation, generation)
            try writeMarker("changed during service", stack: stack, settings: settings)
            let snapshot = run(["save", "--keep-running", store.site.id])
            let snapshotID = try XCTUnwrap(store.state().generation)
            XCTAssertEqual(snapshot.code, 0, snapshot.text)
            XCTAssertTrue(snapshot.text.contains(snapshotID))
            XCTAssertNotEqual(snapshotID, generation)
            XCTAssertEqual(try store.scan().records.count, 2)
            XCTAssertTrue(try stack.publicationState().sites.contains(store.site.id))
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertEqual(run(["stop", "invalid"]).code, 2)
            XCTAssertEqual(run(["save", "missing"]).code, 1)
        }
    }

    private func makeSaveSite(_ stack: LocalStack, settings: Settings, php: String) throws -> GenerationStore {
        try stack.createSite(id: "demo", kind: .php, php: php, database: true, name: "Save Fixture")
        let site = try XCTUnwrap(stack.readSites(settings).first)
        return GenerationStore(site: site, settings: settings, layout: stack.layout)
    }

    private func writeMarker(_ value: String, stack: LocalStack, settings: Settings) throws {
        let database = Database(settings: settings, layout: stack.layout)
        _ = try database.serverValue("CREATE TABLE IF NOT EXISTS lw_demo.marker (v varchar(32))")
        _ = try database.serverValue("DELETE FROM lw_demo.marker")
        _ = try database.serverValue("INSERT INTO lw_demo.marker VALUES ('\(value)')")
    }

    private func marker(_ stack: LocalStack, settings: Settings) throws -> String {
        try Database(settings: settings, layout: stack.layout).serverValue("SELECT v FROM lw_demo.marker")
    }

    private func withRecoveryFixture(
        _ body: (LocalStack, Settings, GenerationStore, String, String) throws -> Void
    ) throws {
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.start(site: store.site.id)
            try writeMarker("previous shared", stack: stack, settings: settings)
            try stack.stopAndSave()
            let old = try XCTUnwrap(store.state().generation)
            try stack.start(site: store.site.id)
            try writeMarker("latest shared", stack: stack, settings: settings)
            try stack.stopAndSave()
            let latest = try XCTUnwrap(store.state().generation)
            try stack.start(site: store.site.id)
            try writeMarker("local unsaved", stack: stack, settings: settings)
            try stack.stop()
            try store.write(GenerationState(generation: old, unsaved: true))
            try body(stack, settings, store, old, latest)
        }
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

    func testArchiveLocalSealsBeforeDetach() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] != nil else {
            throw XCTSkip("An isolated service test directory is required")
        }
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            _ = try stack.save(site: store.site.id)
            let old = try store.state()
            XCTAssertNotNil(old.generation)
            var replacement = store.site
            replacement.creationId = UUID()
            try encode([replacement], to: settings.sites)
            let plan = try stack.localArchivePlan(id: store.site.id)
            #if DEBUG
            var interrupted = stack
            let id = UUID()
            let reserved = stack.layout.backups.appending(path: "detached-demo-\(id)")
            interrupted.backupCheckpoint = { phase in
                if phase == "archiveBeforeSeal" {
                    try? Data("changed\n-- Dump completed\n".utf8).write(to: reserved.appending(path: "database.sql"))
                }
            }
            XCTAssertThrowsError(try interrupted.locked {
                try interrupted.archiveLocalDataLocked(id: "demo", confirmedPlan: plan, archiveID: id)
            })
            XCTAssertEqual(try stack.listLocalArchives().first?.integrity, .mismatch)
            XCTAssertEqual(try stack.localArchivePlan(id: "demo"), plan)
            #endif
            let backup = try stack.archiveLocalData(id: "demo", confirmedPlan: plan)
            let record = try decodeUniqueRecord(LocalArchiveManifest.self, from: backup.appending(path: "archive.json"))
            try requirePrivateFile(backup, mode: 0o700, type: S_IFDIR)
            XCTAssertTrue(record.sealed)
            XCTAssertEqual(record.formatVersion, 1)
            XCTAssertEqual(record.purpose, .archiveLocal)
            XCTAssertNil(record.operationID)
            XCTAssertEqual(record.siteID, "demo")
            XCTAssertEqual(record.creationId, store.site.creationId)
            XCTAssertEqual(record.schema, store.site.database)
            XCTAssertEqual(record.appliedGeneration, old.generation)
            XCTAssertEqual(record.unsaved, old.unsaved)
            XCTAssertEqual(record.pending, false)
            XCTAssertEqual(backup.lastPathComponent, "detached-demo-\(record.archiveID)")
            XCTAssertEqual(Set(record.members.map(\.name)), ["database.sql", "demo.json", "db-demo.php"])
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: backup.path).sorted(),
                           (record.members.map(\.name) + ["archive.json"]).sorted())
            for member in record.members {
                let file = backup.appending(path: member.name)
                try requirePrivateFile(file, mode: 0o600, type: S_IFREG)
                let digest = try fileDigest(file)
                XCTAssertEqual(member.bytes, digest.size)
                XCTAssertEqual(member.sha256, digest.sha256)
            }
            XCTAssertTrue(entryIsMissing(store.stateFile))
        }
    }

    func testArchiveLocalCLIOutput() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] != nil else {
            throw XCTSkip("An isolated service test directory is required")
        }
        try withServiceFixture { stack, settings, php in
            let store = try makeSaveSite(stack, settings: settings, php: php)
            try stack.stop()
            var replacement = store.site
            replacement.creationId = UUID()
            try encode([replacement], to: settings.sites)
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            var isolated = commandEnvironment
            isolated["LOCALWEB_PREFERENCES_FILE"] = stack.layout.root.appending(path: "test-preferences.json").path
            let args = ["--home", stack.layout.root.path, "site", "archive-local", "--id", "demo"]
            let dry = command(cli, args + ["--dry-run"], environment: isolated, timeout: 60)
            XCTAssertEqual(dry.code, 0)
            let file = stack.layout.state.appending(path: ".archive-plan-demo.json")
            let token = try XCTUnwrap(decode(LocalArchivePlan.self, from: file).token).uuidString
            // Byte fixtures from the pre-metadata CLI. Only the token and path are dynamic.
            let ja = "この Mac の DB（lw_demo）、状態・保留中ダンプを backups/ に退避し、DB とアカウントを外します\n確認時に指定: --plan-token \(token)\n"
            let en = "Archive the database (lw_demo), state, and pending dumps from this Mac to backups/, then remove the database and account\nTo confirm, specify: --plan-token \(token)\n"
            let japanese = dry.text.utf8.elementsEqual(ja.utf8)
            XCTAssertTrue(japanese || dry.text.utf8.elementsEqual(en.utf8))
            let yes = command(cli, args + ["--yes", "--plan-token", token], environment: isolated, timeout: 60)
            XCTAssertEqual(yes.code, 0)
            let name = try XCTUnwrap(fs.contentsOfDirectory(atPath: stack.layout.backups.path)
                .first { $0.hasPrefix("detached-demo-") })
            let path = stack.layout.backups.appending(path: name).path
            let expected = (japanese ? "退避先: " : "Archive location: ") + path + "\n"
            XCTAssertTrue(yes.text.utf8.elementsEqual(expected.utf8))
            XCTAssertEqual(try stack.listLocalArchives().first?.integrity, .verified)
        }
    }

    func testReviewRecreationAcrossTwoRootsPreservesFilesAndStoppedDatabase() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] != nil else {
            throw XCTSkip("An isolated service test directory is required")
        }
        try withServiceFixture { a, settings, php in
            let b = LocalStack(home: a.home.deletingLastPathComponent().appending(path: "b"))
            defer { _ = try? b.stop() }
            try b.initialize(sharedRoot: settings.sharedRoot)
            try b.setPorts(site: 38503, health: 38504)
            let id = "demo"
            try a.createSite(id: id, kind: .php, php: php, database: true)
            _ = try a.save(site: id)
            try b.start(site: id)
            _ = try b.stopAndSave()
            let oldSite = try XCTUnwrap(SiteRegistry(settings).sites.first)
            let oldStore = GenerationStore(site: oldSite, settings: settings, layout: b.layout)
            let oldState = try oldStore.state()
            XCTAssertFalse(oldState.unsaved)
            let applied = try oldStore.verified(XCTUnwrap(oldState.generation))
            try a.deleteSite(id: id)
            try a.createSite(id: id, kind: .php, php: php, database: true, existingFolder: true)
            _ = try a.save(site: id)
            let current = try XCTUnwrap(SiteRegistry(settings).sites.first)
            let store = GenerationStore(site: current, settings: settings, layout: b.layout)
            let head = try store.verified(XCTUnwrap(store.scan().heads.first))
            let oldID = try XCTUnwrap(oldSite.creationId)
            let newID = try XCTUnwrap(current.creationId)
            XCTAssertNotEqual(oldID, newID)

            func inventory() throws -> [String: String] {
                var result: [String: String] = [:]
                func visit(_ file: URL, _ path: String) throws {
                    let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard info.isSymbolicLink != true else { throw CreationMismatch() }
                    if info.isDirectory == true {
                        result[path] = "directory"
                        for name in try fs.contentsOfDirectory(atPath: file.path) {
                            try visit(file.appending(path: name), path + "/" + name)
                        }
                    } else { result[path] = try fileDigest(file).sha256 }
                }
                try visit(settings.sharedRoot, "shared")
                try visit(b.layout.state, "state")
                try visit(b.layout.config, "config")
                try visit(b.layout.staging, "staging")
                return result
            }
            let before = try inventory()
            let passive = try XCTUnwrap(b.dashboard()?.sites.first)
            XCTAssertEqual(passive.startBlocker, .differentCreations(local: oldID, shared: newID))
            XCTAssertNil(passive.comparison?.applied)
            XCTAssertEqual(try inventory(), before)
            XCTAssertNil(owned(readRecord("mariadb", b.layout)))
            let review = try b.reviewRecreation(id: id)
            XCTAssertTrue(review.confirmed)
            XCTAssertTrue(review.optionA.eligible, "\(review.optionA.reasons)")
            XCTAssertTrue(review.optionB.eligible, "\(review.optionB.reasons)")
            let facts = review.comparison
            XCTAssertEqual(facts.siteID, id)
            XCTAssertEqual(facts.name, current.name)
            XCTAssertEqual(facts.localCreationID, oldID)
            XCTAssertEqual(facts.localDatabase, oldSite.database)
            XCTAssertEqual(facts.appliedID, applied.id)
            XCTAssertEqual(facts.applied?.createdAt, applied.createdAt)
            XCTAssertEqual(facts.applied?.host, applied.host)
            XCTAssertEqual(facts.unsaved, false)
            XCTAssertEqual(facts.pending, false)
            XCTAssertEqual(facts.sharedCreationID, newID)
            XCTAssertEqual(facts.sharedDatabase, current.database)
            XCTAssertEqual(facts.head?.id, head.id)
            XCTAssertEqual(facts.head?.createdAt, head.createdAt)
            XCTAssertEqual(facts.head?.host, head.host)
            XCTAssertEqual(try inventory(), before)
            XCTAssertTrue(entryIsMissing(b.layout.record("mariadb")))
            XCTAssertTrue(entryIsMissing(b.layout.record(b.snapshotDatabaseService)))
            let token = try XCTUnwrap(review.token)
            let snapshot = try token.consume()
            XCTAssertEqual(snapshot.dumpSHA256, head.sha256)
            XCTAssertEqual(snapshot.dumpSize, head.size)
            XCTAssertThrowsError(try token.consume())
        }
    }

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
        let draft = try XCTUnwrap(b.stageSave(pending, database: db(b), state: &pendingState, supersedes: [], live: true))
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
        let report = try b.shutDown(saveChanges: true, retrying: Set(ids))
        for id in ids {
            XCTAssertTrue(report.messages.contains { $0.contains("(\(id))") && $0.contains(CreationMismatch().localizedDescription) })
            XCTAssertEqual(try Data(contentsOf: store(b, id).stateFile), originals[id])
        }
        XCTAssertEqual(try store(b, "healthy").scan().heads.count, 1)
        XCTAssertNil(owned(readRecord("mariadb", b.layout)))
        for id in ids {
            let plan = try b.localArchivePlan(id: id, remember: true)
            let backup = try b.archiveLocalData(id: id, confirmedPlan: plan)
            XCTAssertTrue(try String(contentsOf: backup.appending(path: "database.sql"), encoding: .utf8).contains("old-B"))
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: "\(id).json")), originals[id])
            if id == "pending" {
                let manifest = try decodeUniqueRecord(LocalArchiveManifest.self, from: backup.appending(path: "archive.json"))
                XCTAssertEqual(manifest.pending, true)
                XCTAssertTrue(manifest.members.contains { $0.role == .pending && $0.name == "\(draft.id).sql.gz" })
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
        // A's new files have not reached B yet. Deliver them only after B has published.
        let remote = try store(a, "saved")
        let remoteHead = try XCTUnwrap(remote.state().generation)
        let delayed = [remote.archive(remoteHead), remote.folder.appending(path: "\(remoteHead).json")]
        for file in delayed { try fs.moveItem(at: file, to: root.appending(path: file.lastPathComponent)) }
        _ = try b.save(site: "saved")
        for file in delayed { try fs.moveItem(at: root.appending(path: file.lastPathComponent), to: file) }
        let current = try store(b, "saved")
        XCTAssertEqual(try current.scan().heads.count, 2)
        let selected = try XCTUnwrap(current.state().generation)
        let fork = try current.scan()
        try b.restore(site: "saved", generation: selected, reviewedBranch: fork.fingerprint)
        _ = try b.save(site: "saved")
        XCTAssertEqual(try current.scan().heads.count, 1)
        XCTAssertEqual(try current.scan().issues, [])
        XCTAssertEqual(try current.verified(XCTUnwrap(current.state().generation)).supersedes, [remoteHead])
        XCTAssertNoThrow(try current.verified(remoteHead))
    }
}

private extension CommandResult {
    func checkedWrite() throws -> Bool {
        guard !timedOut && (code == 0 || code == 1) else {
            throw LocalWebError("Write probe could not verify the database lock (exit \(code))")
        }
        return code == 0
    }
}

// Keep the shared roots distinct even when both instances run on one volume.
func withTwoMacs(_ body: (LocalStack, LocalStack) throws -> Void) throws {
    guard ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] != nil,
          let brew = Discovery.brewPrefix(), Discovery.php(in: brew).contains(where: { $0.fpm != nil }),
          fs.isExecutableFile(atPath: brew.appending(path: "opt/httpd/bin/httpd").path),
          fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
    else { throw XCTSkip("Requires isolated MariaDB, Apache and PHP-FPM") }
    let root = try makeServiceTestDirectory()
    let a = LocalStack(home: root.appending(path: "a"))
    let b = LocalStack(home: root.appending(path: "b"))
    defer {
        do { _ = try a.stop(); _ = try b.stop(); try removeIfPresent(root) }
        catch { XCTFail("Two-Mac fixture cleanup failed") }
    }
    let ports = (UInt16(48450)...48500).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
    var available = ports.makeIterator()
    for (stack, shared) in [(a, "sa"), (b, "sb")] {
        try stack.initialize(sharedRoot: root.appending(path: shared))
        try stack.setPorts(site: XCTUnwrap(available.next()), health: XCTUnwrap(available.next()))
    }
    try body(a, b)
}

func syncShared(from source: LocalStack, to destination: LocalStack, last: [URL] = [],
                delivered: (URL) throws -> Void = { _ in }) throws {
    let from = try source.settings().sharedRoot
    let to = try destination.settings().sharedRoot
    guard !inside(from, to), !inside(to, from) else { throw CreationMismatch() }
    var delayed: [String: URL] = [:]
    func copy(_ file: URL, _ target: URL, deferFiles: Bool) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw CreationMismatch() }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            try requireRealDirectory(target, mayBeMissing: true)
            try directory(target)
            let names = try fs.contentsOfDirectory(atPath: file.path)
            for obsolete in try fs.contentsOfDirectory(atPath: target.path) where !names.contains(obsolete) {
                try removeIfPresent(target.appending(path: obsolete))
            }
            for name in names {
                try copy(file.appending(path: name), target.appending(path: name), deferFiles: deferFiles)
            }
        case S_IFREG:
            if deferFiles && last.contains(where: { $0.path == file.path }) {
                delayed[file.path] = target
                return
            }
            try removeIfPresent(target)
            try Data(contentsOf: file).write(to: target, options: .withoutOverwriting)
        default: throw CreationMismatch()
        }
        try attributes(info, target)
    }
    func attributes(_ info: stat, _ target: URL) throws {
        var copied = stat()
        guard chmod(target.path, info.st_mode & 0o777) == 0, lstat(target.path, &copied) == 0 else { throw CreationMismatch() }
        // Setting an older mtime alone also backdates birth time on APFS.
        var fields = attrlist()
        fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        fields.commonattr = UInt32(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
        var times = [copied.st_birthtimespec, info.st_mtimespec]
        let result = times.withUnsafeMutableBytes {
            setattrlist(target.path, &fields, $0.baseAddress!, $0.count, numericCast(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { throw CreationMismatch() }
        XCTAssertEqual(lstat(target.path, &copied), 0)
        XCTAssertNotEqual(copied.st_ino, info.st_ino)
        XCTAssertTrue(copied.st_birthtimespec.tv_sec != info.st_birthtimespec.tv_sec ||
                      copied.st_birthtimespec.tv_nsec != info.st_birthtimespec.tv_nsec)
        XCTAssertEqual(copied.st_mtimespec.tv_sec, info.st_mtimespec.tv_sec)
        XCTAssertEqual(copied.st_mtimespec.tv_nsec, info.st_mtimespec.tv_nsec)
        XCTAssertEqual(copied.st_mode, info.st_mode)
    }
    try copy(from, to, deferFiles: true)
    for file in last {
        let target = try XCTUnwrap(delayed.removeValue(forKey: file.path))
        try copy(file, target, deferFiles: false)
        var parent = stat()
        guard lstat(file.deletingLastPathComponent().path, &parent) == 0 else { throw CreationMismatch() }
        try attributes(parent, target.deletingLastPathComponent())
        try delivered(target)
    }
}
