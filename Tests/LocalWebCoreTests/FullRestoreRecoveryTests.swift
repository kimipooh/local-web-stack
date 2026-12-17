import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class FullRestoreRecoveryTests: XCTestCase {
    private func withJournal(_ body: (LocalStack, Settings, BackupVault, URL, BackupRestoreJournal) throws -> Void) throws {
        try withStaticSite { _, stack, settings in
            let review = try stack.reviewBackupSite("demo")
            _ = try stack.performBackup(.createVault)
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false, mode: .openExisting)
            guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            try save("later", to: settings.htdocs.appending(path: "demo/.hidden"))
            try stack.beginBackupRestore(review.site, settings: settings, vault: vault, id: receipt.generation, recovery: nil)
            let file = try stack.backupJournal("demo")
            try body(stack, settings, vault, file, decode(BackupRestoreJournal.self, from: file))
        }
    }

    func testUnsupportedRowBlocksRestoreAndRecovery() throws {
        try withJournal { stack, settings, vault, file, journal in
            let bytes = try Data(contentsOf: settings.sites)
            let row = #",{"id":"other","kind":"unknown","path":"demo/nested","database":null}]"#
            try (bytes.dropLast() + Data(row.utf8)).write(to: settings.sites)
            XCTAssertNotNil(try stack.dashboard()?.sites.first?.restoreRefusal)
            XCTAssertThrowsError(try stack.requireRestoreOwner(journal, settings: settings))
            XCTAssertTrue(try XCTUnwrap(stack.fullRestoreRecoveries().first).actions.isEmpty)
            XCTAssertThrowsError(try stack.captureBackup(journal.site, settings: settings, vault: vault, db: nil,
                                                        purpose: "pre-restore", id: journal.before))
            try fs.removeItem(at: file)
            XCTAssertThrowsError(try stack.siteBackup(action: "restore", site: "demo", generation: journal.candidate,
                                                      confirmSharedFiles: true))
            XCTAssertTrue(entryIsMissing(file))
            XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8), "later")
        }
    }

    func testFullRestoreVolumeBeforeJournalButNotExistingRollback() throws {
        try withJournal { original, settings, vault, file, journal in
            var stack = original
            stack.importStagingDevice = try FolderIdentity(settings.htdocs).device ^ 1
            XCTAssertEqual(try stack.dashboard()?.sites.first?.restoreRefusal,
                           backupError("volume", settings.htdocs.appending(path: "demo").path).localizedDescription)
            _ = try stack.siteBackup(action: "restore", site: "demo", confirmSharedFiles: true, recovery: "rollback")
            XCTAssertTrue(entryIsMissing(file))
            XCTAssertThrowsError(try stack.beginBackupRestore(journal.site, settings: settings, vault: vault,
                                                              id: journal.candidate, recovery: nil))
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testCheckedRequiresOnlyResultGeneration() throws {
        for rollback in [false, true] {
            for gui in [false, true] {
                try withJournal { stack, settings, vault, file, journal in
                    _ = try stack.restoreFullBackup(journal.site, settings: settings, vault: vault, recovery: nil, db: nil)
                    var done = try decode(BackupRestoreJournal.self, from: file)
                    done.rollingBack = rollback
                    try writePrivateFile(backupJSON(done), to: file)
                    let other = rollback ? journal.candidate : journal.before
                    if gui { try save("broken", to: vault.receipt(other)) }
                    else { try fs.removeItem(at: vault.generation(other)) }
                    let status = try XCTUnwrap(stack.fullRestoreRecoveries().first)
                    XCTAssertEqual(status.actions, [.finishChecked])
                    if gui {
                        let review = try XCTUnwrap(status.review)
                        _ = try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true))
                    } else {
                        _ = try stack.siteBackup(action: "restore", site: "demo", confirmSharedFiles: true, recovery: "resume")
                    }
                    XCTAssertTrue(entryIsMissing(file))
                }
            }
        }
    }

    func testCheckedFinishesWithoutReplacingLaterFiles() throws {
        for rolledBack in [false, true] {
            try withJournal { stack, settings, vault, file, journal in
                _ = try stack.restoreFullBackup(journal.site, settings: settings, vault: vault, recovery: nil, db: nil)
                var finished = try decode(BackupRestoreJournal.self, from: file)
                finished.rollingBack = rolledBack
                try writePrivateFile(backupJSON(finished), to: file)
                let live = settings.htdocs.appending(path: "demo/.hidden")
                try save("after verification", to: live)
                let status = try XCTUnwrap(stack.fullRestoreRecoveries().first)
                XCTAssertEqual(status.actions.map(\.choice), [.resume])
                XCTAssertThrowsError(try stack.siteBackup(action: "restore", site: "demo", confirmSharedFiles: true, recovery: "rollback"))
                let review = try XCTUnwrap(status.review)
                guard case .restored(let effect, _, .completed) = try stack.performBackup(
                    .recover(review, .resume, confirmSharedFiles: true)) else { return XCTFail() }
                XCTAssertEqual(effect, rolledBack ? .rolledBack : .restored)
                XCTAssertTrue(entryIsMissing(file))
                XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "after verification")
            }
        }
    }

    func testRecoveryTableReadOnlyAndStaleReview() throws {
        try withJournal { stack, settings, vault, file, original in
            var journal = original
            func inspect(_ phase: String, rollingBack: Bool = false) throws -> FullRestoreRecovery {
                journal.phase = phase
                journal.rollingBack = rollingBack
                try writePrivateFile(backupJSON(journal), to: file)
                return try XCTUnwrap(stack.fullRestoreRecoveries().first)
            }
            let receipt = vault.receipt(original.candidate)
            let stamp = try BackupFileStamp(receipt)
            for phase in ["quiescing", "evacuating"] {
                let observation = try inspect(phase)
                XCTAssertEqual(observation.actions, [.resume, .finishUnchanged])
                XCTAssertEqual(observation.beforeExists, false)
            }
            XCTAssertEqual(try inspect("unchanged", rollingBack: true).actions, [.finishUnchanged])
            XCTAssertEqual(try inspect("prepared").notPossible, .generation)
            XCTAssertEqual(try inspect("unknown").notPossible, .invalidJournal)
            _ = try stack.captureBackup(journal.site, settings: settings, vault: vault, db: nil,
                                        purpose: "pre-restore", id: journal.before)
            XCTAssertEqual(try inspect("checked").actions, [.finishChecked])
            XCTAssertEqual(try inspect("checked", rollingBack: true).actions, [.finishChecked])
            for phase in ["prepared", "switching-files", "switching-database"] {
                XCTAssertEqual(try inspect(phase).actions, [.resume, .rollback])
                XCTAssertEqual(try inspect(phase, rollingBack: true).actions, [.continueRollback])
            }
            let rolling = try XCTUnwrap(inspect("rolling-back", rollingBack: true).review)
            XCTAssertThrowsError(try stack.performBackup(.recover(rolling, .resume, confirmSharedFiles: true)))
            let reviewed = try XCTUnwrap(inspect("prepared").review)
            _ = try inspect("switching-files")
            XCTAssertThrowsError(try stack.performBackup(.recover(reviewed, .rollback, confirmSharedFiles: true)))
            XCTAssertEqual(try BackupFileStamp(receipt), stamp)
            let journalData = try Data(contentsOf: file)
            try save("neither", to: settings.htdocs.appending(path: "demo/.hidden"))
            let blocked = try XCTUnwrap(stack.fullRestoreRecoveries().first)
            XCTAssertEqual(blocked.notPossible, .changedFiles)
            XCTAssertTrue(blocked.actions.isEmpty)
            XCTAssertNil(blocked.review)
            XCTAssertEqual(try Data(contentsOf: file), journalData)
        }
    }

    func testInvalidForeignAndMissingRecordsStayVisible() throws {
        try withJournal { stack, settings, vault, file, journal in
            let unknown = vault.folder.deletingLastPathComponent().appending(path: "other")
            let selection = BackupVaultSelection(location: unknown)
            XCTAssertEqual(try stack.fullRestoreRecoveries(vault: selection).first?.notPossible, .wrongVault)
            XCTAssertTrue(entryIsMissing(unknown))
            _ = try stack.performBackup(.createVault, vault: selection)
            XCTAssertEqual(try stack.fullRestoreRecoveries(vault: selection).first?.notPossible, .wrongVault)
            let registration = try Data(contentsOf: settings.sites)
            try encode([Site](), to: settings.sites)
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .registration)
            try registration.write(to: settings.sites)
            let receipt = vault.receipt(journal.candidate)
            let original = try Data(contentsOf: receipt)
            let archive = vault.archive(journal.candidate)
            let handle = try FileHandle(forWritingTo: archive)
            try handle.truncate(atOffset: try handle.seekToEnd() - 1)
            try handle.close()
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .generation)
            XCTAssertEqual(try Data(contentsOf: receipt), original)
            try fs.removeItem(at: archive)
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .generation)
            let malformed = stack.layout.state.appending(path: ".full-restore-invalid")
            try writePrivateFile(Data(), to: malformed)
            let duplicate = Data(#"{"phase":"checked","#.utf8) + (try backupJSON(journal)).dropFirst()
            try writePrivateFile(duplicate, to: file)
            let observations = try stack.fullRestoreRecoveries()
            XCTAssertEqual(observations.count, 2)
            XCTAssertTrue(observations.allSatisfy { $0.actions.isEmpty && $0.notPossible == .invalidJournal })
            XCTAssertEqual(try Data(contentsOf: file), duplicate)
        }
    }

    func testFinishUnchangedResumeAndRollback() throws {
        for choice in [RecoveryChoice.resume, .rollback] {
            try withJournal { stack, settings, _, file, _ in
                let review = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
                guard case .restored(let effect, let before, let admission) =
                    try stack.performBackup(.recover(review, choice, confirmSharedFiles: true)) else { return XCTFail() }
                XCTAssertEqual(effect, choice == .resume ? .restored : .unchanged)
                XCTAssertEqual(before == nil, choice == .rollback)
                XCTAssertEqual(admission, .completed)
                XCTAssertTrue(entryIsMissing(file))
                XCTAssertTrue(try stack.fullRestoreRecoveries().isEmpty)
                XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8),
                               choice == .resume ? "demo" : "later")
            }
        }
    }

    #if DEBUG
    func testAutomaticRollbackSuccessAndFailure() throws {
        for breakRollback in [false, true] {
            try withStaticSite { _, original, settings in
                var stack = original
                let review = try stack.reviewBackupSite("demo")
                _ = try stack.performBackup(.createVault)
                guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
                let live = settings.htdocs.appending(path: "demo/.hidden")
                try save("later", to: live)
                let file = try stack.backupJournal("demo")
                stack.backupCheckpoint = { phase in
                    guard phase == "switching-files", let journal = try? decode(BackupRestoreJournal.self, from: file),
                          !journal.rollingBack else { return }
                    if breakRollback { try? save("third", to: live) }
                    else {
                        let work = original.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
                        try? fs.removeItem(at: work.appending(path: "materialized/site/.hidden"))
                    }
                }
                XCTAssertThrowsError(try stack.performBackup(.restore(review, receipt, confirmSharedFiles: true))) {
                    let error = $0 as? BackupFailure
                    XCTAssertNotNil(error?.committed.before)
                    XCTAssertEqual(error?.committed.rollingBack, true)
                    XCTAssertEqual(error?.committed.effect, breakRollback ? nil : .rolledBack)
                    XCTAssertEqual(error?.cleanup.admission, breakRollback ? .failed : .completed)
                }
                XCTAssertEqual(entryIsMissing(file), !breakRollback)
                XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), breakRollback ? "third" : "later")
                if breakRollback {
                    XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .changedFiles)
                    try save("later", to: live)
                    let status = try XCTUnwrap(stack.fullRestoreRecoveries().first)
                    XCTAssertEqual(status.actions, [.continueRollback])
                    let recovery = try XCTUnwrap(status.review)
                    guard case .restored(.rolledBack, _, .completed) = try stack.performBackup(
                        .recover(recovery, .rollback, confirmSharedFiles: true)) else { return XCTFail() }
                    XCTAssertTrue(entryIsMissing(file))
                }
            }
        }
    }
    #endif

    func testPeerPublicationGuardAndDeferredSwitch() throws {
        try withJournal { stack, settings, _, file, journal in
            let other = Site(id: "peer", name: "Peer", path: "peer", kind: .staticSite, database: nil)
            try directory(settings.htdocs.appending(path: "peer"), privateAccess: true)
            try stack.requireBackupPublication([other])
            let publication = Publication([other, journal.site], settings: settings, available: [])
            var started: [String] = []
            XCTAssertThrowsError(try stack.applyApache(settings, publication: publication, started: &started) {}) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("journal", journal.site.id).message)
            }
            XCTAssertTrue(started.isEmpty)
            let base = stack.home.deletingLastPathComponent()
            let target = base.appending(path: "new")
            try directory(target, privateAccess: true)
            let preferences = LocalEnvironmentPreferences(file: base.appending(path: "prefs/environment.json"), defaultHome: stack.home)
            _ = try preferences.schedule(target, from: stack.home)
            let launch = preferences.prepareForLaunch()
            XCTAssertEqual(launch.current.path, stack.home.path)
            XCTAssertEqual(launch.pending?.path, target.path)
            XCTAssertEqual(launch.warning, coreText("environment.switch-deferred", coreText("backupRecovery.pending")))
            try fs.removeItem(at: file)
            XCTAssertEqual(preferences.prepareForLaunch().current.path, target.path)
        }
    }
}

