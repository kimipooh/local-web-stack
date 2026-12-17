import Darwin
import Foundation
import XCTest
import os
@testable import LocalWebCore

#if DEBUG
final class PreDeleteLiveTests: XCTestCase {
    private func withLiveStack(_ body: (LocalStack, Settings) throws -> Void) throws {
        guard ProcessInfo.processInfo.environment["LOCALWEB_TEST_LIVE_DUPLICATE"] == "1",
              let prefix = Discovery.brewPrefix() else { throw XCTSkip("Requires isolated MariaDB and PHP") }
        try withStaticSite { _, stack, original in
            let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: prefix,
                                    sitePort: original.sitePort, healthPort: original.healthPort)
            try encode(settings, to: stack.layout.settings)
            defer { _ = try? stack.stop() }
            try body(stack, settings)
        }
    }

    private func withDatabase(php: String? = nil, id: String = "sample",
                              _ body: (LocalStack, Settings, Site, Database) throws -> Void) throws {
        try withLiveStack { stack, settings in
            if let php, stack.installations(settings)[php] == nil { throw XCTSkip("Requires PHP \(php)") }
            try stack.createSite(id: id, kind: .php, php: php, database: true)
            let site = try registered(settings, id)
            let db = Database(settings: settings, layout: stack.layout)
            var started = [String]()
            try stack.startDatabase(db, started: &started, purpose: .saveExisting)
            try body(stack, settings, site, db)
        }
    }

    private func review(_ stack: LocalStack) throws -> PreDeleteReview {
        try stack.reviewPreDelete(stack.siteDeletionPlan(id: "sample"))
    }

    private func check(_ stack: LocalStack, _ result: PreDeleteResult) throws -> VerifiedBackupFile {
        XCTAssertFalse(try SiteRegistry(stack.settings()).sites.contains { $0.id == "sample" })
        return try checkReceipt(stack, result.backup.receipt, database: true)
    }

    private func checkReceipt(_ stack: LocalStack, _ receipt: BackupReceipt, database: Bool) throws -> VerifiedBackupFile {
        let row = try XCTUnwrap(stack.siteBackup(action: "list").generations.first { $0.generation == receipt.generation })
        XCTAssertTrue(row.pinned)
        XCTAssertEqual(row.verification, "verified")
        XCTAssertEqual(row.purpose, "pre-delete")
        let (manifest, digest) = try SiteBackupArchive.read(receipt.archive)
        XCTAssertTrue(digest == receipt.manifestSHA256)
        XCTAssertEqual(manifest.hasDatabase, database)
        XCTAssertTrue(manifest.members.allSatisfy { $0.path == "site" || $0.path.hasPrefix("site/") || $0.path == "database.sql" })
        XCTAssertEqual(manifest.members.filter { $0.path == "database.sql" }.count, database ? 1 : 0)
        return try stack.reviewGeneration(receipt)
    }

    func testDumpFailureDBMutationRetryAndSchemaChoice() throws {
        try withDatabase { stack, settings, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT PRIMARY KEY) ENGINE=InnoDB")
            _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (27)")
            let before = try Data(contentsOf: settings.sites)
            let folder = settings.htdocs.appending(path: site.path)
            let identity = try FolderIdentity(folder)
            let state = GenerationStore(site: site, settings: settings, layout: stack.layout).stateFile
            let saved = try Data(contentsOf: state)
            let plan = try review(stack)
            XCTAssertNil(plan.neededBytes)
            var failure = BackupContext()
            failure.preDeleteCheckpoint = { if $0 == "dump" { throw POSIXError(.EIO) } }
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(plan, context: failure)) {
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .dump)
            }
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "27")
            XCTAssertTrue(try stack.siteBackup(action: "list").generations.isEmpty)
            for event in ["owner", "admin"] {
                failure.preDeleteCheckpoint = { step in
                    guard step == "verified" else { return }
                    if event == "owner" {
                        var changed = try JSONDecoder().decode(GenerationState.self, from: saved)
                        changed.creationId = UUID()
                        try encode(changed, to: state)
                    } else {
                        let hold = DatabaseAdminHold(directory: try DatabaseDirectoryRegistration(layout: stack.layout, settings: settings))
                        try writePrivateFile(backupJSON(hold), to: stack.databaseHoldFile)
                    }
                }
                XCTAssertThrowsError(try stack.deleteSiteWithBackup(self.review(stack), context: failure)) {
                    let failure = $0 as? PreDeleteFailure
                    XCTAssertNotNil(failure?.backup)
                    XCTAssertFalse(failure?.nextStep.isEmpty ?? true)
                    if event == "admin" { XCTAssertEqual(failure?.cause, .admin) }
                }
                XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "27")
                XCTAssertEqual(try Data(contentsOf: settings.sites), before)
                XCTAssertEqual(try FolderIdentity(folder), identity)
                XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
                XCTAssertTrue(try stack.deletionRecords().isEmpty)
                if event == "owner" { try writePrivateFile(saved, to: state) }
                else { try fs.removeItem(at: stack.databaseHoldFile) }
            }
            let second = try review(stack)
            failure.preDeleteCheckpoint = { if $0 == "verified" { _ = try db.serverValue("UPDATE lw_sample.probe SET n=28") } }
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(second, context: failure)) {
                XCTAssertNotNil(($0 as? PreDeleteFailure)?.backup)
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .changed)
            }
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "28")
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertEqual(try Data(contentsOf: state), saved)
            XCTAssertEqual(try FolderIdentity(folder), identity)
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
            let request = stack.layout.staging.appending(path: "cancel")
            failure = BackupContext(cancelled: { !entryIsMissing(request) })
            let verified = stack.layout.staging.appending(path: "verified")
            failure.preDeleteCheckpoint = { step in
                if step == "verified" { try save("ready", to: verified) }
                if step == "comparison", !entryIsMissing(verified) { try save("cancel", to: request) }
            }
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(self.review(stack), context: failure)) {
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .cancelled)
            }
            XCTAssertFalse(entryIsMissing(request))
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "28")
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 2)
            try stack.stop("mariadb")
            let result = try stack.deleteSiteWithBackup(review(stack))
            XCTAssertTrue(result.reused)
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 2)
            let input = try check(stack, result)
            let sql = try XCTUnwrap(stack.listLocalArchives().first { $0.kind == .deletedSQL })
            XCTAssertEqual(sql.integrity, .trailerOnly)
            try stack.createSite(id: site.id, path: "replacement", kind: .php, database: true)
            let other = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == site.id })
            XCTAssertNotEqual(other.creationId, input.creationId)
            let occupied = BackupImportTarget(id: "alternate", path: "elsewhere", schema: "lw_sample")
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(input, occupied))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.schemaUsed))
            let choice = BackupImportTarget(id: "alternate", path: "elsewhere", schema: "lw_custom", name: "Prior", php: site.php)
            guard case .importPlanned(.ready(let restore)) = try stack.performBackup(.planImport(input, choice)),
                  case .imported(let restored, _) = try stack.performBackup(.confirmImport(restore.review)) else { return XCTFail() }
            let copy = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == restored.id })
            XCTAssertEqual(copy.name, "Prior")
            XCTAssertEqual(copy.php, site.php)
            XCTAssertEqual(copy.database, choice.schema)
            try stack.withBackupDatabase(copy, settings: settings) { connection in
                let current = try XCTUnwrap(connection)
                XCTAssertEqual(try current.serverValue("SELECT n FROM lw_custom.probe"), "28")
                XCTAssertTrue(try current.contains(other))
            }
        }
    }

    func testReviewChangeAfterComparisonStopsBeforeRemoval() throws {
        try withDatabase { stack, settings, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
            let registration = try Data(contentsOf: settings.sites)
            var context = BackupContext()
            context.preDeleteCheckpoint = { point in
                if point == "comparison" { _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (42)") }
            }
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(review(stack), context: context))
            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
            XCTAssertFalse(entryIsMissing(siteConfig(site.id, layout: stack.layout)))
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42")
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 1)
            if !(try stack.deletionRecords()).isEmpty {
                XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
            }
        }
    }

    func testReviewKilledDropsDoNotDeleteRecreatedResources() throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        guard executable.lastPathComponent == "Runner", let parent = env["LOCALWEB_SERVICE_TEST_DIR"] else {
            throw XCTSkip("Requires the isolated test runner")
        }
        if let name = env["LWS_DROP_FIXTURE"], let point = env["LWS_DROP_STEP"] {
            guard matches(name, #"^t[A-Za-z0-9]{6}\z"#) else { return XCTFail() }
            var stack = LocalStack(home: URL(fileURLWithPath: parent).appending(path: name + "/local"))
            stack.deletionCheckpoint = { if $0 == point { kill(getpid(), SIGKILL) } }
            _ = try stack.deleteSiteWithBackup(review(stack))
            return XCTFail("Checkpoint was missed")
        }
        for point in ["after-database", "after-account"] {
            try withDatabase { stack, _, site, db in
                _ = try db.serverValue("CREATE TABLE lw_sample.original (n INT)")
                let child = Process()
                child.executableURL = executable
                child.arguments = ["PreDeleteLiveTests.testReviewKilledDropsDoNotDeleteRecreatedResources"]
                let root = stack.layout.root.deletingLastPathComponent()
                child.environment = env.merging(["LWS_DROP_FIXTURE": root.lastPathComponent, "LWS_DROP_STEP": point]) { _, new in new }
                child.standardOutput = FileHandle.nullDevice
                try child.run()
                child.waitUntilExit()
                XCTAssertEqual(child.terminationReason, .uncaughtSignal)
                XCTAssertEqual(child.terminationStatus, SIGKILL)
                XCTAssertFalse(try db.contains(site))
                if point == "after-database" {
                    _ = try db.serverValue("CREATE DATABASE lw_sample")
                    _ = try db.serverValue("CREATE TABLE lw_sample.replacement (n INT)")
                } else {
                    XCTAssertTrue(try db.databaseAdminQuery("CREATE USER 'lw_sample'@'localhost' ACCOUNT LOCK;").ok)
                }
                XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                XCTAssertFalse(try stack.deletionRecords().isEmpty)
                if point == "after-database" { XCTAssertTrue(try db.contains(site)) }
                XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_sample' AND Host='localhost'"), "1")
            }
        }
    }

    func testC1RetryAfterSQLRotation() throws { try checkRotatedSQL(retry: true) }
    func testC1ResumeAfterSQLRotation() throws { try checkRotatedSQL(retry: false) }

    private func checkRotatedSQL(retry: Bool) throws {
        try withDatabase { stack, _, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT); INSERT INTO lw_sample.probe VALUES (123)")
            XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true) { _ in throw POSIXError(.EIO) })
            let record = try XCTUnwrap(stack.deletionRecords().first)
            let backup = record.backup(stack.layout)
            let retained = stack.layout.backups.appending(path: "deleted-sample-\(UUID()).sql")
            let other = stack.layout.backups.appending(path: "deleted-other-\(UUID()).sql")
            try fs.moveItem(at: backup, to: other)
            try fs.createSymbolicLink(at: retained, withDestinationURL: other)
            func complete() throws {
                if retry { try stack.deleteSite(id: site.id, confirmedPlan: stack.siteDeletionPlan(id: site.id)) }
                else { try stack.resumeDeletion(id: site.id) { _ in nil } }
            }
            XCTAssertThrowsError(try complete())
            XCTAssertTrue(try db.contains(site))
            try fs.removeItem(at: retained)
            try fs.moveItem(at: other, to: retained)
            let candidate = try XCTUnwrap(stack.listLocalArchives().first { $0.id == retained.lastPathComponent })
            XCTAssertEqual(candidate.protection, .referenced)
            XCTAssertEqual(try stack.inspectLocalArchive(candidate).protection, .referenced)
            guard case .stopped(.referenced, _, let removed, _) = stack.deleteLocalArchive(candidate, confirmed: true)
            else { return XCTFail("Rotated recovery SQL must stay protected") }
            XCTAssertTrue(removed.isEmpty)
            _ = try db.serverValue("UPDATE lw_sample.probe SET n=456")
            try complete()
            XCTAssertEqual(try fileDigest(retained).sha256, record.backupHash)
            XCTAssertTrue(try Data(contentsOf: backup).range(of: Data("(456)".utf8)) != nil)
            XCTAssertFalse(try db.contains(site))
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
        }
    }

    func testC3RetainedAccountNoticeSurvivesResume() throws {
        try withDatabase { stack, _, site, db in
            try db.dropDatabase("lw_sample")
            try db.dropAccount("lw_sample")
            XCTAssertTrue(try db.databaseAdminQuery("CREATE USER 'lw_sample'@'localhost' ACCOUNT LOCK").ok)
            var stopping = stack
            stopping.deletionCheckpoint = { if $0 == "before-cleanup" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try stopping.deleteSite(id: site.id))
            let plan = try stack.resumeDeletionPlan(id: site.id)
            let notice = try stack.resumeDeletionWithNotice(id: site.id, planToken: plan.token)
            XCTAssertEqual(notice, coreText("deletionRecovery.account-retained", "lw_sample"))
            XCTAssertTrue(try db.accountExists("lw_sample"))
        }
    }

    func testReviewedRetrySavesCurrentRowsAndRetainsEarlierSQL() throws {
        try withDatabase { stack, settings, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT); INSERT INTO lw_sample.probe VALUES (123)")
            XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true) { _ in throw POSIXError(.EIO) })
            let record = try XCTUnwrap(stack.deletionRecords().first)
            XCTAssertTrue(record.mayReviewAgain)
            let original = try Data(contentsOf: record.backup(stack.layout))
            _ = try db.serverValue("UPDATE lw_sample.probe SET n=456")
            let plan = try stack.siteDeletionPlan(id: site.id)
            try stack.deleteSite(id: site.id, confirmedPlan: plan)
            XCTAssertFalse(try db.contains(site))
            let copies = try fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "sql" }.map { try Data(contentsOf: $0) }
            XCTAssertEqual(copies.count, 2)
            XCTAssertTrue(copies.contains(original))
            XCTAssertTrue(copies.contains { $0.range(of: Data("(456)".utf8)) != nil })
            XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == site.id })
        }
    }

    func testReviewMissingAccountBeforeAndAfterDrop() throws {
        for point in ["before-database", "before-account"] {
            try withDatabase { stack, _, site, db in
                var stopping = stack
                stopping.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                XCTAssertThrowsError(try stopping.deleteSite(id: site.id))
                try db.dropAccount("lw_sample")
                if point == "before-database" {
                    XCTAssertThrowsError(try stack.resumeDeletion(id: site.id)) {
                        XCTAssertTrue($0.localizedDescription.contains("lw_sample"))
                    }
                    XCTAssertTrue(try db.contains(site))
                    XCTAssertEqual(try stack.interruptedDeletions(), [site.id])
                } else {
                    try stack.resumeDeletion(id: site.id)
                    XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
                }
            }
        }
    }

    func testReviewAccountWithoutDatabase() throws {
        for replaced in [false, true] {
            try withDatabase { stack, _, site, db in
                try db.dropDatabase("lw_sample")
                if replaced {
                    try db.dropAccount("lw_sample")
                    XCTAssertTrue(try db.databaseAdminQuery("CREATE USER 'lw_sample'@'localhost' ACCOUNT LOCK").ok)
                }
                let notice = try stack.deleteSite(id: site.id)
                XCTAssertEqual(try db.deletionAccountSQL("lw_sample") != nil, replaced)
                if replaced { XCTAssertTrue(notice?.contains("lw_sample") == true) }
            }
        }
    }

    func testReviewResumeChecksBeforeRemovingSettings() throws {
        for change in ["folder", "database"] {
            try withDatabase { stack, settings, site, db in
                var stopping = stack
                stopping.deletionCheckpoint = { if $0 == "after-backup" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try stopping.deleteSiteWithBackup(review(stack)))
                let paths = [settings.sites, siteConfig(site.id, layout: stack.layout), stack.layout.account]
                let before = try paths.map { try Data(contentsOf: $0) }
                if change == "folder" { try save("new", to: settings.htdocs.appending(path: site.path + "/late")) }
                else { _ = try db.serverValue("CREATE TABLE lw_sample.late (n INT)") }
                XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                for (path, bytes) in zip(paths, before) { XCTAssertTrue((try? Data(contentsOf: path)) == bytes, change) }
                XCTAssertTrue(try db.contains(site))
            }
        }
    }

    func testReviewDumpPaddedHour() throws {
        try withDatabase { stack, _, _, db in
            let trace = OSAllocatedUnfairLock(initialState: (phase: "review", last: "database-ready", reached: false))
            func diagnostic(_ error: Error? = nil) -> String {
                let stage = trace.withLock { $0 }
                let failure = error as? PreDeleteFailure
                let cause = failure?.cause.rawValue ?? error.map { String(describing: type(of: $0)) } ?? "none"
                let files = try? stack.deletionFiles()
                let records = files.map { "readable=\($0.entries.count) unreadable=\($0.problemMessages.count)" } ?? "listing-failed"
                return "cause=\(cause) phase=\(failure?.phase.rawValue ?? stage.phase) backup=\(failure?.backup != nil) " +
                    "last=\(stage.last) after-backup=\(stage.reached) \(records)"
            }
            let plan: PreDeleteReview
            do { plan = try review(stack) }
            catch { return XCTFail(diagnostic(error)) }
            trace.withLock { $0.last = "review" }
            var context = BackupContext(progress: { progress in
                trace.withLock { $0.phase = progress.phase.rawValue }
            })
            context.preDeleteCheckpoint = { point in trace.withLock { $0.last = point } }
            var stopping = stack
            stopping.deletionCheckpoint = { point in
                trace.withLock { $0.last = point }
                if point == "after-backup" {
                    trace.withLock { $0.reached = true }
                    throw DeletionInterruption()
                }
            }
            let interrupted: PreDeleteFailure
            do {
                _ = try stopping.deleteSiteWithBackup(plan, context: context)
                return XCTFail("Expected interruption. " + diagnostic())
            } catch let failure as PreDeleteFailure { interrupted = failure }
            catch { return XCTFail(diagnostic(error)) }
            guard trace.withLock({ $0.reached }), interrupted.cause == .deletion,
                  interrupted.phase == .deletingSite, interrupted.backup != nil else {
                return XCTFail(diagnostic(interrupted))
            }
            do {
                let files = try stack.deletionFiles()
                guard files.problemMessages.isEmpty, files.entries.count == 1, let record = files.entries.first?.record,
                      let backup = record.fullBackup, backup.receipt == interrupted.backup else {
                    return XCTFail("Missing, unreadable or unexpected record. " + diagnostic(interrupted))
                }
                trace.withLock { $0.last = "record-read" }
                let sql = record.backup(stack.layout)
                let data = try Data(contentsOf: sql)
                let end = try XCTUnwrap(data.range(of: Data("\n-- Dump completed".utf8), options: .backwards))
                let trailer = Data("\n-- Dump completed on 2026-01-01  7:00:00\n".utf8)
                try (data[..<end.lowerBound] + trailer).write(to: sql)
                trace.withLock { $0.last = "padded-hour-written" }
                try stack.verifyDeletionDump(sql, schema: "lw_sample", db: db, saved: backup)
                trace.withLock { $0.last = "padded-hour-verified" }
                try (data[..<end.lowerBound] + Data("\n-- other".utf8) + trailer).write(to: sql)
                XCTAssertThrowsError(try stack.verifyDeletionDump(sql, schema: "lw_sample", db: db, saved: backup),
                                     diagnostic(interrupted))
            } catch {
                XCTFail("Verification error \(type(of: error)). " + diagnostic(interrupted))
            }
        }
    }

    func testReviewVaultLostBeforeDrop() throws {
        for resume in [false, true] {
            try withDatabase { stack, _, site, db in
                var stopping = stack
                stopping.deletionCheckpoint = { point in
                    if point == "before-database" {
                        let saved = try XCTUnwrap(stack.deletionRecords().first?.fullBackup)
                        try fs.moveItem(at: saved.location, to: stack.layout.backups.appending(path: "offline.lws"))
                    }
                }
                if resume {
                    var first = stack
                    first.deletionCheckpoint = { if $0 == "before-database" { throw DeletionInterruption() } }
                    XCTAssertThrowsError(try first.deleteSiteWithBackup(review(stack)))
                    XCTAssertThrowsError(try stopping.resumeDeletion(id: site.id))
                } else {
                    XCTAssertThrowsError(try stopping.deleteSiteWithBackup(review(stack)))
                }
                XCTAssertTrue(try db.contains(site))
                XCTAssertTrue(try db.deletionAccountSQL("lw_sample") != nil)
            }
        }
    }

    func testReviewImportChecksAccountBeforeRegistrationAndRollback() throws {
        try withDatabase { stack, settings, _, db in
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            for id in ["changed", "locked"] {
                let schema = "lw_" + id
                let target = BackupImportTarget(id: id, path: id, schema: schema)
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                var context = BackupContext()
                context.beforeImportSwap = {
                    XCTAssertTrue(try db.databaseAdminQuery("ALTER USER '\(schema)'@'localhost' ACCOUNT LOCK").ok)
                    if id == "locked" { throw POSIXError(.EIO) }
                }
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context)) { error in
                    guard let failure = error as? BackupFailure else { return XCTFail() }
                    XCTAssertEqual(failure.cleanup.retainedDatabase, schema)
                    XCTAssertEqual(failure.cleanup.retainedAccount, schema)
                    XCTAssertFalse(failure.cleanup.leftovers.contains { $0.path == plan.destination })
                    XCTAssertTrue(failure.cleanup.leftovers.contains { $0.path == siteConfig(id, layout: stack.layout) })
                }
                XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == id })
                XCTAssertTrue(entryIsMissing(plan.destination))
                XCTAssertTrue(try db.deletionAccountSQL(schema) != nil)
                XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='\(schema)'"), "1")
            }
        }
    }

    func testFailedSnapshotPreflightKeepsConfiguration() throws {
        try withDatabase { stack, settings, _, _ in
            let file = stack.layout.config.appending(path: "my-save.cnf")
            let main = try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
            try writePrivateFile(Data(), to: file)
            try stack.removeStoppedSnapshotConfiguration()
            XCTAssertTrue(entryIsMissing(file))
            XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), main)
            try stack.stop()
            let control = stack.layout.data.appending(path: "aria_log_control")
            let held = stack.layout.backups.appending(path: "held-control")
            try fs.moveItem(at: control, to: held)
            XCTAssertThrowsError(try stack.withStoppedDatabase(settings) { _ in XCTFail("Unexpected start") })
            try fs.moveItem(at: held, to: control)
            XCTAssertFalse(entryIsMissing(file))
            try stack.withStoppedDatabase(settings) { _ in XCTAssertFalse(entryIsMissing(file)) }
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testTemporaryBackupServerRemovesConfigurationOnFailureAndSuccess() throws {
        try withDatabase { stack, settings, site, _ in
            try stack.stop()
            let file = stack.layout.config.appending(path: "my-save.cnf")
            XCTAssertThrowsError(try stack.withBackupDatabase(site, settings: settings) { _ in throw POSIXError(.EIO) })
            XCTAssertTrue(entryIsMissing(file))
            try stack.withBackupDatabase(site, settings: settings) { _ in XCTAssertFalse(entryIsMissing(file)) }
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testOrdinaryResumeChecksDatabaseBeforeMovingAnything() throws {
        try withDatabase { stack, settings, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
            XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true) { _ in throw POSIXError(.EIO) })
            _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (42)")
            let files = [settings.sites, siteConfig(site.id, layout: stack.layout), stack.layout.account]
            let prior = try files.map { try Data(contentsOf: $0) }
            XCTAssertThrowsError(try stack.resumeDeletion(id: site.id) { _ in XCTFail("Unexpected trash"); return nil }) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("deletionRecovery.review-resume")))
            }
            for (url, data) in zip(files, prior) { XCTAssertTrue((try? Data(contentsOf: url)) == data) }
            XCTAssertEqual(try FolderIdentity(settings.htdocs.appending(path: site.path)), site.folderIdentity)
            XCTAssertEqual(try stack.deletionRecords().first?.mayReviewAgain, true)
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42")
            try stack.deleteSite(id: site.id, confirmedPlan: stack.siteDeletionPlan(id: site.id))
            XCTAssertFalse(try db.contains(site))
        }
    }

    func testRetryStoppedAfterRotationCanContinue() throws {
        for review in [false, true] {
            try withDatabase { stack, _, site, db in
                _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
                XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true) { _ in throw POSIXError(.EIO) })
                _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (42)")
                XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                XCTAssertEqual(try stack.deletionRecords().first?.step, .generations)
                var stopping = stack
                stopping.deletionCheckpoint = { if $0 == "after-retry-rotation" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try stopping.deleteSite(id: site.id, confirmedPlan: stack.siteDeletionPlan(id: site.id)))
                let record = try XCTUnwrap(stack.deletionRecords().first)
                XCTAssertTrue(record.mayReviewAgain)
                XCTAssertTrue(entryIsMissing(record.backup(stack.layout)))
                XCTAssertTrue(try db.contains(site))
                if review { try stack.deleteSite(id: site.id, confirmedPlan: stack.siteDeletionPlan(id: site.id)) }
                else { try stack.resumeDeletion(id: site.id) { _ in nil } }
                XCTAssertFalse(try db.contains(site))
                XCTAssertTrue(try stack.deletionRecords().isEmpty)
                let copies = try fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "sql" }.map { try Data(contentsOf: $0) }
                XCTAssertEqual(copies.count, 2)
                XCTAssertTrue(copies.contains { $0.range(of: Data("(42)".utf8)) != nil })
            }
        }
    }

    func testLegacyUnchangedDatabaseResumesBeforeGenerations() throws {
        try withDatabase { stack, _, site, db in
            var stopping = stack
            stopping.deletionCheckpoint = { if $0 == "before-generations" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try stopping.deleteSite(id: site.id))
            let file = try XCTUnwrap(stack.deletionRecords().first).file(stack.layout)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            json["step"] = json.removeValue(forKey: "guardedStep")
            json["accountDigest"] = nil
            try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
            try stack.resumeDeletion(id: site.id)
            XCTAssertFalse(try db.contains(site))
        }
    }

    func testFirstComparisonRestoresTrashAndProtectedDeletionCanBeReviewedAgain() throws {
        for protected in [false, true] {
            try withDatabase { stack, settings, site, db in
                _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT) ENGINE=InnoDB")
                var deleting = stack
                deleting.deletionCheckpoint = { point in
                    if point == "before-database" { _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (42)") }
                }
                if protected {
                    XCTAssertThrowsError(try deleting.deleteSiteWithBackup(review(stack)))
                } else {
                    XCTAssertThrowsError(try deleting.deleteSite(id: site.id, deleteFolder: true) { folder in
                        let target = stack.layout.root.appending(path: "trashed")
                        try fs.moveItem(at: folder, to: target)
                        return target
                    })
                }
                XCTAssertTrue(try SiteRegistry(settings).sites.contains(site))
                XCTAssertEqual(try FolderIdentity(settings.htdocs.appending(path: site.path)), site.folderIdentity)
                XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42")
                let saved = try XCTUnwrap(stack.deletionRecords().first)
                XCTAssertEqual(saved.mayReviewAgain, !protected)
                XCTAssertEqual(saved.step, .backup)
                if protected {
                    let receipt = try XCTUnwrap(saved.fullBackup?.receipt)
                    try stack.discardDeletionRecord(id: site.id, planToken: XCTUnwrap(stack.resumeDeletionPlan(id: site.id).token))
                    let next = try stack.deleteSiteWithBackup(review(stack))
                    XCTAssertNotEqual(next.backup.receipt.generation, receipt.generation)
                    XCTAssertFalse(entryIsMissing(receipt.archive))
                }
            }
        }
    }

    func testFirstDropRechecksRowsAndAccount() throws {
        for changeAccount in [false, true] {
            try withDatabase { stack, _, site, db in
                _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
                var deleting = stack
                deleting.deletionCheckpoint = { point in
                    guard point == "before-database" else { return }
                    if changeAccount {
                        _ = try db.serverValue("ALTER USER 'lw_sample'@'localhost' ACCOUNT LOCK")
                    } else {
                        _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (42)")
                    }
                }
                XCTAssertThrowsError(try deleting.deleteSite(id: site.id)) {
                    let key = changeAccount ? "deletionRecovery.account-changed" : "deletionRecovery.database-changed"
                    XCTAssertTrue($0.localizedDescription.contains(coreText(key, "lw_sample")))
                }
                XCTAssertTrue(try db.contains(site))
                XCTAssertTrue(try db.accountExists("lw_sample"))
                XCTAssertEqual(try stack.deletionRecords().first?.step, .backup)
                XCTAssertEqual(try stack.deletionRecords().first?.mayReviewAgain, true)
                if !changeAccount { XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "42") }
                try stack.deleteSite(id: site.id, confirmedPlan: stack.siteDeletionPlan(id: site.id))
                XCTAssertTrue(try stack.deletionRecords().isEmpty)
            }
        }
    }

    func testReviewDatabaseAndAccountChecksOnResume() throws {
        for point in ["before-database", "before-account"] {
            try withDatabase { stack, settings, site, db in
                _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
                var stopping = stack
                stopping.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                XCTAssertThrowsError(try stopping.deleteSiteWithBackup(review(stack)))
                let original = try Data(contentsOf: settings.sites)
                let peer = #",{"id":"legacy","kind":"other","path":"other","database":null,"config":["LW_SAMPLE"]}]"#
                try (original.dropLast() + Data(peer.utf8)).write(to: settings.sites)
                XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                XCTAssertEqual(try db.contains(site), point == "before-database")
                XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_sample'"), "1")
                try original.write(to: settings.sites)
                if point == "before-database" {
                    _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (1)")
                    XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
                    XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "1")
                } else {
                    try stack.resumeDeletion(id: site.id)
                    XCTAssertTrue(try stack.deletionRecords().isEmpty)
                }
            }
        }
    }

    func testReviewCleanupFailureReturnsDeletedWithNotice() throws {
        try withDatabase { stack, settings, site, _ in
            try stack.stop("mariadb")
            let lease = stack.layout.state.appending(path: ".full-db-lease")
            let context = BackupContext(progress: { event in
                if event.phase == .databaseRelease { try? writePrivateFile(Data("{}".utf8), to: lease) }
            })
            let result = try stack.deleteSiteWithBackup(review(stack), context: context)
            XCTAssertNotNil(result.notice)
            XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == site.id })
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            XCTAssertFalse(entryIsMissing(result.backup.location))
        }
    }

    func testReviewRollbackAfterRegistryEdit() throws {
        for claim in ["unrelated", "id", "path", "database"] {
            try withDatabase { stack, settings, _, db in
                let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
                let target = BackupImportTarget(id: "copy", path: "copy", schema: "lw_copy")
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites)) as? [[String: Any]])
                rows[0]["name"] = "Edited elsewhere"
                let keep = claim != "unrelated"
                if keep {
                    rows.append(["kind": "php", "name": "Peer", "php": "8.3", "id": claim == "id" ? "copy" : "peer",
                                 "path": claim == "path" ? "copy" : "peer",
                                 "database": claim == "database" ? "lw_copy" : "lw_peer"])
                }
                let edited = try JSONSerialization.data(withJSONObject: rows)
                var context = BackupContext()
                context.beforeImportSwap = { try edited.write(to: settings.sites) }
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context)) { error in
                    let cleanup = (error as? BackupFailure)?.cleanup
                    XCTAssertEqual(cleanup?.retainedDatabase, keep ? "lw_copy" : nil)
                    XCTAssertEqual(cleanup?.retainedAccount, keep ? "lw_copy" : nil)
                    let leftovers = cleanup?.leftovers ?? []
                    for path in [siteConfig("copy", layout: stack.layout), stack.layout.state.appending(path: "copy.json"), stack.layout.account] {
                        XCTAssertEqual(leftovers.contains { $0.path.path == path.path }, keep, claim)
                    }
                    XCTAssertEqual(leftovers.contains { $0.path.path == plan.destination.path }, keep, claim)
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), edited)
                _ = try SiteRegistry.checked(settings)
                for path in [plan.destination, siteConfig("copy", layout: stack.layout), stack.layout.state.appending(path: "copy.json")] {
                    XCTAssertEqual(entryIsMissing(path), !keep, claim)
                }
                XCTAssertEqual(try decode(Accounts.self, from: stack.layout.account).sites["copy"] != nil, keep, claim)
                XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='lw_copy'"), keep ? "1" : "0", claim)
                XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_copy'"), keep ? "1" : "0", claim)
            }
        }
    }

    func testReviewLegacyDeletionAccount() throws {
        for point in ["before-database", "before-account"] {
            for replaced in [false, true] {
                try withDatabase { stack, _, site, db in
                    _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT)")
                    let credentials = try Data(contentsOf: stack.layout.account)
                    var stopping = stack
                    stopping.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                    XCTAssertThrowsError(try stopping.deleteSite(id: site.id))
                    var record = try XCTUnwrap(stack.deletionRecords().first)
                    XCTAssertEqual("before-" + record.step.rawValue, point)
                    record.accountDigest = nil
                    try encode(record, to: record.file(stack.layout))
                    let moved = record.work(stack.layout).appending(path: "db.php")
                    let original = try Data(contentsOf: moved)
                    try writePrivateFile(Data("changed".utf8), to: moved)
                    XCTAssertThrowsError(try stack.resumeDeletion(id: site.id)) {
                        XCTAssertEqual($0.localizedDescription, coreText("deletionRecovery.account-unverified", "lw_sample"))
                    }
                    XCTAssertEqual(try db.contains(site), point == "before-database")
                    try writePrivateFile(original, to: moved)
                    if point == "before-account" {
                        try writePrivateFile(credentials, to: stack.layout.account)
                    }
                    if replaced {
                        try db.dropAccount("lw_sample")
                        XCTAssertTrue(try db.databaseAdminQuery("CREATE USER 'lw_sample'@'localhost' IDENTIFIED BY '\(randomSecret())';").ok)
                        XCTAssertThrowsError(try stack.resumeDeletion(id: site.id)) {
                            XCTAssertEqual($0.localizedDescription, coreText("deletionRecovery.account-unverified", "lw_sample"))
                        }
                        XCTAssertEqual(try stack.deletionRecords().first?.transaction, record.transaction)
                    } else {
                        try stack.resumeDeletion(id: site.id)
                        XCTAssertTrue(try stack.deletionRecords().isEmpty)
                    }
                    XCTAssertEqual(try db.contains(site), replaced && point == "before-database")
                    XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_sample'"), replaced ? "1" : "0")
                }
            }
        }
    }

    func testReviewAbsentDeletionAccountAppears() throws {
        try withDatabase { stack, _, site, db in
            let credential = try XCTUnwrap(decode(Accounts.self, from: stack.layout.account).sites[site.id])
            try db.dropAccount("lw_sample")
            var stopping = stack
            stopping.deletionCheckpoint = { if $0 == "before-database" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try stopping.deleteSite(id: site.id))
            let record = try XCTUnwrap(stack.deletionRecords().first)
            XCTAssertEqual(record.step, .database)
            XCTAssertNotNil(record.accountDigest)
            XCTAssertTrue(try db.databaseAdminQuery("CREATE USER 'lw_sample'@'localhost' IDENTIFIED BY '\(credential)';").ok)
            XCTAssertThrowsError(try stack.resumeDeletion(id: site.id)) {
                XCTAssertEqual($0.localizedDescription, coreText("deletionRecovery.account-changed", "lw_sample"))
            }
            XCTAssertTrue(try db.contains(site))
            XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_sample'"), "1")
            XCTAssertEqual(try stack.deletionRecords().first?.transaction, record.transaction)
        }
    }

    func testReviewDeletionWithDatabaseObjects() throws {
        try withDatabase { stack, settings, site, db in
            let definitions = """
                USE lw_sample;
                CREATE TABLE probe (n INT) ENGINE=InnoDB;
                CREATE DEFINER=lw_sample@localhost VIEW visible AS SELECT n FROM probe;
                CREATE DEFINER=lw_sample@localhost TRIGGER bump BEFORE INSERT ON probe FOR EACH ROW SET NEW.n=NEW.n+1;
                CREATE DEFINER=lw_sample@localhost PROCEDURE add_row(IN x INT) INSERT INTO probe VALUES(x);
                CREATE DEFINER=lw_sample@localhost FUNCTION twice(x INT) RETURNS INT DETERMINISTIC RETURN 2*x;
                CREATE DEFINER=lw_sample@localhost EVENT scheduled ON SCHEDULE EVERY 1 SECOND DISABLE DO INSERT INTO probe VALUES(99);
                """
            XCTAssertTrue(try db.databaseAdminQuery(definitions).ok)
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            XCTAssertFalse(try db.contains(site))
            XCTAssertNil(try db.deletionAccountSQL("lw_sample"))
            let renamed = BackupImportTarget(id: "renamed", path: "renamed", schema: "lw_renamed")
            XCTAssertThrowsError(try stack.performBackup(.planImport(file, renamed))) {
                XCTAssertTrue($0.localizedDescription.contains("DEFINER"))
            }
            XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: renamed.path)))
            XCTAssertTrue(entryIsMissing(siteConfig(renamed.id, layout: stack.layout)))
            XCTAssertTrue(try db.deletionAccountSQL("lw_renamed") == nil)
            XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='lw_renamed'"), "0")
            // The original schema is now free. Preserve the SQL objects' explicit DEFINER.
            let target = BackupImportTarget(id: "another", path: "another", schema: "lw_sample")
            guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target)),
                  case .imported = try stack.performBackup(.confirmImport(plan.review)) else { return XCTFail() }
            let copy = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == target.id })
            XCTAssertNotEqual(copy.creationId, site.creationId)
            try db.requireRestoredConnection(copy)
            XCTAssertEqual(try db.serverValue("CALL lw_sample.add_row(20); SELECT lw_sample.twice(n) FROM lw_sample.visible"), "42")
            XCTAssertTrue(try db.databaseAdminQuery("SET GLOBAL event_scheduler=ON; ALTER DEFINER=lw_sample@localhost EVENT lw_sample.scheduled ENABLE;").ok)
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                if try db.serverValue("SELECT COUNT(*)>0 FROM lw_sample.visible WHERE n=100") == "1" { return }
                Thread.sleep(forTimeInterval: 0.2)
            }
            XCTFail("The restored event did not run")
        }
    }

    func testReviewDeletionWithForeignDefiner() throws {
        try withDatabase { stack, settings, site, db in
            XCTAssertTrue(try db.databaseAdminQuery("CREATE DEFINER=lw_admin@localhost VIEW lw_sample.external_view AS SELECT 7 AS n;").ok)
            let before = try Data(contentsOf: settings.sites)
            let identity = try FolderIdentity(settings.htdocs.appending(path: site.path))
            let account = try db.deletionAccountSQL("lw_sample")
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(review(stack))) {
                let message = $0.localizedDescription
                XCTAssertTrue(message.contains("external_view") && message.contains("lw_sample@localhost"), message)
                XCTAssertNil(($0 as? PreDeleteFailure)?.backup)
            }
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertEqual(try FolderIdentity(settings.htdocs.appending(path: site.path)), identity)
            XCTAssertTrue(try db.deletionAccountSQL("lw_sample") == account)
            XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.external_view"), "7")
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            try db.requireRestoredConnection(site)
        }
    }

    func testReviewImportExclusiveCreationAndCleanup() throws {
        try withDatabase { stack, settings, _, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.original (n INT)")
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            for kind in ["schema", "account"] {
                let schema = "lw_" + kind
                let target = BackupImportTarget(id: kind, path: kind, schema: schema)
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                let context = BackupContext(progress: { event in
                    guard event.phase == .restoringDatabase else { return }
                    let sql = kind == "schema"
                        ? "CREATE DATABASE lw_schema; CREATE TABLE lw_schema.keep_me (n INT);"
                        : "CREATE USER 'lw_account'@'localhost' ACCOUNT LOCK;"
                    XCTAssertTrue((try? db.databaseAdminQuery(sql).ok) == true)
                })
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context))
                XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == kind })
                XCTAssertTrue(entryIsMissing(siteConfig(kind, layout: stack.layout)))
                if kind == "schema" {
                    XCTAssertEqual(try db.serverValue("SHOW TABLES FROM lw_schema"), "keep_me")
                    XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_schema'"), "0")
                } else {
                    XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE User='lw_account'"), "1")
                    XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='lw_account'"), "0")
                }
            }
        }
    }

    func testReviewImportLeftOverGrants() throws {
        try withDatabase { stack, _, _, db in
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            guard case .candidate(let target) = try stack.performBackup(.importCandidate(file)),
                  case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            let schema = try XCTUnwrap(target.schema)
            let grant = "CREATE USER 'other'@'localhost' ACCOUNT LOCK; GRANT SELECT ON `\(schema)`.* TO 'other'@'localhost';"
            XCTAssertTrue(try db.databaseAdminQuery(grant).ok)
            guard case .candidate(let next) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertNotEqual(next.schema, schema)
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review)))
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.schemaUsed))
        }
    }

    func testC4UnprovenImportWritesAreReportedAndKept() throws {
        try withDatabase { stack, _, _, _ in
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            for id in ["connection", "state"] {
                let target = BackupImportTarget(id: id, path: id, schema: "lw_" + id)
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                let path = id == "state" ? stack.layout.state.appending(path: id + ".json") : siteConfig(id, layout: stack.layout)
                var context = BackupContext()
                context.beforeImportProof = { if $0 == path { throw POSIXError(.EIO) } }
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context)) { error in
                    guard let failure = error as? BackupFailure else { return XCTFail() }
                    XCTAssertTrue(failure.cleanup.leftovers.contains { $0.path == path })
                }
                XCTAssertFalse(entryIsMissing(path))
            }
        }
    }

    func testC4UncertainDatabaseIsNotReportedAsPresent() throws {
        try withDatabase { stack, _, _, db in
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            let target = BackupImportTarget(id: "copy", path: "copy", schema: "lw_copy")
            guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            let account = stack.layout.account
            let saved = stack.layout.root.appending(path: "saved")
            var context = BackupContext()
            context.beforeImportSwap = {
                // Ensure rollback stops before dropping the schema, then make its existence query fail.
                XCTAssertTrue(try db.databaseAdminQuery("ALTER USER 'lw_copy'@'localhost' ACCOUNT LOCK").ok)
                try fs.moveItem(at: account, to: saved)
                throw POSIXError(.EIO)
            }
            defer { try? fs.moveItem(at: saved, to: account) }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context)) { error in
                guard let failure = error as? BackupFailure else { return XCTFail() }
                XCTAssertEqual(failure.cleanup.retainedAccount, "lw_copy")
                XCTAssertNil(failure.cleanup.retainedDatabase)
                XCTAssertTrue(failure.cleanup.retainedNames.contains(coreText("siteBackup.unknown-database", "lw_copy")))
            }
        }
    }

    func testC7RenamedVerificationPreservesOtherFailures() throws {
        try withDatabase { stack, _, _, db in
            XCTAssertTrue(try db.databaseAdminQuery("CREATE DEFINER=lw_sample@localhost VIEW lw_sample.probe AS SELECT 1 AS n").ok)
            let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
            let target = BackupImportTarget(id: "copy", path: "copy", schema: "lw_copy")
            let sql = LocalWebError(StoredMessage("database.sql-restore-failed", "ERROR 1114 (HY000) at line 7"))
            for error: Error in [POSIXError(.ENOSPC), CancellationError(), POSIXError(.EIO), sql] {
                var context = BackupContext()
                context.beforeRenamedVerification = { throw error }
                XCTAssertThrowsError(try stack.performBackup(.planImport(file, target), context: context)) {
                    XCTAssertEqual(($0 as? BackupFailure)?.kind, BackupFailure.classify(error))
                    XCTAssertFalse($0.localizedDescription.contains("DEFINER"))
                }
            }
        }
    }

    func testReviewImportRechecksOwnWrites() throws {
        for kind in ["connection", "state"] {
            try withDatabase { stack, settings, _, _ in
                let file = try check(stack, stack.deleteSiteWithBackup(review(stack)))
                let target = BackupImportTarget(id: kind, path: kind, schema: "lw_" + kind)
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                let changed = kind == "state" ? stack.layout.state.appending(path: kind + ".json") : siteConfig(kind, layout: stack.layout)
                var context = BackupContext()
                context.beforeImportSwap = { try writePrivateFile(Data("replacement".utf8), to: changed) }
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context))
                XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == kind })
                XCTAssertEqual(try Data(contentsOf: changed), Data("replacement".utf8))
            }
        }
    }

    func testDatabaseRetryAfterProcessKill() throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        guard executable.lastPathComponent == "Runner", let parent = env["LOCALWEB_SERVICE_TEST_DIR"] else {
            throw XCTSkip("Requires the isolated test runner")
        }
        if let name = env["LWS_DB_KILL_FIXTURE"] {
            guard matches(name, #"^t[A-Za-z0-9]{6}\z"#) else { return XCTFail() }
            let stack = LocalStack(home: URL(fileURLWithPath: parent).appending(path: name + "/local"))
            var context = BackupContext()
            context.preDeleteCheckpoint = { if $0 == env["LWS_DB_KILL_STEP"] { kill(getpid(), SIGKILL) } }
            _ = try stack.deleteSiteWithBackup(review(stack), context: context)
            return XCTFail("Checkpoint was missed")
        }
        try withDatabase { stack, settings, site, db in
            _ = try db.serverValue("CREATE TABLE lw_sample.probe (n INT PRIMARY KEY) ENGINE=InnoDB")
            _ = try db.serverValue("INSERT INTO lw_sample.probe VALUES (7)")
            let initial = try Data(contentsOf: settings.sites)
            let folder = settings.htdocs.appending(path: site.path)
            let identity = try FolderIdentity(folder)
            let staging = stack.layout.staging
            let keep = staging.appending(path: "\(UUID()).sql.gz")
            try save("keep", to: keep)
            let other = staging.appending(path: UUID().uuidString)
            try directory(other, privateAccess: true)
            let saved = other.appending(path: "saved.sql.gz")
            try save("saved", to: saved)
            func dumps() throws -> [String] {
                try fs.contentsOfDirectory(atPath: staging.path).filter { $0.hasSuffix(".sql") }
            }
            let root = stack.layout.root.deletingLastPathComponent()
            var published: UUID?
            for step in ["verified", "verified", "comparison"] {
                let child = Process()
                child.executableURL = executable
                child.arguments = ["PreDeleteLiveTests.testDatabaseRetryAfterProcessKill"]
                child.environment = env.merging(["LWS_DB_KILL_FIXTURE": root.lastPathComponent, "LWS_DB_KILL_STEP": step]) { _, new in new }
                child.standardOutput = FileHandle.nullDevice
                try child.run()
                child.waitUntilExit()
                XCTAssertEqual(child.terminationReason, .uncaughtSignal)
                XCTAssertEqual(child.terminationStatus, SIGKILL)
                XCTAssertEqual(try dumps().count, step == "comparison" ? 1 : 0)
                let rows = try stack.siteBackup(action: "list").generations
                XCTAssertEqual(rows.count, 1)
                let generation = try XCTUnwrap(rows.first?.generation)
                if let published { XCTAssertEqual(generation, published) }
                published = generation
                XCTAssertEqual(try Data(contentsOf: settings.sites), initial)
                XCTAssertEqual(try FolderIdentity(folder), identity)
                XCTAssertTrue(try stack.deletionRecords().isEmpty)
                XCTAssertEqual(try db.serverValue("SELECT n FROM lw_sample.probe"), "7")
            }
            _ = try db.serverValue("UPDATE lw_sample.probe SET n=8")
            let result = try stack.deleteSiteWithBackup(review(stack))
            XCTAssertTrue(try dumps().isEmpty)
            XCTAssertEqual(try String(contentsOf: keep, encoding: .utf8), "keep")
            XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "saved")
            XCTAssertFalse(try SiteRegistry(settings).sites.contains { $0.id == site.id })
            XCTAssertFalse(result.reused)
            XCTAssertNotEqual(result.backup.receipt.generation, published)
            XCTAssertEqual(try stack.siteBackup(action: "list").generations.count, 2)
        }
    }

    @discardableResult
    private func requireWordPressArchive() throws -> String {
        let env = ProcessInfo.processInfo.environment
        guard env["LOCALWEB_TEST_LIVE_WORDPRESS"] == "1", let archive = env["LOCALWEB_TEST_WORDPRESS_ARCHIVE"] else {
            throw XCTSkip("Requires a cached WordPress distribution")
        }
        return archive
    }

    private func withWordPress(php: String, network: Bool, _ body: (LocalStack, Settings, Site, WordPressCLI) throws -> Void) throws {
        try requireWordPressArchive()
        try withDatabase(php: php) { stack, settings, original, _ in
            XCTAssertEqual(original.php, php)
            let cli = try installWordPress(stack, settings, original, network: network, password: randomSecret())
            try body(stack, settings, cli.site, cli)
        }
    }

    private func installWordPress(_ stack: LocalStack, _ settings: Settings, _ original: Site,
                                  network: Bool = false, password: String) throws -> WordPressCLI {
        let setup = WordPressSetup(locale: "en_US", username: "tester", email: "fixture@example.invalid", password: password)
        let archive = try requireWordPressArchive()
        let series = try XCTUnwrap(original.php)
        let php = try XCTUnwrap(stack.installations(settings)[series]?.cli)
        let site = Site(id: original.id, name: original.name, path: original.path, kind: .wordpress,
                        database: original.database, php: series,
                        multisiteDomain: network ? "localhost:\(settings.sitePort)" : nil,
                        createdFolder: original.createdFolder, folderIdentity: original.folderIdentity, creationId: original.creationId)
        let installer = try WordPressInstaller(settings: settings, layout: stack.layout, site: site, php: php, setup: setup)
        let cli = installer.cli
        let extract = command(URL(fileURLWithPath: "/usr/bin/tar"), ["-xf", archive, "--strip-components", "1", "-C", cli.folder.path], timeout: 90)
        guard extract.ok else { throw LiveFailure.extraction }
        try installer.configureAndInstall()
        let config = cli.folder.appending(path: "wp-config.php")
        let text = try String(contentsOf: config, encoding: .utf8)
        let offline = text.replacingOccurrences(of: "<?php", with: "<?php\ndefine('WP_HTTP_BLOCK_EXTERNAL', true);\ndefine('DISABLE_WP_CRON', true);")
        try save(offline, to: config)
        if network {
            let conversion = try cli.run(["core", "multisite-convert", "--base=/sample/", "--title=Network", "--skip-config",
                                          "--url=http://localhost:\(settings.sitePort)/sample"], timeout: 90)
            guard conversion.ok else { throw LiveFailure.conversion }
            // A subdirectory network uses the stack's explicit loopback port.
            let definitions = """
            define('MULTISITE', true);
            define('SUBDOMAIN_INSTALL', false);
            define('DOMAIN_CURRENT_SITE', 'localhost:\(settings.sitePort)');
            define('PATH_CURRENT_SITE', '/sample/');
            define('SITE_ID_CURRENT_SITE', 1);
            define('BLOG_ID_CURRENT_SITE', 1);
            """
            try save(offline.replacingOccurrences(of: "<?php", with: "<?php\n" + definitions + "\n"), to: config)
            let db = Database(settings: settings, layout: stack.layout)
            let domain = "localhost:\(settings.sitePort)"
            _ = try db.serverValue("UPDATE lw_sample.wp_site SET domain='\(domain)',path='/sample/' WHERE id=1")
            _ = try db.serverValue("UPDATE lw_sample.wp_blogs SET domain='\(domain)',path='/sample/' WHERE blog_id=1")
            _ = try db.serverValue("UPDATE lw_sample.wp_sitemeta SET meta_value='http://\(domain)/sample/' WHERE site_id=1 AND meta_key='siteurl'")
        }
        try save("# BEGIN WordPress\nRewriteEngine On\nRewriteBase /\(site.path)/\nRewriteCond %{REQUEST_FILENAME} !-f\nRewriteCond %{REQUEST_FILENAME} !-d\nRewriteRule . /\(site.path)/index.php [L]\n# END WordPress\n",
                 to: cli.folder.appending(path: ".htaccess"))
        let rows = try SiteRegistry(settings).sites.map { $0.id == original.id ? site : $0 }
        try encode(rows, to: settings.sites)
        let configuration = try XCTUnwrap(stack.backupWordPressConfiguration(site, folder: cli.folder, settings: settings))
        let db = Database(settings: settings, layout: stack.layout)
        XCTAssertEqual(try configuration.networkMetadata(in: db) != nil, network)
        return cli
    }

    func testWordPressURLsSerializedOptionsAndHTTP() throws {
        try checkWordPressRestore(php: "8.3")
    }

    func testWordPressRestoreWithPHP85() throws {
        try checkWordPressRestore(php: "8.5")
    }

    func testWordPressRestoreWithPHP86() throws {
        try checkWordPressRestore(php: "8.6")
    }

    private func checkWordPressRestore(php: String) throws {
        try withWordPress(php: php, network: false) { stack, settings, site, cli in
            let old = "http://localhost:\(settings.sitePort)/sample"
            let seed = """
            $u=home_url();
            update_option('widget_text', array(7 => array('text' => $u.'/links/')));
            set_theme_mod('fixture_url', $u.'/theme/');
            $a=wp_insert_attachment(array('post_title'=>'Synthetic attachment','post_mime_type'=>'image/png','post_status'=>'inherit'));
            update_post_meta($a,'_wp_attached_file','2026/01/sample.png');
            update_option('fixture_attachment',$a);
            wp_insert_post(array('post_title'=>'Fixture','post_status'=>'publish','post_content'=>'<a href="'.$u.'/inside/">Site link</a>'));
            """
            XCTAssertTrue(try cli.run(["eval", seed]).ok)
            let sourceConfig = try fileDigest(cli.folder.appending(path: "wp-config.php")).sha256
            let result = try stack.deleteSiteWithBackup(review(stack))
            let file = try check(stack, result)
            try stack.createSite(id: site.id, path: "second", kind: .php, database: true)
            let prior = try SiteRegistry(settings).registration(at: 1)
            let next = BackupImportTarget(id: "earlier", path: "earlier", schema: "lw_earlier", name: "Restored", php: site.php)
            let decision = try stack.performBackup(.planImport(file, next))
            if case .importPlanned(.blocked(let issues)) = decision { return XCTFail(issues.map(\.rawValue).joined(separator: ",")) }
            guard case .importPlanned(.ready(let plan)) = decision,
                  case .imported(let created, _) = try stack.performBackup(.confirmImport(plan.review)) else { return XCTFail("Import not completed") }
            XCTAssertNotEqual(created.creationId, site.creationId)
            XCTAssertEqual(try SiteRegistry(settings).registration(at: 1), prior)
            XCTAssertEqual(try fileDigest(cli.folder.appending(path: "wp-config.php")).sha256, sourceConfig)
            try stack.start(site: created.id)
            let restored = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == created.id })
            XCTAssertEqual(restored.php, php)
            let active = try stack.siteDeletionPlan(id: restored.id)
            XCTAssertThrowsError(try stack.reviewPreDelete(active)) {
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .stoppedRequired)
            }
            let copy = try WordPressCLI(settings: settings, layout: stack.layout, site: restored, php: cli.php)
            let read = """
            $p=get_posts(array('title'=>'Fixture','post_type'=>'post','numberposts'=>1))[0];
            echo wp_json_encode(array(home_url(), site_url(), DB_NAME, get_option('widget_text')[7]['text'],
              get_theme_mod('fixture_url'),wp_get_attachment_url(get_option('fixture_attachment')),$p->post_content),JSON_UNESCAPED_SLASHES);
            """
            let response = try copy.run(["eval", read], captureErrors: false)
            XCTAssertTrue(response.ok)
            let fields = try JSONDecoder().decode([String].self, from: Data(response.text.utf8))
            let base = "http://localhost:\(settings.sitePort)/earlier"
            XCTAssertEqual(fields, [base, base, "lw_earlier", base + "/links/", base + "/theme/",
                                    base + "/wp-content/uploads/2026/01/sample.png", "<a href=\"\(base)/inside/\">Site link</a>"])
            let page = command(URL(fileURLWithPath: "/usr/bin/curl"),
                ["-q", "--silent", "--fail", "--noproxy", "*", "--max-time", "20", base + "/"], timeout: 25)
            XCTAssertTrue(page.ok && page.text.contains(base + "/inside/"))
            XCTAssertFalse(page.text.contains(old + "/inside/"))
        }
    }

    func testWordPressMultisiteKeepsPortAndPathOnly() throws {
        try withWordPress(php: "8.3", network: true) { stack, settings, site, cli in
            let result = try stack.deleteSiteWithBackup(review(stack))
            let file = try check(stack, result)
            XCTAssertNotNil(file.source.network)
            let target = BackupImportTarget(id: "network-old", path: "moved", schema: "lw_network_old")
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.networkURL))
            let peer = Site(id: site.id, name: "Replacement", path: "replacement", kind: .wordpress,
                            database: site.database, php: site.php, creationId: UUID())
            let comparison = RecreationComparison(peer, state: .init(creationId: site.creationId), history: nil)
            let occupied = try XCTUnwrap(stack.recreationBackups(comparison, vault: .init()).first)
            XCTAssertTrue(occupied.limits.contains(.destination))
            XCTAssertFalse(occupied.limits.contains(.networkURL))
            // Simulate a vacant destination without using the user's Trash.
            try fs.moveItem(at: cli.folder, to: settings.sharedRoot.appending(path: "kept"))
            var same = target
            same.path = site.path
            let ports = (UInt16(48321)...UInt16(48350)).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
            let different = Settings(sharedRoot: settings.sharedRoot, brewPrefix: settings.brewPrefix,
                                     sitePort: try XCTUnwrap(ports.first), healthPort: settings.healthPort)
            try encode(different, to: stack.layout.settings)
            guard case .importPlanned(.blocked(let portIssues)) = try stack.performBackup(.planImport(file, same))
            else { return XCTFail() }
            XCTAssertTrue(portIssues.contains(.networkURL))
            XCTAssertFalse(portIssues.contains(.destination))
            try encode(settings, to: stack.layout.settings)
            guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, same)),
                  case .imported(let result, _) = try stack.performBackup(.confirmImport(plan.review)) else { return XCTFail() }
            XCTAssertNotEqual(result.creationId, site.creationId)
            XCTAssertEqual(result.url, "http://localhost:\(settings.sitePort)/sample/")
        }
    }

    private enum LiveFailure: Error { case extraction, conversion, deletion, restore, http, wordpress }

    private func registered(_ settings: Settings, _ id: String = "site-a") throws -> Site {
        try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == id })
    }

    // Exercise the real trash plan and resume boundary, but route the move into the fixture.
    private func deleteIntoFixture(_ stack: LocalStack, _ site: Site) throws -> BackupReceipt {
        var stopping = stack
        stopping.deletionCheckpoint = { if $0 == "before-trash" { throw DeletionInterruption() } }
        let review = try stopping.reviewPreDelete(stopping.siteDeletionPlan(id: site.id, deleteFolder: true))
        do {
            _ = try stopping.deleteSiteWithBackup(review)
            throw LiveFailure.deletion
        } catch let error as PreDeleteFailure {
            guard error.cause == .deletion, error.backup != nil else { throw error }
        }
        let record = try XCTUnwrap(stack.deletionRecords().first { $0.siteID == site.id })
        let receipt = try XCTUnwrap(record.fullBackup?.receipt)
        XCTAssertTrue(record.trash)
        XCTAssertEqual(receipt.creationId, site.creationId)
        let source = try stack.settings().htdocs.appending(path: site.path)
        let kept = stack.layout.backups.appending(path: "kept-\(UUID())")
        try stack.resumeDeletion(id: site.id) { folder in
            guard folder.path == source.path else { throw LiveFailure.deletion }
            try fs.moveItem(at: folder, to: kept)
            return kept
        }
        XCTAssertTrue(entryIsMissing(source) && !entryIsMissing(kept))
        XCTAssertTrue(try stack.deletionRecords().isEmpty)
        XCTAssertFalse(try SiteRegistry(stack.settings()).sites.contains { $0.id == site.id })
        return receipt
    }

    private func restoreEarlier(_ stack: LocalStack, _ file: VerifiedBackupFile) throws -> Site {
        let id = "site-a-old"
        let target = BackupImportTarget(id: id, path: id, schema: file.source.hasDatabase ? "lw_" + id : nil,
                                        name: id, php: file.source.php)
        if file.pin != nil {
            guard case .candidate(let proposed) = try stack.performBackup(.importCandidate(file)) else { throw LiveFailure.restore }
            XCTAssertEqual(proposed, target)
        }
        let decision = try stack.performBackup(.planImport(file, target))
        if case .importPlanned(.blocked(let issues)) = decision { XCTFail(issues.map(\.rawValue).joined(separator: ",")) }
        guard case .importPlanned(.ready(let plan)) = decision,
              case .imported(let created, _) = try stack.performBackup(.confirmImport(plan.review)),
              created.id == id else { throw LiveFailure.restore }
        let settings = try stack.settings()
        let copy = try registered(settings, id)
        let replacement = try registered(settings)
        XCTAssertEqual(Set([file.creationId, copy.creationId, replacement.creationId].compactMap { $0 }).count, 3)
        XCTAssertEqual(copy.database, target.schema)
        XCTAssertEqual(copy.kind, file.source.kind)
        XCTAssertEqual(copy.php, file.source.php)
        XCTAssertNotEqual(copy.folderIdentity, replacement.folderIdentity)
        return copy
    }

    // Keep credentials off the command line. Never follow a redirect outside the fixture.
    private func http(_ stack: LocalStack, _ path: String, cookies: URL? = nil, form: String? = nil,
                      status: Int = 200, line: UInt = #line) throws -> Data {
        let body = stack.layout.staging.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(body) }
        var args = ["-q", "--silent", "--noproxy", "*", "--max-time", "25", "--output", body.path, "--write-out", "%{http_code}"]
        if let cookies {
            if !entryIsMissing(cookies) { args += ["--cookie", cookies.path] }
            args += ["--cookie-jar", cookies.path]
        }
        if form != nil { args += ["--data-binary", "@-"] }
        args.append("http://localhost:\(try stack.settings().sitePort)/\(path)")
        let result = command(URL(fileURLWithPath: "/usr/bin/curl"), args, input: form ?? "", timeout: 30, captureErrors: false)
        guard result.ok, Int(result.text) == status else {
            XCTFail("HTTP \(path) expected \(status), got \(Int(result.text) ?? 0)", line: line)
            throw LiveFailure.http
        }
        return try Data(contentsOf: body)
    }

    private func dump(_ stack: LocalStack, _ site: Site) throws -> ComparableDump {
        let url = stack.layout.staging.appending(path: "\(UUID()).sql")
        defer { try? removeIfPresent(url) }
        try Database(settings: stack.settings(), layout: stack.layout).dump(site, to: url, live: true)
        return try comparableDump(url)
    }

    private func createProbe(_ stack: LocalStack, kind: SiteKind = .php, database: Bool = true, value: String) throws -> Site {
        try stack.createSite(id: "site-a", kind: kind, database: database)
        let settings = try stack.settings()
        let site = try registered(settings)
        let folder = settings.htdocs.appending(path: site.path)
        if let schema = site.database {
            try stack.start(site: site.id)
            let db = Database(settings: settings, layout: stack.layout)
            _ = try db.serverValue("CREATE TABLE `\(schema)`.marker (v VARCHAR(24)) ENGINE=InnoDB")
            _ = try db.serverValue("INSERT INTO `\(schema)`.marker VALUES ('\(value)')")
            try save("""
                <?php
                $c = require getenv('LOCALWEB_SITE_CONFIG');
                $db = new mysqli('localhost', $c['user'], $c['password'], $c['database'], 0, $c['socket']);
                echo '\(value):', $db->query('SELECT v FROM marker')->fetch_row()[0], ':', $c['database'];
                """, to: folder.appending(path: "index.php"))
            try stack.stopAndSave()
        } else if kind == .php {
            try save("<?php echo '\(value)';", to: folder.appending(path: "index.php"))
        } else {
            try save(value, to: folder.appending(path: "index.html"))
        }
        return site
    }

    private func checkProbe(_ stack: LocalStack, _ site: Site, _ value: String) throws {
        let expected = site.database.map { "\(value):\(value):\($0)" } ?? value
        XCTAssertTrue(try http(stack, site.path + "/") == Data(expected.utf8), site.id)
    }

    func testE2EStaticAndPHPRecreation() throws {
        for (kind, database) in [(SiteKind.staticSite, false), (.php, false), (.php, true)] {
            try withLiveStack { stack, _ in
                let old = try createProbe(stack, kind: kind, database: database, value: "earlier")
                let receipt = try deleteIntoFixture(stack, old)
                let current = try createProbe(stack, kind: kind, database: database, value: "current")
                let copy = try restoreEarlier(stack, checkReceipt(stack, receipt, database: database))
                try stack.start()
                try checkProbe(stack, current, "current")
                try checkProbe(stack, copy, "earlier")
            }
        }
    }

    func testE2ETwoMacRecreationAndTransfer() throws {
        for choice in [ResolutionChoice.archiveAndUseNew, .deleteAndUseNew] {
            try withTwoMacs { a, b in
                let source = try a.settings()
                let remote = try b.settings()
                let foreign = #"{"id":"legacy","kind":"redmine","database":"lw_legacy","path":"legacy","redmine":{"format":1}}"#
                try save("[\(foreign)]", to: source.sites)
                let old = try createProbe(a, value: "earlier")
                try syncShared(from: a, to: b)
                try b.start(site: old.id)
                try checkProbe(b, old, "earlier")
                let db = Database(settings: remote, layout: b.layout)
                let table = "`lw_site-a`.marker"
                _ = try db.serverValue("UPDATE \(table) SET v='saved-on-b'")
                try b.stopAndSave()
                let receipt = try deleteIntoFixture(a, old)
                try syncShared(from: a, to: b)
                let folder = remote.htdocs.appending(path: old.path)
                XCTAssertTrue(entryIsMissing(folder))
                let current = try createProbe(a, value: "current")
                try syncShared(from: a, to: b)
                XCTAssertFalse(current.ownsFolder(folder))
                let reason = StartBlocker.differentCreations(local: try XCTUnwrap(old.creationId),
                                                             shared: try XCTUnwrap(current.creationId))
                func conflict() throws -> RecreationReview {
                    XCTAssertThrowsError(try b.start(site: old.id))
                    XCTAssertFalse(try b.publicationState().sites.contains(old.id))
                    XCTAssertEqual(try b.dashboard()?.sites.first { $0.id == old.id }?.startBlocker, reason)
                    _ = try b.stop()
                    let review = try b.reviewRecreation(id: old.id)
                    XCTAssertEqual(review.comparison.unsaved, false)
                    XCTAssertEqual(review.comparison.localCreationID, old.creationId)
                    XCTAssertEqual(review.comparison.sharedCreationID, current.creationId)
                    XCTAssertTrue(review.optionA.eligible && review.optionB.eligible)
                    return review
                }
                _ = try b.performBackup(.createVault)
                let before = try conflict()
                XCTAssertTrue(try b.recreationBackups(before.comparison, vault: .init()).isEmpty)
                before.token?.discard()
                let transfer = a.home.deletingLastPathComponent().appending(path: "transfer.lws")
                guard case .exported = try a.performBackup(.export(receipt, output: transfer)),
                      case .fileVerified(let file) = try b.performBackup(.verifyFile(transfer))
                else { throw LiveFailure.restore }
                XCTAssertEqual(file.creationId, old.creationId)
                XCTAssertNil(file.pin)
                let copy = try restoreEarlier(b, file)
                try b.start(site: copy.id)
                try checkProbe(b, copy, "earlier")
                let prior = try dump(b, copy)
                let copyFolder = remote.htdocs.appending(path: copy.path)
                let files = try SiteBackupArchive.inventory(copyFolder)
                try b.stopAndSave()
                let stale = try conflict()
                let registry = try Data(contentsOf: remote.sites)
                let moved = b.home.appending(path: "original-folder")
                if choice == .archiveAndUseNew {
                    var revised = current
                    revised.creationId = UUID()
                    let row = try SiteRegistry.registration(for: current)
                    var bytes = registry
                    bytes.replaceSubrange(try XCTUnwrap(bytes.range(of: row)), with: try SiteRegistry.registration(for: revised))
                    try bytes.write(to: remote.sites)
                } else {
                    try fs.moveItem(at: folder, to: moved)
                    try fs.copyItem(at: moved, to: folder)
                    XCTAssertNotEqual(try FolderIdentity(moved), try FolderIdentity(folder))
                }
                let protected = [remote.sharedRoot, b.layout.state, b.layout.config, b.layout.backups]
                let snapshot = try protected.map { try SiteBackupArchive.inventory($0) }
                XCTAssertThrowsError(try b.resolveRecreation(review: stale, choice: choice)) {
                    XCTAssertEqual(($0 as? ResolutionFailure)?.kind, .reviewChanged)
                }
                XCTAssertTrue(try protected.map { try SiteBackupArchive.inventory($0) } == snapshot)
                XCTAssertTrue(try b.unresolvedResolutions().isEmpty)
                XCTAssertEqual(try b.withStoppedDatabase(remote) { try $0.serverValue("SELECT v FROM \(table)") }, "saved-on-b")
                if choice == .archiveAndUseNew {
                    try registry.write(to: remote.sites)
                } else {
                    try fs.removeItem(at: folder)
                    try fs.moveItem(at: moved, to: folder)
                }
                let review = try b.reviewRecreation(id: old.id)
                let result = try b.resolveRecreation(review: review, choice: choice)
                XCTAssertTrue(result.started && result.newDBRestored)
                try checkProbe(b, current, "current")
                let entries = try b.listLocalArchives().filter { $0.siteID == old.id }
                if choice == .archiveAndUseNew {
                    let entry = try XCTUnwrap(entries.first)
                    XCTAssertEqual(entries.count, 1)
                    XCTAssertEqual(entry.operationID, result.operationID)
                    XCTAssertEqual(entry.integrity, .verified)
                    let sql = try XCTUnwrap(result.archiveSQL)
                    XCTAssertTrue(try String(contentsOf: sql, encoding: .utf8).contains("saved-on-b"))
                } else {
                    XCTAssertNil(result.archiveSQL)
                    XCTAssertTrue(entries.isEmpty)
                }
                XCTAssertTrue(try dump(b, copy) == prior)
                XCTAssertTrue(try SiteBackupArchive.inventory(copyFolder) == files)
                try b.start(site: copy.id)
                try checkProbe(b, copy, "earlier")
                try checkProbe(b, current, "current")
                XCTAssertTrue(try Data(contentsOf: remote.sites) == registry)
                for settings in [source, remote] {
                    XCTAssertNotNil(try Data(contentsOf: settings.sites).range(of: Data(foreign.utf8)))
                }
            }
        }
    }

    private struct Blog {
        let cli: WordPressCLI
        let label: String
        let password: String
        let png: Data
        let post: Int
        let upload: String
        var site: Site { cli.site }
        var base: String { "http://localhost:\(cli.settings.sitePort)/\(site.path)" }
    }

    private func seedBlog(_ stack: LocalStack, _ settings: Settings, _ original: Site, _ label: String, _ png: Data) throws -> Blog {
        let password = randomSecret()
        let cli = try installWordPress(stack, settings, original, password: password)
        let seed = """
        update_option('blogname', '\(label) Journal');
        update_option('permalink_structure', '');
        update_option('fixture_links', [['url'=>home_url('/links/')]]);
        set_theme_mod('header_textcolor', '362a91');
        set_theme_mod('fixture_url', home_url('/theme/'));
        $file = wp_upload_bits('photo.png', null, base64_decode('\(png.base64EncodedString())'));
        if ($file['error']) exit(1);
        $image = wp_insert_attachment(['post_title'=>'Photo','post_mime_type'=>'image/png','post_status'=>'inherit'], $file['file']);
        require_once ABSPATH.'wp-admin/includes/image.php';
        wp_update_attachment_metadata($image, wp_generate_attachment_metadata($image, $file['file']));
        $post = wp_insert_post(['post_title'=>'\(label) Dispatch','post_status'=>'publish',
          'post_content'=>'<p>\(label) Body</p><img alt="Photo" src="'.wp_get_attachment_url($image).'">']);
        if (!$post || !$image) exit(1);
        wp_update_post(['ID'=>$image,'post_parent'=>$post]);
        update_option('fixture_image', $image);
        echo wp_json_encode([$post, get_post_meta($image, '_wp_attached_file', true)]);
        """
        let result = try cli.run(["eval", seed], captureErrors: false)
        guard result.ok, let values = try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [Any],
              values.count == 2, let post = values[0] as? Int, let path = values[1] as? String,
              matches(path, #"^([0-9]{4}/[0-9]{2}/)?photo\.png\z"#) else { throw LiveFailure.wordpress }
        return Blog(cli: cli, label: label, password: password, png: png, post: post, upload: "wp-content/uploads/" + path)
    }

    private func checkBlog(_ stack: LocalStack, _ blog: Blog, edited: Bool = false) throws {
        let prefix = blog.site.path + "/"
        let title = blog.label + " Journal"
        let postTitle = blog.label + (edited ? " Edited" : " Dispatch")
        let image = blog.base + "/" + blog.upload
        let postURL = "?p=\(blog.post)"
        let read = """
        $a = get_option('fixture_image');
        $p = get_post(\(blog.post));
        if (get_post_type($a) !== 'attachment' || (int)get_post($a)->post_parent !== $p->ID ||
            !str_contains($p->post_content, '\(image)') || PHP_MAJOR_VERSION !== 8 || PHP_MINOR_VERSION !== 6) exit(1);
        echo wp_json_encode([home_url(), site_url(), get_permalink($p), wp_get_attachment_url($a),
          get_theme_mod('header_textcolor'), get_theme_mod('fixture_url'), get_option('fixture_links')[0]['url'], DB_NAME, DB_USER]);
        """
        let result = try blog.cli.run(["eval", read], captureErrors: false)
        guard result.ok else { throw LiveFailure.wordpress }
        let values = try JSONDecoder().decode([String].self, from: Data(result.text.utf8))
        let schema = try XCTUnwrap(blog.site.database)
        XCTAssertTrue(values == [blog.base, blog.base, blog.base + "/" + postURL, image, "362a91",
                                 blog.base + "/theme/", blog.base + "/links/", schema, schema])
        let old = "http://localhost:\(blog.cli.settings.sitePort)/site-a"
        for path in ["", postURL] {
            let html = String(decoding: try http(stack, prefix + path), as: UTF8.self)
            XCTAssertTrue(html.contains(title) && html.contains(postTitle), prefix + path)
            if !path.isEmpty { XCTAssertTrue(html.contains(image) && html.contains(blog.label + " Body")) }
            if blog.site.id == "site-a-old" {
                let normalized = html.replacingOccurrences(of: #"\/"#, with: "/")
                XCTAssertFalse(matches(normalized, NSRegularExpression.escapedPattern(for: old) + #"(?=[/?#"'<>\\\s]|$)"#))
            }
        }
        if blog.site.id == "site-a-old" {
            let db = Database(settings: blog.cli.settings, layout: stack.layout)
            for (table, column) in [("wp_posts","post_content"), ("wp_options","option_value")] {
                let sql = "SELECT COUNT(*) FROM `\(schema)`.\(table) WHERE \(column) REGEXP '\(old)([^a-zA-Z0-9_-]|$)'"
                XCTAssertEqual(try db.serverValue(sql), "0", table)
            }
        }
        XCTAssertTrue(try http(stack, prefix + blog.upload) == blog.png)
        let cookies = stack.layout.staging.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(cookies) }
        let login = prefix + "wp-login.php"
        let form = try http(stack, login, cookies: cookies)
        XCTAssertTrue(String(decoding: form, as: UTF8.self).contains("loginform"))
        _ = try http(stack, login, cookies: cookies, form: "log=tester&pwd=\(blog.password)&testcookie=1", status: 302)
        let admin = try http(stack, prefix + "wp-admin/", cookies: cookies)
        let html = String(decoding: admin, as: UTF8.self)
        XCTAssertTrue(html.contains("wpadminbar") && html.contains(title))
    }

    private func edit(_ blog: Blog, keeping peer: Blog, stack: LocalStack) throws {
        let before = try dump(stack, peer.site)
        let files = try SiteBackupArchive.inventory(peer.cli.folder)
        let script = """
        if (!wp_update_post(['ID'=>\(blog.post),'post_title'=>'\(blog.label) Edited'])) exit(1);
        $f = wp_upload_bits('\(blog.label).txt', null, '\(blog.label)');
        if ($f['error']) exit(1);
        echo $f['file'];
        """
        let response = try blog.cli.run(["eval", script], captureErrors: false)
        guard response.ok, response.text.hasPrefix(blog.cli.folder.path + "/wp-content/uploads/") else { throw LiveFailure.wordpress }
        let upload = URL(fileURLWithPath: response.text)
        guard inside(canonical(upload), canonical(blog.cli.folder)) else { throw LiveFailure.wordpress }
        XCTAssertTrue(try Data(contentsOf: upload) == Data(blog.label.utf8))
        let post = try http(stack, "\(blog.site.path)/?p=\(blog.post)")
        XCTAssertTrue(String(decoding: post, as: UTF8.self).contains(blog.label + " Edited"))
        XCTAssertTrue(try dump(stack, peer.site) == before)
        XCTAssertTrue(try SiteBackupArchive.inventory(peer.cli.folder) == files)
    }

    func testE2EWordPressRecreationPHP86() throws {
        try requireWordPressArchive()
        try withDatabase(php: "8.6", id: "site-a") { stack, settings, original, db in
            // Two distinct 2 x 2 RGB PNGs. The same relative filename must serve different bytes.
            let red = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP4z8AARAwQCgAf7gP9i18U1AAAAABJRU5ErkJggg=="))
            let blue = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAD0lEQVR4nGNgYPgPRmAKABf2A/1+6zfzAAAAAElFTkSuQmCC"))
            XCTAssertNotEqual(red, blue)
            let earlier = try seedBlog(stack, settings, original, "Amber", red)
            let receipt = try deleteIntoFixture(stack, earlier.site)
            try stack.createSite(id: original.id, kind: .php, php: "8.6", database: true)
            var started = [String]()
            try stack.startDatabase(db, started: &started, purpose: .saveExisting)
            let current = try seedBlog(stack, settings, registered(settings), "Cobalt", blue)
            let copy = try restoreEarlier(stack, checkReceipt(stack, receipt, database: true))
            let cli = try WordPressCLI(settings: settings, layout: stack.layout, site: copy, php: earlier.cli.php)
            let restored = Blog(cli: cli, label: earlier.label, password: earlier.password, png: earlier.png,
                                post: earlier.post, upload: earlier.upload)
            try stack.start()
            XCTAssertTrue(try stack.publicationState().sites.isSuperset(of: [current.site.id, copy.id]))
            XCTAssertEqual(try db.serverValue("SELECT COUNT(*) FROM mysql.user WHERE Host='localhost' AND User IN ('lw_site-a','lw_site-a-old')"), "2")
            XCTAssertTrue(current.site.ownsFolder(current.cli.folder) && copy.ownsFolder(cli.folder))
            try checkBlog(stack, current)
            try checkBlog(stack, restored)
            try edit(current, keeping: restored, stack: stack)
            try edit(restored, keeping: current, stack: stack)
            try stack.stopAndSave()
            var heads = Set<String>()
            for site in [current.site, copy] {
                let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                let state = try store.state()
                XCTAssertFalse(state.unsaved)
                let head = try store.verified(XCTUnwrap(state.generation))
                XCTAssertEqual(head.creationId, site.creationId)
                XCTAssertEqual(head.database, site.database)
                XCTAssertEqual(try store.scan().heads, [head.id])
                heads.insert(head.id)
            }
            XCTAssertEqual(heads.count, 2)
            let second = try deleteIntoFixture(stack, copy)
            XCTAssertNotEqual(second.generation, receipt.generation)
            _ = try checkReceipt(stack, second, database: true)
            try stack.start(site: current.site.id)
            try checkBlog(stack, current, edited: true)
        }
    }
}
#endif