extension FullRestoreRecoveryTests {
    func testCheckedCleanupFailureRetainsJournal() throws {
        try withJournal { stack, settings, vault, file, journal in
            _ = try stack.restoreFullBackup(journal.site, settings: settings, vault: vault, recovery: nil, db: nil)
            let work = stack.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
            try directory(work, privateAccess: true)
            let review = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
            XCTAssertThrowsError(try stack.performBackup(.recover(review, .rollback, confirmSharedFiles: true)))
            XCTAssertThrowsError(try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true))) {
                let failure = $0 as? BackupFailure
                XCTAssertNil(failure?.committed.effect)
                XCTAssertEqual(failure?.cleanup.admission, .failed)
            }
            XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8), "demo")
            let pending = try XCTUnwrap(stack.fullRestoreRecoveries().first)
            XCTAssertEqual(pending.phase, "checked")
            XCTAssertEqual(pending.actions, [.finishChecked])
            XCTAssertNoThrow(try stack.requireBackupReadyForAdmission("demo"))
            try fs.removeItem(at: work)
            guard case .restored(.restored, _, .completed) = try stack.performBackup(
                .recover(XCTUnwrap(pending.review), .resume, confirmSharedFiles: true)) else { return XCTFail() }
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testRecoveryRechecksOwnerBeforeSwitchWithoutAutomaticRollback() throws {
        try withJournal { original, settings, vault, file, journal in
            var stack = original
            let review = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
            let store = GenerationStore(site: journal.site, settings: settings, layout: stack.layout)
            stack.backupCheckpoint = { phase in
                if phase == "switching-files" {
                    try? encode(GenerationState(creationId: UUID(), database: "lw_other"), to: store.stateFile)
                }
            }
            XCTAssertThrowsError(try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true))) {
                XCTAssertNil(($0 as? BackupFailure)?.committed.effect)
                XCTAssertEqual(($0 as? BackupFailure)?.committed.rollingBack, false)
            }
            XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8), "later")
            XCTAssertFalse(entryIsMissing(file))
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .registration)
        }
    }

    func testGUISettingsGuardInsideLock() throws {
        try withJournal { stack, settings, _, _, _ in
            let original = try Data(contentsOf: stack.layout.settings)
            XCTAssertThrowsError(try stack.setPorts(site: 48335, health: 48336, fromDashboard: true))
            XCTAssertTrue(try Data(contentsOf: stack.layout.settings) == original)
            let other = settings.sharedRoot.deletingLastPathComponent().appending(path: "moved")
            try fs.moveItem(at: settings.sharedRoot, to: other)
            XCTAssertThrowsError(try stack.initialize(sharedRoot: other, fromDashboard: true))
            XCTAssertTrue(try Data(contentsOf: stack.layout.settings) == original)
            try fs.moveItem(at: other, to: settings.sharedRoot)
            try stack.setPorts(site: 48335, health: 48336)
            XCTAssertEqual(try stack.settings().sitePort, 48335)
        }
    }

    func testLiveRecoveryRejectsForeignOwnerAndAllowsInterruptedDatabase() throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1" else {
            throw XCTSkip("Requires a private MariaDB fixture")
        }
        try withStaticSite { _, stack, previous in
            let settings = Settings(sharedRoot: previous.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                    sitePort: previous.sitePort, healthPort: previous.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try stack.createSite(id: "sample", kind: .php, database: true)
            let review = try stack.reviewBackupSite("sample")
            let site = review.site
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            try stack.withBackupDatabase(site, settings: settings) { db in
                _ = try XCTUnwrap(db).serverValue("CREATE TABLE lw_sample.probe (n INT PRIMARY KEY) ENGINE=InnoDB")
                _ = try XCTUnwrap(db).serverValue("INSERT INTO lw_sample.probe VALUES (27)")
            }
            _ = try stack.performBackup(.createVault)
            guard case .captured(let candidate, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false, mode: .openExisting)
            try stack.beginBackupRestore(site, settings: settings, vault: vault, id: candidate.generation, recovery: nil)
            try stack.withBackupDatabase(site, settings: settings) { db in
                _ = try XCTUnwrap(db).serverValue("UPDATE lw_sample.probe SET n=31")
                _ = try stack.restoreFullBackup(site, settings: settings, vault: vault, recovery: nil, db: db)
            }
            let file = try stack.backupJournal(site.id)
            var journal = try decode(BackupRestoreJournal.self, from: file)
            let checked = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
            let current = try store.state()
            var foreign = current
            foreign.creationId = UUID()
            try encode(foreign, to: store.stateFile)
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .registration)
            XCTAssertThrowsError(try stack.performBackup(.recover(checked, .rollback, confirmSharedFiles: true)))
            XCTAssertEqual(try store.state().creationId, foreign.creationId)
            XCTAssertFalse(entryIsMissing(file))
            foreign = current
            foreign.database = "lw_other"
            try encode(foreign, to: store.stateFile)
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .registration)
            try store.write(current)
            try stack.withBackupDatabase(site, settings: settings) { db in
                XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "27")
                _ = try XCTUnwrap(db).serverValue("UPDATE lw_sample.probe SET n=53")
            }
            _ = try stack.performBackup(.recover(checked, .resume, confirmSharedFiles: true))
            XCTAssertTrue(entryIsMissing(file))
            try stack.withBackupDatabase(site, settings: settings) { db in
                XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "53")
            }
            // Only an unfinished switch should run the owner check at switching-database.
            journal.phase = "prepared"
            try writePrivateFile(backupJSON(journal), to: file)
            let prepared = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
            let replaced = GenerationState(creationId: UUID(), database: site.database)
            var changed = stack
            changed.backupCheckpoint = { phase in
                if phase == "switching-database" { try? encode(replaced, to: store.stateFile) }
            }
            XCTAssertThrowsError(try changed.performBackup(.recover(prepared, .resume, confirmSharedFiles: true))) {
                XCTAssertNil(($0 as? BackupFailure)?.committed.effect)
                XCTAssertEqual(($0 as? BackupFailure)?.committed.rollingBack, false)
            }
            XCTAssertEqual(try store.state().creationId, replaced.creationId)
            XCTAssertEqual(try stack.fullRestoreRecoveries().first?.notPossible, .registration)
            try store.write(current)
            try stack.withBackupDatabase(site, settings: settings) { db in
                XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "53")
                _ = try XCTUnwrap(db).serverValue("DROP DATABASE lw_sample")
            }
            journal.phase = "switching-database"
            try writePrivateFile(backupJSON(journal), to: file)
            let interrupted = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
            guard case .restored(.rolledBack, _, .completed) = try stack.performBackup(
                .recover(interrupted, .rollback, confirmSharedFiles: true)) else { return XCTFail() }
            try stack.withBackupDatabase(site, settings: settings) { db in
                XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "31")
            }
        }
    }
}

extension FullRestoreRecoveryTests {
    private func restoreCLI(_ stack: LocalStack, site: String, options: [String], code: Int32) throws -> [String: Any] {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
        process.arguments = ["--home", stack.home.path, "site-backup", "restore", "--site", site,
                             "--confirm-shared-files", "--json"] + options
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(process.terminationStatus, code)
        XCTAssertTrue((code == 0 ? stderr : stdout).isEmpty)
        guard process.terminationStatus == code else { return [:] }
        let json = try configurationObject(code == 0 ? stdout : stderr)
        if code != 0 {
            XCTAssertEqual(Array(json.keys), ["error"])
            XCTAssertFalse(try XCTUnwrap(json["error"] as? String).isEmpty)
        }
        return json
    }

    private func withChecked(_ rollback: Bool, _ body: (LocalStack, Settings, BackupVault, URL, BackupRestoreJournal) throws -> Void) throws {
        try withJournal { original, settings, vault, file, journal in
            var stack = original
            if rollback {
                stack.backupCheckpoint = { phase in
                    guard phase == "switching-files",
                          let current = try? decodeUniqueRecord(BackupRestoreJournal.self, from: file), !current.rollingBack else { return }
                    let work = original.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
                    do { try fs.removeItem(at: work.appending(path: "materialized/site/.hidden")) } catch { XCTFail("Injection failed") }
                }
                XCTAssertThrowsError(try stack.restoreFullBackup(journal.site, settings: settings, vault: vault, recovery: nil, db: nil))
            } else {
                _ = try stack.restoreFullBackup(journal.site, settings: settings, vault: vault, recovery: nil, db: nil)
            }
            let done = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
            XCTAssertEqual(done.phase, "checked")
            XCTAssertEqual(done.rollingBack, rollback)
            try body(original, settings, vault, file, done)
        }
    }

    func testSafetyCheckedDamageBlocksGUIAndCLI() throws {
        for rollback in [false, true] {
            for damage in ["truncate", "modify", "append", "missing"] {
                try withChecked(rollback) { stack, settings, vault, file, journal in
                    let review = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
                    let result = try XCTUnwrap(journal.checkedResult)
                    let live = settings.htdocs.appending(path: "demo/.hidden")
                    try save("later update", to: live)
                    let archive = vault.archive(result)
                    let receipt = try BackupFileStamp(vault.receipt(result))
                    let protection = vault.frozen(try vault.record(journal.before))
                    let freeze = try BackupFileStamp(protection)
                    let bytes = try Data(contentsOf: file)
                    var data = try Data(contentsOf: archive)
                    switch damage {
                    case "truncate": data.removeLast()
                    case "modify": data[data.count - 1] ^= 1
                    case "append": data.append(0)
                    default: try fs.removeItem(at: archive)
                    }
                    if damage != "missing" { try data.write(to: archive) }
                    for language in ["ja", "en"] {
                        try Localization.$languageOverride.withValue(language) {
                            let status = try XCTUnwrap(stack.fullRestoreRecoveries().first)
                            XCTAssertTrue(status.actions.isEmpty)
                            XCTAssertTrue(status.guidance?.contains(result.uuidString) == true)
                            let effect = language == "ja" ? (rollback ? "巻き戻しと検証" : "復元と検証")
                                : (rollback ? "rolled back and verified" : "restored and verified")
                            XCTAssertTrue(status.guidance?.contains(effect) == true)
                            let advice = damage == "missing" ? (language == "ja" ? "同期" : "sync")
                                : (language == "ja" ? "新しい完全バックアップ" : "new full backup")
                            XCTAssertTrue(status.guidance?.contains(advice) == true)
                        }
                    }
                    XCTAssertThrowsError(try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true))) {
                        XCTAssertTrue(($0 as? BackupFailure)?.safeDetail.contains(result.uuidString) == true)
                    }
                    let json = try restoreCLI(stack, site: "demo", options: ["--resume"], code: 1)
                    XCTAssertTrue((json["error"] as? String)?.contains(result.uuidString) == true)
                    XCTAssertEqual(try Data(contentsOf: file), bytes)
                    XCTAssertEqual(try BackupFileStamp(protection), freeze)
                    XCTAssertEqual(try BackupFileStamp(vault.receipt(result)), receipt)
                    XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "later update")
                }
            }
        }
    }

    func testSafetyCheckedOtherGenerationAndCLIContract() throws {
        for rollback in [false, true] {
            for missing in [false, true] {
                for gui in [false, true] {
                    try withChecked(rollback) { stack, settings, vault, file, journal in
                        let result = try XCTUnwrap(journal.checkedResult)
                        let other = rollback ? journal.candidate : journal.before
                        let live = settings.htdocs.appending(path: "demo/.hidden")
                        try save("my changes", to: live)
                        if missing { try fs.removeItem(at: vault.generation(other)) }
                        else {
                            let archive = vault.archive(other)
                            var data = try Data(contentsOf: archive)
                            data[data.count - 1] ^= 1
                            try data.write(to: archive)
                        }
                        if gui {
                            let status = try XCTUnwrap(stack.fullRestoreRecoveries().first)
                            XCTAssertTrue(status.notice?.contains(other.uuidString) == true)
                            let review = try XCTUnwrap(status.review)
                            _ = try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true))
                        } else {
                            let options = ["--resume", "--vault", vault.folder.path, "--allow-shared-vault"]
                            _ = try restoreCLI(stack, site: "demo", options: options + ["--generation", result.uuidString], code: 2)
                            let json = try restoreCLI(stack, site: "demo", options: options, code: 0)
                            XCTAssertEqual(json["site"] as? String, "demo")
                            XCTAssertEqual(json["beforeGeneration"] as? String, journal.before.uuidString)
                            XCTAssertTrue((json["notice"] as? String)?.contains(other.uuidString) == true)
                            let rows = try XCTUnwrap(json["generations"] as? [[String: Any]])
                            XCTAssertEqual(rows.count, 1)
                            XCTAssertEqual(rows.first?["generation"] as? String, result.uuidString)
                            XCTAssertEqual(rows.first?["verification"] as? String, "verified")
                            XCTAssertNotNil(rows.first?["pinned"] as? Bool)
                        }
                        XCTAssertTrue(entryIsMissing(file))
                        XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "my changes")
                    }
                }
            }
        }
    }

    func testSafetyCheckedJournalAndGenerationConsistency() throws {
        for fault in ["duplicate", "same", "purpose", "registration", "work"] {
            try withChecked(fault == "purpose") { stack, settings, vault, file, journal in
                var fields = try configurationObject(at: file)
                switch fault {
                case "same": fields["before"] = fields["candidate"]
                case "purpose":
                    let manual = try stack.captureBackup(journal.site, settings: settings, vault: vault, db: nil, purpose: "manual")
                    fields["before"] = manual.generation.uuidString
                case "registration":
                    try stack.createSite(id: "other", kind: .staticSite)
                    let other = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "other" })
                    let foreign = try stack.captureBackup(other, settings: settings, vault: vault, db: nil, purpose: "manual")
                    fields["candidate"] = foreign.generation.uuidString
                case "work":
                    try directory(stack.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString), privateAccess: true)
                default: break
                }
                var data = try JSONSerialization.data(withJSONObject: fields)
                if fault == "duplicate" { data = Data(#"{"phase":"checked","#.utf8) + data.dropFirst() }
                try writePrivateFile(data, to: file)
                if fault != "work" { XCTAssertTrue(try XCTUnwrap(stack.fullRestoreRecoveries().first).actions.isEmpty) }
                _ = try restoreCLI(stack, site: "demo", options: ["--resume"], code: 1)
                XCTAssertEqual(try Data(contentsOf: file), data)
            }
        }
    }

    func testSafetyCheckedRejectsExchangeDuringVerification() throws {
        for item in ["journal", "receipt", "archive"] {
            try withChecked(false) { stack, _, vault, file, journal in
                let review = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
                let target = item == "journal" ? file : (item == "receipt" ? vault.receipt(journal.candidate) : vault.archive(journal.candidate))
                let bytes = try Data(contentsOf: target)
                let stamp = try BackupFileStamp(target)
                let context = BackupContext(progress: { progress in
                    if progress.phase == .reading, progress.bytes == 0, (try? BackupFileStamp(target)) == stamp {
                        do { try writePrivateFile(bytes, to: target) } catch { XCTFail("Exchange failed") }
                    }
                })
                XCTAssertThrowsError(try stack.performBackup(.recover(review, .resume, confirmSharedFiles: true), context: context))
                XCTAssertNotEqual(try BackupFileStamp(target), stamp)
                XCTAssertFalse(entryIsMissing(file))
            }
        }
        try withChecked(false) { stack, _, vault, file, journal in
            let archive = vault.archive(journal.candidate)
            let receipt = try BackupFileStamp(vault.receipt(journal.candidate))
            try writePrivateFile(Data(contentsOf: archive), to: archive)
            let result = try restoreCLI(stack, site: "demo", options: ["--resume"], code: 0)
            let rows = try XCTUnwrap(result["generations"] as? [[String: Any]])
            XCTAssertEqual(rows.first?["verification"] as? String, "unverified")
            XCTAssertEqual(try BackupFileStamp(vault.receipt(journal.candidate)), receipt)
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testSafetyForwardResumeVolumeGuard() throws {
        try withJournal { original, settings, _, file, _ in
            var stack = original
            stack.importStagingDevice = try FolderIdentity(settings.htdocs).device ^ 1
            let bytes = try Data(contentsOf: file)
            XCTAssertThrowsError(try stack.siteBackup(action: "restore", site: "demo", confirmSharedFiles: true, recovery: "resume"))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        try withChecked(false) { original, settings, _, file, _ in
            var stack = original
            stack.importStagingDevice = try FolderIdentity(settings.htdocs).device ^ 1
            _ = try stack.siteBackup(action: "restore", site: "demo", confirmSharedFiles: true, recovery: "resume")
            XCTAssertTrue(entryIsMissing(file))
        }
    }
}

extension FullRestoreRecoveryTests {
    private func withDatabaseRestore(_ body: (LocalStack, Settings, BackupSiteReview, BackupReceipt) throws -> Void) throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1" else {
            throw XCTSkip("Requires a private MariaDB fixture")
        }
        try withStaticSite { _, stack, previous in
            let settings = Settings(sharedRoot: previous.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                    sitePort: previous.sitePort, healthPort: previous.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try stack.createSite(id: "sample", kind: .php, database: true)
            let review = try stack.reviewBackupSite("sample")
            try stack.withBackupDatabase(review.site, settings: settings) { db in
                _ = try XCTUnwrap(db).serverValue("CREATE TABLE lw_sample.probe (n INT PRIMARY KEY) ENGINE=InnoDB")
                _ = try XCTUnwrap(db).serverValue("INSERT INTO lw_sample.probe VALUES (11)")
            }
            for name in ["a", "b", "c"] { try save("saved", to: review.location.appending(path: name)) }
            _ = try stack.performBackup(.createVault)
            guard case .captured(let candidate, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
            for name in ["a", "b", "c"] { try save("live", to: review.location.appending(path: name)) }
            try body(stack, settings, review, candidate)
        }
    }

    func testSafetyLiveDatabaseUntouchedOnFileFailure() throws {
        for failure in ["first", "middle", "interrupted"] {
            try withDatabaseRestore { original, settings, review, receipt in
                let file = try original.backupJournal("sample")
                let store = GenerationStore(site: review.site, settings: settings, layout: original.layout)
                let db = Database(settings: settings, layout: original.layout, service: original.snapshotDatabaseService)
                var stack = original
                stack.backupCheckpoint = { phase in
                    guard phase == "switching-files", let journal = try? decodeUniqueRecord(BackupRestoreJournal.self, from: file) else { return }
                    let work = original.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
                    let staged = work.appending(path: "materialized/site")
                    do {
                        if journal.rollingBack {
                            let first = try String(contentsOf: review.location.appending(path: "a"), encoding: .utf8)
                            XCTAssertEqual(first, failure == "first" ? "live" : "saved")
                            if failure == "interrupted" { try fs.removeItem(at: staged.appending(path: "a")) }
                        } else {
                            _ = try db.serverValue("UPDATE lw_sample.probe SET n=42")
                            try store.write(GenerationState(unsaved: true, selectedHistory: "keep"))
                            try fs.removeItem(at: staged.appending(path: failure == "first" ? "a" : "b"))
                        }
                    } catch { XCTFail("Injection failed") }
                }
                XCTAssertThrowsError(try stack.performBackup(.restore(review, receipt, confirmSharedFiles: true))) {
                    let error = $0 as? BackupFailure
                    XCTAssertEqual(error?.committed.rollingBack, true)
                    XCTAssertEqual(error?.cleanup.admission, failure == "interrupted" ? .failed : .completed)
                }
                if failure == "interrupted" {
                    XCTAssertEqual(try configurationObject(at: file)["databaseSwitchStarted"] as? Bool, false)
                    XCTAssertEqual(try stack.fullRestoreRecoveries().first?.actions, [.continueRollback])
                    _ = try restoreCLI(original, site: "sample", options: ["--rollback"], code: 0)
                }
                XCTAssertTrue(entryIsMissing(file))
                for name in ["a", "b", "c"] {
                    XCTAssertEqual(try String(contentsOf: review.location.appending(path: name), encoding: .utf8), "live")
                }
                XCTAssertEqual(try store.state().selectedHistory, "keep")
                try original.withBackupDatabase(review.site, settings: settings) { db in
                    XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "42")
                }
            }
        }
    }

    func testSafetyLiveDatabasePreparationFailureKeepsLaterWrites() throws {
        try withDatabaseRestore { original, settings, review, receipt in
            var stack = original
            let site = review.site
            let vault = try BackupVault(stack: original, settings: settings, location: nil, allowShared: false, mode: .openExisting)
            let file = try stack.backupJournal(site.id)
            try stack.beginBackupRestore(site, settings: settings, vault: vault, id: receipt.generation, recovery: nil)
            try original.withBackupDatabase(site, settings: settings) { database in
                let db = try XCTUnwrap(database)
                defer { XCTAssertEqual(chmod(db.optionsDirectory.path, 0o700), 0) }
                stack.backupCheckpoint = { phase in
                    guard phase == "before-database-replace" else { return }
                    do {
                        _ = try db.serverValue("UPDATE lw_sample.probe SET n=42")
                        // Refuse connection options until recovery, after the last ownership query.
                        XCTAssertEqual(chmod(db.optionsDirectory.path, 0o500), 0)
                    } catch { XCTFail("Injection failed") }
                }
                XCTAssertThrowsError(try stack.restoreFullBackup(site, settings: settings, vault: vault, recovery: nil, db: db))
                let journal = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
                XCTAssertEqual(journal.phase, "switching-database")
                XCTAssertEqual(journal.databaseSwitchStarted, false)
            }
            _ = try restoreCLI(original, site: site.id, options: ["--rollback"], code: 0)
            XCTAssertTrue(entryIsMissing(file))
            try original.withBackupDatabase(site, settings: settings) { database in
                let db = try XCTUnwrap(database)
                XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42")
                XCTAssertThrowsError(try db.replace(site, sql: file, collation: nil) { throw POSIXError(.EIO) })
                XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42")
            }
        }
    }

    func testSafetyLiveDatabaseStartedAndLegacyJournals() throws {
        try withDatabaseRestore { original, settings, review, receipt in
            let site = review.site
            let vault = try BackupVault(stack: original, settings: settings, location: nil, allowShared: false, mode: .openExisting)
            let file = try original.backupJournal(site.id)
            let saved = original.layout.staging.appending(path: "before-drop")
            var stack = original
            stack.backupCheckpoint = { phase in
                guard phase == "database-switch-started" else { return }
                do { try fs.copyItem(at: file, to: saved) } catch { XCTFail("Checkpoint copy failed") }
            }
            try stack.beginBackupRestore(site, settings: settings, vault: vault, id: receipt.generation, recovery: nil)
            XCTAssertEqual(try configurationObject(at: file)["databaseSwitchStarted"] as? Bool, false)
            try stack.withBackupDatabase(site, settings: settings) { db in
                _ = try XCTUnwrap(db).serverValue("UPDATE lw_sample.probe SET n=17")
                _ = try stack.restoreFullBackup(site, settings: settings, vault: vault, recovery: nil, db: db)
            }
            let checked = try configurationObject(at: file)
            XCTAssertEqual(checked["databaseSwitchStarted"] as? Bool, true)
            var invalid = checked
            invalid.removeValue(forKey: "state")
            try writePrivateFile(JSONSerialization.data(withJSONObject: invalid), to: file)
            _ = try restoreCLI(original, site: site.id, options: ["--resume"], code: 1)
            XCTAssertFalse(entryIsMissing(file))
            for phase in ["rolling-back", "switching-database", "switching-files", "after-drop"] {
                if phase == "after-drop" {
                    // Recreate the on-disk state between DROP and CREATE, using the actual durable checkpoint.
                    XCTAssertEqual(try configurationObject(at: saved)["databaseSwitchStarted"] as? Bool, true)
                    try writePrivateFile(Data(contentsOf: saved), to: file)
                } else {
                    var legacy = checked
                    legacy.removeValue(forKey: "databaseSwitchStarted")
                    legacy["phase"] = phase
                    legacy["rollingBack"] = true
                    try writePrivateFile(JSONSerialization.data(withJSONObject: legacy), to: file)
                }
                try original.withBackupDatabase(site, settings: settings) { db in
                    _ = try XCTUnwrap(db).serverValue(phase == "after-drop" ? "DROP DATABASE lw_sample" : "UPDATE lw_sample.probe SET n=99")
                }
                if phase == "after-drop" {
                    var interrupted = original
                    interrupted.backupCheckpoint = { stage in
                        guard stage == "rolling-back",
                              let record = try? decodeUniqueRecord(BackupRestoreJournal.self, from: file) else { return }
                        let work = original.layout.staging.appending(path: "restore-full-" + record.workID.uuidString)
                        do { try directory(work, privateAccess: true) } catch { XCTFail("Injection failed") }
                    }
                    XCTAssertThrowsError(try interrupted.siteBackup(action: "restore", site: site.id,
                                                                    confirmSharedFiles: true, recovery: "rollback"))
                    let record = try decodeUniqueRecord(BackupRestoreJournal.self, from: file)
                    XCTAssertEqual(record.phase, "rolling-back")
                    XCTAssertEqual(record.databaseSwitchStarted, true)
                    try removeEmptyDirectory(original.layout.staging.appending(path: "restore-full-" + record.workID.uuidString))
                }
                _ = try restoreCLI(original, site: site.id, options: ["--rollback"], code: 0)
                XCTAssertTrue(entryIsMissing(file))
                try original.withBackupDatabase(site, settings: settings) { db in
                    XCTAssertEqual(try XCTUnwrap(db).serverValue("SELECT n FROM lw_sample.probe"), "17")
                }
            }
        }
    }
}
