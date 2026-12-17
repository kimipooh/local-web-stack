import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

#if DEBUG
// 1.2.0 and 5.3.1 both synthesized a required step. 5.3.2 added a
// second encoding and checked its eligibility in validatedSite.
struct DeletionRecord120: Decodable { let step: DeletionStep }
struct DeletionRecord531: Decodable { let step: DeletionStep }
struct DeletionRecord532: Decodable {
    let step: DeletionStep?
    let guardedStep: DeletionStep?
    let retainedFile: BackupFileIdentity?
    let fullBackup: PreDeleteBackup?

    func validatedStep() throws -> DeletionStep {
        guard (step == nil) != (guardedStep == nil),
              guardedStep == nil || retainedFile != nil || fullBackup != nil,
              let value = step ?? guardedStep else { throw CreationMismatch() }
        return value
    }
}

func checkPendingStep(_ data: Data, _ expected: DeletionStep, line: UInt = #line) throws {
    let decoder = JSONDecoder()
    XCTAssertThrowsError(try decoder.decode(DeletionRecord120.self, from: data), line: line)
    XCTAssertThrowsError(try decoder.decode(DeletionRecord531.self, from: data), line: line)
    XCTAssertThrowsError(try decoder.decode(DeletionRecord532.self, from: data).validatedStep(), line: line)
    let object = try configurationObject(data)
    XCTAssertEqual(object["pendingStep"] as? String, expected.rawValue, line: line)
    XCTAssertNil(object["step"], line: line)
    XCTAssertNil(object["guardedStep"], line: line)
}

final class PreDeleteBackupTests: XCTestCase {
    private func review(_ stack: LocalStack, _ id: String = "demo", output: URL? = nil) throws -> PreDeleteReview {
        try stack.reviewPreDelete(stack.siteDeletionPlan(id: id), output: output)
    }

    private func listed(_ stack: LocalStack) throws -> [SiteBackupRecord] {
        try stack.siteBackup(action: "list").generations
    }

    private func aborted(_ stack: LocalStack, _ review: PreDeleteReview, _ context: BackupContext) throws -> PreDeleteFailure {
        do {
            _ = try stack.deleteSiteWithBackup(review, context: context)
            XCTFail("Deletion unexpectedly completed")
            throw CreationMismatch()
        } catch let failure as PreDeleteFailure {
            XCTAssertFalse(failure.nextStep.isEmpty)
            return failure
        }
    }

    private func interrupted(_ stack: LocalStack, point: String = "after-connection", trash: Bool = false) throws -> DeletionRecord {
        var stopping = stack
        stopping.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
        let review = try stopping.reviewPreDelete(stopping.siteDeletionPlan(id: "demo", deleteFolder: trash))
        XCTAssertThrowsError(try stopping.deleteSiteWithBackup(review))
        return try XCTUnwrap(stack.deletionRecords().first)
    }

    func testPendingOnlyJournalRejectsOldDecoderAndUpgradesBeforeReplay() throws {
        try withStaticSite { _, stack, settings in
            let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            let pending = stack.layout.staging.appending(path: "\(UUID()).sql.gz")
            try writePrivateFile(Data("held".utf8), to: pending)
            let record = try DeletionRecord(site: site, registration: SiteRegistry.registration(for: site), index: 0,
                settings: settings, layout: stack.layout, folderIdentity: site.folderIdentity, trash: false,
                schema: nil, pending: pending)
            let data = try backupJSON(record)
            try checkPendingStep(data, .backup)
            _ = try record.validatedSite(in: settings)
            let file = record.file(stack.layout)
            var object = try configurationObject(data)
            for key in ["step", "guardedStep", "pendingStep"] { object[key] = nil }
            for keys in [[], ["step", "guardedStep"], ["step", "pendingStep"], ["guardedStep", "pendingStep"]] {
                var invalid = object
                for key in keys { invalid[key] = "backup" }
                try writePrivateFile(JSONSerialization.data(withJSONObject: invalid), to: file)
                XCTAssertEqual(try stack.deletionFiles().problemMessages.count, 1)
            }
            var ambiguous = object
            ambiguous["step"] = NSNull()
            ambiguous["pendingStep"] = "backup"
            try writePrivateFile(JSONSerialization.data(withJSONObject: ambiguous), to: file)
            XCTAssertEqual(try stack.deletionFiles().problemMessages.count, 1)
            for key in ["step", "guardedStep"] {
                var legacy = object
                legacy[key] = "backup"
                let old = try JSONSerialization.data(withJSONObject: legacy)
                if key == "step" {
                    XCTAssertEqual(try JSONDecoder().decode(DeletionRecord120.self, from: old).step, .backup)
                    XCTAssertEqual(try JSONDecoder().decode(DeletionRecord531.self, from: old).step, .backup)
                }
                try writePrivateFile(old, to: file)
                let saved = try XCTUnwrap(stack.deletionRecords().first)
                try checkPendingStep(backupJSON(saved), .backup)
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-backup" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.completeDeletion(saved, initial: false, trash: { _ in nil })) {
                    XCTAssertTrue($0 is DeletionInterruption)
                }
                try checkPendingStep(Data(contentsOf: file), .backup)
                XCTAssertEqual(try stack.deletionRecords().first?.pendingName, pending.lastPathComponent)
            }
        }
    }

    func testPaddedHourCompletionComment() {
        XCTAssertTrue(dumpCompletionComment("-- Dump completed on 2026-01-01  7:00:00"))
        XCTAssertTrue(dumpCompletionComment("-- Dump completed on 2026-01-01 07:00:00"))
        XCTAssertFalse(dumpCompletionComment("-- Dump completed on 2026-01-01   7:00:00"))
        XCTAssertFalse(dumpCompletionComment("-- Dump completed on 2026-01-01  7:00:00 extra"))
    }

    func testReviewResumeRequiresPinnedIntactVaultAndOldDecoderStops() throws {
        // Version 1.2.0 requires the unversioned enum in its non-optional step field.
        struct OldRecord: Decodable { let step: DeletionStep }
        for fault in ["offline", "unpin", "corrupt", "missing", "marker"] {
            try withStaticSite { root, stack, settings in
                let record = try interrupted(stack)
                XCTAssertThrowsError(try decode(OldRecord.self, from: record.file(stack.layout)))
                let receipt = try XCTUnwrap(record.fullBackup?.receipt)
                let vault = try BackupVault(stack: stack, settings: settings, location: receipt.vault.folder,
                                            allowShared: false, mode: .openExisting)
                let plan = try stack.resumeDeletionPlan(id: "demo")
                XCTAssertEqual(plan.backupPinned, true)
                let registration = try Data(contentsOf: settings.sites)
                switch fault {
                case "offline": try fs.moveItem(at: vault.folder, to: root.appending(path: "away"))
                case "unpin": _ = try vault.change(receipt.generation, action: "unpin")
                case "corrupt":
                    var data = try Data(contentsOf: receipt.archive)
                    data[data.count - 1] ^= 1
                    try data.write(to: receipt.archive)
                case "missing": try fs.moveItem(at: receipt.archive, to: root.appending(path: "away"))
                default: try writePrivateFile(backupJSON(UUID()), to: vault.folder.appending(path: ".localweb-vault"))
                }
                XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", planToken: plan.token), fault) {
                    XCTAssertTrue($0.localizedDescription.contains(vault.folder.path), fault)
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), registration, fault)
                XCTAssertFalse(entryIsMissing(record.file(stack.layout)), fault)
                if !entryIsMissing(record.file(stack.layout)) {
                    let discard = try stack.resumeDeletionPlan(id: "demo")
                    XCTAssertEqual(discard.backupPinned, fault == "unpin" ? false : nil)
                    XCTAssertNotNil(discard.blocked)
                    try stack.discardDeletionRecord(id: "demo", planToken: XCTUnwrap(discard.token))
                    XCTAssertTrue(try stack.deletionRecords().isEmpty)
                }
            }
        }
    }

    func testReviewUnfinishedDeletionProtectsGeneration() throws {
        try withStaticSite { _, stack, settings in
            let receipt = try XCTUnwrap(interrupted(stack).fullBackup?.receipt)
            XCTAssertThrowsError(try stack.performBackup(.change(receipt, .unpin))) {
                XCTAssertEqual(($0 as? BackupFailure)?.safeDetail, coreText("preDelete.inUse", "demo"))
            }
            XCTAssertThrowsError(try stack.siteBackup(action: "unpin", generation: receipt.generation))
            let vault = try BackupVault(stack: stack, settings: settings, location: receipt.vault.folder,
                                        allowShared: false, mode: .openExisting)
            _ = try vault.change(receipt.generation, action: "unpin")
            XCTAssertThrowsError(try stack.siteBackup(action: "delete", generation: receipt.generation))
            XCTAssertFalse(entryIsMissing(receipt.archive))
        }
    }

    func testReviewUnsupportedDuringInitialAndResumedDeletion() throws {
        for point in ["before-registration", "before-trash", "resume"] {
            try withStaticSite { _, stack, settings in
                @Sendable func addPeer() throws {
                    let bytes = try Data(contentsOf: settings.sites)
                    let peer = #"{"id":"legacy","kind":"other","path":"demo/nested","database":null}"#
                    let comma = try SiteRegistry(settings).sites.isEmpty ? "" : ","
                    try (bytes.dropLast() + Data((comma + peer + "]").utf8)).write(to: settings.sites)
                }
                if point == "resume" {
                    _ = try interrupted(stack)
                    let plan = try stack.resumeDeletionPlan(id: "demo")
                    try addPeer()
                    XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", planToken: plan.token))
                } else {
                    var changed = stack
                    changed.deletionCheckpoint = { if $0 == point { try addPeer() } }
                    XCTAssertThrowsError(try changed.deleteSiteWithBackup(review(stack)))
                }
                XCTAssertFalse(try stack.deletionRecords().isEmpty, point)
                XCTAssertTrue(try SiteRegistry(settings).isReserved("legacy"))
                if point != "before-trash" { XCTAssertEqual(try SiteRegistry(settings).sites.first?.id, "demo") }
            }
        }
    }

    func testReviewDiscardWithUnavailableRegistry() throws {
        for invalid in ["[", #"[{"id":"demo","kind":"other","database":null,"path":"demo"}]"#] {
            try withStaticSite { _, stack, settings in
                let record = try interrupted(stack)
                let good = try Data(contentsOf: settings.sites)
                try save(invalid, to: settings.sites)
                XCTAssertEqual(try stack.dashboard()?.interruptedDeletions, ["demo"])
                let review = try stack.resumeDeletionPlan(id: "demo")
                XCTAssertNotNil(review.blocked)
                XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", planToken: review.token))
                try good.write(to: settings.sites)
                try stack.discardDeletionRecord(id: "demo", planToken: XCTUnwrap(review.token))
                XCTAssertTrue(entryIsMissing(record.file(stack.layout)))
                XCTAssertEqual(try Data(contentsOf: settings.sites), good)
                XCTAssertFalse(entryIsMissing(record.work(stack.layout)))
                XCTAssertFalse(entryIsMissing(try XCTUnwrap(record.fullBackup).location))
            }
        }
    }

    func testReviewCLIDiscardRequiresUnchangedRecordOnly() throws {
        try withStaticSite { _, stack, settings in
            let record = try interrupted(stack)
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let args = ["--home", stack.layout.root.path, "site", "resume-delete", "--id", "demo"]
            try save("[", to: settings.sites)
            func token() throws -> String {
                let result = command(cli, args + ["--dry-run"])
                XCTAssertTrue(result.ok)
                return try XCTUnwrap(result.text.components(separatedBy: CharacterSet(charactersIn: "abcdefABCDEF0123456789-").inverted)
                    .compactMap(UUID.init(uuidString:)).last).uuidString
            }
            let stale = try token()
            let journal = record.file(stack.layout)
            try (Data(contentsOf: journal) + Data(" ".utf8)).write(to: journal)
            let discard = args + ["--yes", "--discard-record", "--plan-token"]
            XCTAssertFalse(command(cli, discard + [stale]).ok)
            XCTAssertFalse(entryIsMissing(journal))
            XCTAssertTrue(command(cli, discard + [try token()]).ok)
            XCTAssertTrue(entryIsMissing(journal))
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), "[")
            XCTAssertFalse(entryIsMissing(record.work(stack.layout)))
        }
    }

    func testC2VaultLostAtRegistrationSwap() throws {
        for edited in [false, true] {
            try withStaticSite { root, stack, settings in
                let record = try interrupted(stack, point: "before-registration")
                let vault = try XCTUnwrap(record.fullBackup?.receipt.vault.folder)
                let away = root.appending(path: "offline")
                let bytes = try Data(contentsOf: settings.sites)
                var changing = stack
                changing.deletionCheckpoint = { point in
                    guard point == "before-registration-swap" else { return }
                    try fs.moveItem(at: vault, to: away)
                    if edited { try (bytes + Data([10])).write(to: settings.sites) }
                }
                XCTAssertThrowsError(try changing.resumeDeletion(id: "demo"))
                XCTAssertEqual(try Data(contentsOf: settings.sites), edited ? bytes + Data([10]) : bytes)
                try fs.moveItem(at: away, to: vault)
                let pending = try XCTUnwrap(stack.deletionRecords().first)
                XCTAssertEqual(pending.registrationWriteUncertain, edited)
                if edited {
                    XCTAssertThrowsError(try stack.resumeDeletion(id: "demo"))
                } else {
                    try stack.resumeDeletion(id: "demo")
                    XCTAssertTrue(try stack.deletionRecords().isEmpty)
                }
            }
        }
    }

    func testReviewVaultLostBeforeUnregisterAndTrash() throws {
        for point in ["before-registration", "before-trash"] {
            try withStaticSite { root, stack, settings in
                let record = try interrupted(stack, point: point, trash: true)
                let saved = try XCTUnwrap(record.fullBackup)
                let registration = try Data(contentsOf: settings.sites)
                var changing = stack
                changing.deletionCheckpoint = {
                    if $0 == point { try fs.moveItem(at: saved.location, to: root.appending(path: "gone")) }
                }
                XCTAssertThrowsError(try changing.resumeDeletion(id: "demo") { _ in XCTFail("Moved folder"); return nil })
                XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
                XCTAssertFalse(entryIsMissing(record.file(stack.layout)))
            }
        }
    }

    func testReviewResumeAfterFolderRollback() throws {
        try withStaticSite { root, stack, settings in
            let record = try interrupted(stack, point: "before-backup", trash: true)
            let target = root.appending(path: "trash")
            func move(_ folder: URL) throws -> URL? {
                try fs.moveItem(at: folder, to: target)
                return target
            }
            var failing = stack
            failing.deletionCheckpoint = { if $0 == "before-database" { throw POSIXError(.EIO) } }
            let receipt = try XCTUnwrap(record.fullBackup?.receipt)
            let pin = try XCTUnwrap(stack.reviewGeneration(receipt).pin)
            XCTAssertThrowsError(try failing.completeDeletion(record, initial: true, pin: pin, trash: move))
            XCTAssertTrue(entryIsMissing(target))
            XCTAssertEqual(try SiteRegistry(settings).sites.first?.id, "demo")
            try stack.resumeDeletion(id: "demo", trash: move)
            XCTAssertFalse(entryIsMissing(target))
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
        }
    }

    func testReviewProtectedErrorDetails() throws {
        for key in ["deletionRecovery.account-unverified", "deletionRecovery.account-changed",
                    "deletionRecovery.database-changed", "deletionRecovery.site-folder-changed",
                    "startBlocker.unrecognizedRegistration.guidance"] {
            let run = BackupRun(.init())
            run.begin(.deletingSite)
            let message = StoredMessage(key, "demo")
            let failure = PreDeleteFailure(LocalWebError(message), run: run)
            XCTAssertEqual(failure.nextStep, message.display)
        }
        let run = BackupRun(.init())
        run.begin(.deletingSite)
        XCTAssertFalse(PreDeleteFailure(LocalWebError("unsafe text"), run: run).nextStep.contains("unsafe text"))
    }

    func testC5ImportCandidateExplainsUnsupportedRegistration() throws {
        try withStaticSite { root, stack, settings in
            let output = root.appending(path: "copy.lws")
            _ = try stack.deleteSiteWithBackup(review(stack, output: output))
            guard case .fileVerified(let file) = try stack.performBackup(.verifyFile(output)) else { return XCTFail() }
            try save(#"[{"id":"legacy","kind":"other"}]"#, to: settings.sites)
            guard case .candidate(let target) = try stack.performBackup(.importCandidate(file)),
                  case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target))
            else { return XCTFail() }
            XCTAssertTrue(issues.contains(.unrecognized))
        }
    }

    func testC6UnsupportedDisplayUsesRowNumber() throws {
        try withStaticSite { _, _, settings in
            let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            for id in ["ok_1-a", "bad\ntext", "A", String(repeating: "x", count: 33)] {
                let label = id == "ok_1-a" ? id : "#2"
                for overlap in [false, true] {
                    var row = ["kind": "other", "id": id]
                    if overlap { row["path"] = site.path }
                    let bytes = try JSONSerialization.data(withJSONObject: [["kind":"other", "id":"peer",
                        "path":"peer", "database":"lw_peer"], row])
                    let registry = try SiteRegistry(settings, snapshot: bytes)
                    XCTAssertTrue(registry.isReserved(id))
                    let blocker = registry.unsupportedRegistrationBlocker(for: site, schemas: [])
                    XCTAssertEqual(blocker, overlap ? .sharedFolder(label) : .unrecognizedRegistration(label))
                    XCTAssertThrowsError(try registry.requireSupportedID(id)) {
                        XCTAssertEqual($0.localizedDescription, coreText("siteRegistry.unsupported-id", label))
                    }
                }
            }
        }
    }

    func testC8GenerationFailureListsRollbackItems() throws {
        let run = BackupRun(.init())
        run.cleanup.retainedDatabase = "lw_copy"
        run.cleanup.unknownAccount = "lw_copy"
        let path = fs.temporaryDirectory.appending(path: "db-copy.php")
        run.cleanup.keep(path, ImportReviewChanged())
        let failure = run.failure(ImportReviewChanged())
        let message = failure.localizedDescription
        XCTAssertTrue(message.hasPrefix(failure.safeDetail))
        for item in [coreText("siteBackup.retained-database", "lw_copy"),
                     coreText("siteBackup.unknown-account", "lw_copy"), path.path] {
            XCTAssertTrue(message.contains(item))
        }
    }

    func testC9OnlyFlatRowsReserveDuplicateIDs() throws {
        try withStaticSite { _, stack, settings in
            let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            for value in ["true", "{}", "[]", #"{"folder":"demo"}"#] {
                let bytes = Data(#"[{"kind":"other","id":"old","extra":\#(value)}]"#.utf8)
                let registry = try SiteRegistry(settings, snapshot: bytes)
                let source = BackupSource(site, singleFile: false, port: settings.sitePort)
                let issues = try stack.importConflicts(.init(id: "copy", path: "copy"), source: source,
                                                       settings: settings, registry: registry, duplicating: true)
                XCTAssertEqual(issues.contains(.unrecognized), value != "true")
            }
        }
    }

    func testReviewFileImportHonorsUnsupportedPaths() throws {
        try withStaticSite { root, stack, settings in
            let output = root.appending(path: "copy.lws")
            _ = try stack.deleteSiteWithBackup(review(stack, output: output))
            guard case .fileVerified(let file) = try stack.performBackup(.verifyFile(output)) else { return XCTFail() }
            let row = #"[{"id":"old","kind":"other","path":"demo_copy/sub","database":null}]"#
            let target = BackupImportTarget(id: "demo_copy", path: "demo_copy")
            try save(#"[{"id":"legacy","kind":"other"}]"#, to: settings.sites)
            if case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target)) {
                XCTAssertTrue(issues.contains(.unrecognized))
            } else { XCTFail() }
            try save(row, to: settings.sites)
            guard case .candidate(let proposal) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertNotEqual(proposal.id, target.id)
            let cli = try stack.siteBackup(action: "import", site: target.id, file: output, path: target.path)
            XCTAssertTrue(cli.conflicts?.isEmpty == false)
            if case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target)) {
                XCTAssertTrue(issues.contains(.overlap))
            } else { XCTFail() }
            try save("[]", to: settings.sites)
            guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target)) else { return XCTFail() }
            var changing = BackupContext()
            changing.beforeImportSwap = { try save(row, to: settings.sites) }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: changing))
            XCTAssertFalse(entryIsMissing(plan.destination))
        }
    }

    func testReviewInventoryBeforeTrashOnResume() throws {
        try withStaticSite { _, stack, settings in
            let record = try interrupted(stack, point: "before-trash", trash: true)
            XCTAssertTrue(record.trash)
            try save("late edit", to: settings.htdocs.appending(path: "demo/.hidden"))
            XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", trash: { _ in XCTFail("Moved edited folder"); return nil }))
            XCTAssertFalse(entryIsMissing(record.file(stack.layout)))
        }
    }

    func testReviewSymlinkInUnsupportedPathAndOptionThree() throws {
        try withStaticSite { _, stack, settings in
            let receipt = try stack.deleteSiteWithBackup(review(stack)).backup.receipt
            try stack.createSite(id: "demo", path: "current", kind: .staticSite)
            let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            try fs.createSymbolicLink(at: settings.htdocs.appending(path: "legacy"),
                                      withDestinationURL: settings.htdocs.appending(path: site.path))
            let bytes = try Data(contentsOf: settings.sites)
            let peer = #",{"id":"foreign","kind":"other","path":"legacy/sub","database":null}]"#
            try (bytes.dropLast() + Data(peer.utf8)).write(to: settings.sites)
            let blocker = try SiteRegistry(settings).unsupportedRegistrationBlocker(for: site, schemas: [])
            XCTAssertEqual(blocker, .unrecognizedRegistration("foreign"))
            let comparison = RecreationComparison(site, state: .init(creationId: receipt.creationId), history: nil)
            for row in [peer, #",{"id":"foreign","kind":"other","path":"elsewhere"}]"#] {
                try (bytes.dropLast() + Data(row.utf8)).write(to: settings.sites)
                let match = try XCTUnwrap(stack.recreationBackups(comparison, vault: .init()).first)
                XCTAssertFalse(match.eligible)
                XCTAssertTrue(match.limits.contains(.unrecognized))
            }
        }
    }

    func testReviewImportRejectsDuplicateNestedKeys() throws {
        try withStaticSite { _, stack, settings in
            let receipt = try stack.deleteSiteWithBackup(review(stack)).backup.receipt
            let file = try stack.reviewGeneration(receipt)
            let target = BackupImportTarget(id: "copy", path: "copy")
            let invalid = #"[{"id":"legacy","kind":"other","path":"other","database":null,"nested":{"ref":"first","ref":"second"}}]"#
            try save(invalid, to: settings.sites)
            XCTAssertThrowsError(try stack.performBackup(.importCandidate(file)))
            XCTAssertThrowsError(try stack.performBackup(.planImport(file, target)))
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), invalid)
        }
    }

    func testReviewImportRechecksHistoryAndDestinationDigest() throws {
        for fault in ["history", "content", "duplicate"] {
            try withStaticSite { _, stack, settings in
                let receipt = try stack.deleteSiteWithBackup(review(stack)).backup.receipt
                let file = try stack.reviewGeneration(receipt)
                let target = BackupImportTarget(id: "copy", path: "copy")
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target))
                else { return XCTFail() }
                var context = BackupContext()
                context.beforeImportSwap = {
                    switch fault {
                    case "history": try directory(settings.dumps.appending(path: target.id))
                    case "duplicate":
                        try save(#"[{"id":"other","kind":"other","database":null,"path":"copy","path":"elsewhere"}]"#, to: settings.sites)
                    default: try save("late edit", to: plan.destination.appending(path: ".hidden"))
                    }
                }
                XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: context), fault)
                XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
                if fault == "content" || fault == "duplicate" { XCTAssertFalse(entryIsMissing(plan.destination)) }
            }
        }
    }

    func testReviewFinalInventoryCancellation() throws {
        try withStaticSite { root, stack, settings in
            let verified = root.appending(path: "verified")
            let cancel = root.appending(path: "cancel")
            var context = BackupContext(progress: { event in
                if !entryIsMissing(verified), event.phase == .inventory, event.cancellable, (event.count ?? 0) > 0 {
                    try? save("requested", to: cancel)
                }
            }, cancelled: { !entryIsMissing(cancel) })
            context.preDeleteCheckpoint = { if $0 == "verified" { try save("ready", to: verified) } }
            XCTAssertThrowsError(try stack.deleteSiteWithBackup(review(stack), context: context)) {
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .cancelled)
            }
            XCTAssertFalse(entryIsMissing(cancel))
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            XCTAssertEqual(try SiteRegistry(settings).sites.first?.id, "demo")
        }
    }

    func testReviewRetryNamesExistingImportResources() throws {
        try withStaticSite { _, stack, settings in
            let receipt = try stack.deleteSiteWithBackup(review(stack)).backup.receipt
            let file = try stack.reviewGeneration(receipt)
            let target = BackupImportTarget(id: "demo-old", path: "demo-old")
            let destination = settings.htdocs.appending(path: target.path)
            try directory(destination)
            let marker = destination.appending(path: "kept")
            try save("prior", to: marker)
            let state = stack.layout.state.appending(path: target.id + ".json")
            let connection = siteConfig(target.id, layout: stack.layout)
            try save("prior", to: state)
            try save("prior", to: connection)
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, target)) else { return XCTFail() }
            for issue in [BackupImportConflict.destination, .state, .connection] {
                XCTAssertTrue(issues.contains(issue))
                XCTAssertFalse(issue.message.isEmpty)
            }
            guard case .candidate(let next) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertNotEqual(next.id, target.id)
            for path in [marker, state, connection] {
                XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "prior")
            }
        }
    }

    func testReviewSingleFileWithoutBackup() throws {
        try withStaticSite { _, stack, settings in
            let site = Site(id: "script", name: "Script", path: "script.php", kind: .php, database: nil, php: "8.3", creationId: UUID())
            let file = settings.htdocs.appending(path: site.path)
            try save("<?php echo 1;", to: file)
            try encode([site], to: settings.sites)
            let first = try stack.siteDeletionPlan(id: site.id)
            try writePrivateFile(Data("<?php echo 2;".utf8), to: file)
            let second = try stack.siteDeletionPlan(id: site.id)
            XCTAssertNotEqual(first, second)
            try stack.deleteSite(id: site.id, confirmedPlan: second)
            XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "<?php echo 2;")
        }
    }

    func testReviewCLISharedOutputNoticeAndPlainTokenRefused() throws {
        try withStaticSite { _, stack, settings in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let output = settings.sharedRoot.appending(path: "copy.lws")
            let args = ["--home", stack.layout.root.path, "site", "delete", "--id", "demo", "--full-backup", "--output", output.path]
            let plain = try stack.siteDeletionPlan(id: "demo", remember: true)
            XCTAssertFalse(command(cli, args + ["--yes", "--plan-token", try XCTUnwrap(plain.token).uuidString]).ok)
            let expected = coreText("siteBackup.export-shared", coreText("siteBackup.contains.files"))
            let dry = command(cli, args + ["--dry-run", "--json"])
            XCTAssertTrue(dry.ok)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(dry.text.utf8)) as? [String: Any])
            XCTAssertEqual(json["notice"] as? String, expected)
            XCTAssertTrue(command(cli, args + ["--dry-run"]).text.contains(expected))
            XCTAssertTrue(entryIsMissing(output))
            var context = BackupContext()
            context.preDeleteCheckpoint = { if $0 == "verified" { throw POSIXError(.EIO) } }
            let failure = try aborted(stack, review(stack, output: output), context)
            XCTAssertEqual(failure.output, output)
            XCTAssertTrue(failure.localizedDescription.contains(expected))
            XCTAssertFalse(entryIsMissing(output))
        }
    }

    func testPreflightProtectionZeroSitesAndDirectImport() throws {
        try withStaticSite { root, stack, settings in
            let output = root.appending(path: "copy.lws")
            let original = try XCTUnwrap(SiteRegistry(settings).sites.first)
            let before = try Data(contentsOf: settings.sites)
            let plan = try review(stack, output: output)
            XCTAssertTrue(plan.registrationOnly)
            XCTAssertEqual(plan.fileCount, 1)
            XCTAssertEqual(plan.fileBytes, 4)
            XCTAssertNotNil(plan.neededBytes)
            XCTAssertNotNil(plan.freeBytes)
            XCTAssertTrue(entryIsMissing(plan.vault) && entryIsMissing(output))
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            let result = try stack.deleteSiteWithBackup(plan)
            let receipt = result.backup.receipt
            XCTAssertGreaterThan(result.backup.bytes, 0)
            XCTAssertEqual(plan.neededBytes, UInt64(result.backup.bytes))
            XCTAssertEqual(try Data(contentsOf: receipt.archive), try Data(contentsOf: output))
            XCTAssertEqual(try SiteRegistry(settings).sites, [])
            let row = try XCTUnwrap(listed(stack).first)
            XCTAssertTrue(row.pinned)
            XCTAssertEqual(row.verification, "verified")
            XCTAssertEqual(row.purpose, "pre-delete")
            XCTAssertEqual(row.creationId, original.creationId)
            XCTAssertThrowsError(try stack.performBackup(.change(receipt, .delete)))
            let file = try stack.reviewGeneration(receipt)
            guard case .candidate(var target) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertEqual(target.id, "demo-old")
            target.name = "Earlier site"
            let source = try BackupFileStamp(receipt.archive)
            guard case .importPlanned(.ready(let checked)) = try stack.performBackup(.planImport(file, target)),
                  case .imported(let created, _) = try stack.performBackup(.confirmImport(checked.review)) else { return XCTFail() }
            XCTAssertNotEqual(created.creationId, receipt.creationId)
            XCTAssertEqual(try SiteRegistry(settings).sites.first?.name, target.name)
            XCTAssertEqual(try BackupFileStamp(receipt.archive), source)
            XCTAssertEqual(try String(contentsOf: checked.destination.appending(path: ".hidden"), encoding: .utf8), "demo")
            try stack.createSite(id: "demo", path: "second", kind: .staticSite)
            let replacement = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "demo" })
            XCTAssertNotEqual(replacement.creationId, receipt.creationId)
            let comparison = RecreationComparison(replacement, state: .init(unsaved: true, creationId: receipt.creationId), history: nil)
            let matches = try stack.recreationBackups(comparison, vault: .init(location: plan.vault, marker: receipt.vault.marker))
            XCTAssertEqual(matches.map(\.row.receipt), [receipt])
            XCTAssertTrue(matches[0].eligible)
            XCTAssertEqual(matches[0].change, .unsaved)
            var later = RecreationComparison(replacement, state: .init(unsaved: false, creationId: receipt.creationId), history: nil)
            later.applied = GenerationSummary(id: "later", createdAt: .distantFuture, host: "test", parent: nil)
            XCTAssertEqual(try stack.recreationBackups(later, vault: .init()).first?.change, .savedLater)
            let unrelated = RecreationComparison(replacement, state: .init(creationId: UUID()), history: nil)
            XCTAssertTrue(try stack.recreationBackups(unrelated, vault: .init()).isEmpty)
            guard case .candidate(let next) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertEqual(next.id, "demo-old-2")
            _ = try stack.performBackup(.change(receipt, .unpin))
            _ = try stack.performBackup(.change(receipt, .delete))
            XCTAssertTrue(try listed(stack).isEmpty)
        }
    }

    func testReadonlySourceAndUnknownRowsSurviveImportAndRollback() throws {
        try withStaticSite { _, stack, settings in
            let receipt = try stack.deleteSiteWithBackup(review(stack)).backup.receipt
            try stack.createSite(id: "demo", path: "next", kind: .staticSite)
            let unknown = #"{"id":"external","kind":"future","path":"demo-old","database":"lw_external","custom":9007199254740993}"#
            let initial = try Data(contentsOf: settings.sites)
            try (initial.dropLast() + Data((",\n" + unknown + "]").utf8)).write(to: settings.sites)
            let before = try Data(contentsOf: settings.sites)
            let row = try SiteRegistry(settings).registration(at: 0)
            let file = try stack.reviewGeneration(receipt)
            guard case .candidate(let target) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
            XCTAssertEqual(target.id, "demo-old-2")
            let invalid = BackupImportTarget(id: "external", path: "demo-old/nested", name: " ", php: "9.9")
            guard case .importPlanned(.blocked(let issues)) = try stack.performBackup(.planImport(file, invalid)) else { return XCTFail() }
            for issue in [BackupImportConflict.invalidName, .reservedID, .overlap, .php] { XCTAssertTrue(issues.contains(issue)) }
            guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, target)) else { return XCTFail() }
            var abort = BackupContext()
            let displaced = settings.sharedRoot.appending(path: "displaced")
            abort.beforeImportSwap = {
                try fs.moveItem(at: plan.destination, to: displaced)
                try fs.copyItem(at: displaced, to: plan.destination)
            }
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review), context: abort))
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertFalse(entryIsMissing(plan.destination))
            try fs.moveItem(at: plan.destination, to: settings.sharedRoot.appending(path: "replacement"))
            let bytes = try Data(contentsOf: receipt.archive)
            try writePrivateFile(bytes, to: receipt.archive)
            XCTAssertThrowsError(try stack.performBackup(.confirmImport(plan.review)))
            XCTAssertTrue(entryIsMissing(plan.destination))
            let checked = try stack.reviewGeneration(receipt)
            guard case .importPlanned(.ready(let retry)) = try stack.performBackup(.planImport(checked, target)),
                  case .imported = try stack.performBackup(.confirmImport(retry.review)) else { return XCTFail() }
            XCTAssertEqual(try SiteRegistry(settings).registration(at: 0), row)
            XCTAssertTrue(try String(contentsOf: settings.sites, encoding: .utf8).contains(unknown))
        }
    }

    func testPreflightAndEarlyFailuresNeverRemoveAnything() throws {
        try withStaticSite { root, stack, settings in
            let data = try Data(contentsOf: settings.sites)
            let folder = settings.htdocs.appending(path: "demo")
            let file = folder.appending(path: ".hidden")
            let plan = try review(stack)
            var noSpace = BackupContext()
            noSpace.preDeleteFreeBytes = 0
            XCTAssertEqual(try aborted(stack, plan, noSpace).cause, .space)
            XCTAssertTrue(entryIsMissing(plan.vault))
            for lock in [".lock", ".db-admin.lock"] {
                try stack.withLocalLock(at: stack.layout.root.appending(path: lock)) {
                    XCTAssertEqual(try aborted(stack, plan, .init()).cause, .busy)
                    XCTAssertThrowsError(try stack.reviewPreDelete(plan.plan))
                }
            }
            let shared = settings.sharedRoot.appending(path: "public-vault")
            XCTAssertThrowsError(try stack.reviewPreDelete(plan.plan, vault: .init(location: shared)))
            XCTAssertTrue(try stack.reviewPreDelete(plan.plan, vault: .init(location: shared, allowShared: true)).shared)
            let denied = root.appending(path: "denied")
            try directory(denied, privateAccess: true)
            XCTAssertEqual(chmod(denied.path, 0o500), 0)
            XCTAssertThrowsError(try stack.reviewPreDelete(plan.plan, vault: .init(location: denied)))
            XCTAssertEqual(chmod(denied.path, 0o700), 0)
            XCTAssertEqual(chmod(file.path, 0), 0)
            XCTAssertThrowsError(try review(stack))
            XCTAssertEqual(chmod(file.path, 0o600), 0)
            let partial = settings.dumps.appending(path: "demo")
            try directory(partial)
            try save("{}", to: partial.appending(path: "partial.json"))
            XCTAssertThrowsError(try review(stack)) { XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .history) }
            XCTAssertEqual(try Data(contentsOf: settings.sites), data)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "demo")
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
        }
    }

    func testProtectedTrashRequiresComparableIdentityAndSharedGenerationMustBeComplete() throws {
        try withStaticSite { _, stack, settings in
            var site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            site.folderIdentity = nil
            try encode([site], to: settings.sites)
            let plan = try stack.siteDeletionPlan(id: site.id, deleteFolder: true)
            XCTAssertThrowsError(try stack.reviewPreDelete(plan)) {
                XCTAssertEqual(($0 as? PreDeleteFailure)?.cause, .identity)
            }
            let prior = try Data(contentsOf: settings.sites)
            let shared = settings.sharedRoot.appending(path: "vault")
            let keep = try stack.siteDeletionPlan(id: site.id)
            let review = try stack.reviewPreDelete(keep, vault: .init(location: shared, allowShared: true))
            var context = BackupContext()
            context.preDeleteCheckpoint = { step in
                guard step == "published" else { return }
                let folder = try XCTUnwrap(fs.contentsOfDirectory(atPath: shared.path).first { UUID(uuidString: $0) != nil })
                try fs.moveItem(at: shared.appending(path: folder + "/generation.lws"), to: shared.appending(path: "syncing"))
            }
            let failure = try aborted(stack, review, context)
            let receipt = try XCTUnwrap(failure.backup)
            XCTAssertEqual(failure.cause, .verification)
            XCTAssertEqual(try Data(contentsOf: settings.sites), prior)
            XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8), "demo")
            XCTAssertTrue(try stack.deletionRecords().isEmpty)
            try fs.moveItem(at: shared.appending(path: "syncing"), to: receipt.archive)
            XCTAssertEqual(try stack.reviewGeneration(receipt).creationId, site.creationId)
        }
    }

    func testInventoryAndOwnershipRacesKeepPublishedBackup() throws {
        for event in ["add", "change", "remove", "touch", "registry", "row", "creation", "owner", "admin", "vault", "verify"] {
            try withStaticSite { root, stack, settings in
                let plan = try review(stack)
                let file = settings.htdocs.appending(path: "demo/.hidden")
                let state = stack.layout.state.appending(path: "demo.json")
                let original = try Data(contentsOf: settings.sites)
                let identity = try FolderIdentity(file.deletingLastPathComponent())
                var context = BackupContext()
                context.preDeleteCheckpoint = { step in
                    guard step == (event == "verify" ? "published" : "verified") else { return }
                    switch event {
                    case "add": try save("new", to: settings.htdocs.appending(path: "demo/new"))
                    case "change": try save("same", to: file)
                    case "remove": try fs.removeItem(at: file)
                    case "touch": try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: file.path)
                    case "registry": try (original + Data([10])).write(to: settings.sites)
                    case "row":
                        var rows = try SiteRegistry(settings).sites
                        rows[0].createdFolder = false
                        try encode(rows, to: settings.sites)
                    case "creation":
                        var rows = try SiteRegistry(settings).sites
                        rows[0].creationId = UUID()
                        try encode(rows, to: settings.sites)
                    case "owner": try encode(GenerationState(unsaved: true, creationId: UUID(), database: "lw_other"), to: state)
                    case "admin":
                        let hold = DatabaseAdminHold(directory: try DatabaseDirectoryRegistration(layout: stack.layout, settings: settings))
                        try writePrivateFile(backupJSON(hold), to: stack.databaseHoldFile)
                    case "vault":
                        try fs.moveItem(at: plan.vault, to: root.appending(path: "disconnected"))
                        try directory(plan.vault, privateAccess: true)
                    default:
                        let folder = try XCTUnwrap(fs.contentsOfDirectory(atPath: plan.vault.path).first { UUID(uuidString: $0) != nil })
                        let archive = plan.vault.appending(path: folder + "/generation.lws")
                        var bytes = try Data(contentsOf: archive)
                        bytes[bytes.count - 1] ^= 1
                        try bytes.write(to: archive)
                    }
                }
                let failure = try aborted(stack, plan, context)
                let receipt = try XCTUnwrap(failure.backup, event)
                if event == "vault" {
                    try fs.removeItem(at: plan.vault)
                    try fs.moveItem(at: root.appending(path: "disconnected"), to: plan.vault)
                }
                XCTAssertEqual(try listed(stack).map(\.generation), [receipt.generation], event)
                XCTAssertEqual(try FolderIdentity(file.deletingLastPathComponent()), identity)
                XCTAssertTrue(try stack.deletionRecords().isEmpty)
                if !["creation", "registry", "row"].contains(event) { XCTAssertEqual(try Data(contentsOf: settings.sites), original) }
                XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo"])
            }
        }
    }

    func testChangeDuringCaptureAndExportFailure() throws {
        try withStaticSite { root, stack, settings in
            let plan = try review(stack)
            let file = settings.htdocs.appending(path: "demo/.hidden")
            let change = BackupContext(progress: { event in
                if event.phase == .writing { try? save("edited", to: file) }
            })
            XCTAssertNil(try aborted(stack, plan, change).backup)
            let output = root.appending(path: "export.lws")
            var context = BackupContext()
            context.copyError = ENOSPC
            let failure = try aborted(stack, review(stack, output: output), context)
            XCTAssertEqual(failure.cause, .space)
            XCTAssertTrue(entryIsMissing(output))
            let result = try stack.deleteSiteWithBackup(review(stack, output: output))
            XCTAssertTrue(result.reused)
            XCTAssertEqual(result.backup.receipt, failure.backup)
            XCTAssertEqual(try listed(stack).count, 1)
        }
    }

    func testProcessKillAndResumeBoundaries() throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        guard executable.lastPathComponent == "Runner", let parent = env["LOCALWEB_SERVICE_TEST_DIR"] else {
            throw XCTSkip("Requires the isolated test runner")
        }
        if let name = env["LWS_KILL_FIXTURE"], let point = env["LWS_KILL_POINT"] {
            guard matches(name, #"^t[A-Za-z0-9]{6}\z"#) else { return XCTFail() }
            let root = URL(fileURLWithPath: parent).appending(path: name)
            var stack = LocalStack(home: root.appending(path: "local"))
            var context = BackupContext()
            context.preDeleteCheckpoint = { if $0 == point { kill(getpid(), SIGKILL) } }
            stack.deletionCheckpoint = { if $0 == point { kill(getpid(), SIGKILL) } }
            _ = try stack.deleteSiteWithBackup(review(stack), context: context)
            return XCTFail("Checkpoint was missed")
        }
        for point in ["before-publish", "published", "verified", "after-connection"] {
            try withStaticSite { root, stack, settings in
                let child = Process()
                child.executableURL = executable
                child.arguments = ["PreDeleteBackupTests.testProcessKillAndResumeBoundaries"]
                child.environment = env.merging(["LWS_KILL_FIXTURE": root.lastPathComponent, "LWS_KILL_POINT": point]) { _, new in new }
                child.standardOutput = FileHandle.nullDevice
                try child.run()
                child.waitUntilExit()
                XCTAssertEqual(child.terminationReason, .uncaughtSignal)
                XCTAssertEqual(child.terminationStatus, SIGKILL)
                let rows = try listed(stack)
                XCTAssertEqual(rows.count, point == "before-publish" ? 0 : 1)
                if point == "after-connection" {
                    XCTAssertThrowsError(try review(stack))
                    XCTAssertThrowsError(try stack.deleteSite(id: "demo"))
                    let resume = try stack.resumeDeletionPlan(id: "demo")
                    XCTAssertEqual(resume.fullBackup?.receipt.generation, rows.first?.generation)
                    try stack.resumeDeletion(id: "demo", planToken: resume.token)
                    XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", planToken: resume.token))
                } else {
                    if point == "verified" { try save("edited", to: settings.htdocs.appending(path: "demo/.hidden")) }
                    let result = try stack.deleteSiteWithBackup(review(stack))
                    XCTAssertEqual(result.reused, point == "published")
                }
                XCTAssertEqual(try listed(stack).count, point == "verified" ? 2 : 1)
                XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
            }
        }
    }

    private func installPHP(_ series: String, in settings: Settings) throws {
        for (name, version) in [("bin/php", series + ".1"), ("sbin/php-fpm", "PHP " + series + ".1 (fpm-fcgi)")] {
            let tool = settings.brewPrefix.appending(path: "opt/php@" + series + "/" + name)
            try directory(tool.deletingLastPathComponent(), privateAccess: true)
            try save("#!/bin/sh\nprintf '%s' '\(version)'\n", to: tool)
            XCTAssertEqual(chmod(tool.path, 0o700), 0)
        }
    }

    func testReviewOneExhaustedProposalDoesNotHideOtherGenerations() throws {
        try withStaticSite { _, stack, settings in
            try installPHP("8.3", in: settings)
            let old = try XCTUnwrap(SiteRegistry(settings).sites.first)
            _ = try stack.siteBackup(action: "create", site: old.id)
            let script = Site(id: old.id, name: "Script", path: "demo.php", kind: .php,
                              database: nil, php: "8.3", creationId: old.creationId)
            try save("<?php echo 1;", to: settings.htdocs.appending(path: script.path))
            try encode([script], to: settings.sites)
            _ = try stack.siteBackup(action: "create", site: old.id)
            let current = Site(id: old.id, name: "Current", path: "current", kind: .staticSite, database: nil, creationId: UUID())
            try encode([current], to: settings.sites)
            for n in 1...256 {
                try directory(settings.htdocs.appending(path: n == 1 ? "demo-old" : "demo-old-\(n)"))
            }
            let comparison = RecreationComparison(current, state: .init(creationId: old.creationId), history: nil)
            let items = try stack.recreationBackups(comparison, vault: .init())
            XCTAssertEqual(items.count, 2)
            XCTAssertEqual(items.filter(\.eligible).count, 1)
            let blocked = try XCTUnwrap(items.first { !$0.eligible })
            XCTAssertEqual(blocked.row.verification, .verified)
            XCTAssertEqual(blocked.proposalFailure, coreText("backupFailure.candidateLimit"))
            XCTAssertTrue(items.first(where: \.eligible)?.source?.singleFile == true)
        }
    }

    func testReviewEarlierPHPWithAlternativeSeries() throws {
        try withStaticSite { _, stack, settings in
            try installPHP("8.3", in: settings)
            try stack.createSite(id: "web", kind: .php, php: "8.3")
            let receipt = try stack.deleteSiteWithBackup(review(stack, "web")).backup.receipt
            try stack.createSite(id: "web", path: "current", kind: .staticSite)
            let site = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == "web" })
            let comparison = RecreationComparison(site, state: .init(creationId: receipt.creationId), history: nil)
            try fs.moveItem(at: settings.brewPrefix.appending(path: "opt/php@8.3"), to: settings.brewPrefix.appending(path: "off"))
            XCTAssertTrue(try XCTUnwrap(stack.recreationBackups(comparison, vault: .init()).first).limits.contains(.php))
            try installPHP("8.4", in: settings)
            XCTAssertTrue(try XCTUnwrap(stack.recreationBackups(comparison, vault: .init()).first).eligible)
        }
    }

    func testPHPFolderAndSingleFileOnlyIncludeSelectedSite() throws {
        try withStaticSite { _, stack, settings in
            for (name, version) in [("bin/php", "8.3.1"), ("sbin/php-fpm", "PHP 8.3.1 (fpm-fcgi)")] {
                let tool = settings.brewPrefix.appending(path: "opt/php@8.3/" + name)
                try directory(tool.deletingLastPathComponent(), privateAccess: true)
                try save("#!/bin/sh\nprintf '%s' '\(version)'\n", to: tool)
                XCTAssertEqual(chmod(tool.path, 0o700), 0)
            }
            let excluded = stack.layout.data.appending(path: "other")
            let script = Site(id: "script", name: "Script", path: "script.php", kind: .php,
                              database: nil, php: "8.3", creationId: UUID())
            try save("<?php echo 1;", to: settings.htdocs.appending(path: script.path))
            try SiteRegistry.apply(.add(SiteRegistry.registration(for: script)), id: script.id, in: settings, layout: stack.layout)
            try stack.createSite(id: "web", kind: .php, php: "8.3")
            try save("<?php echo 2;", to: settings.htdocs.appending(path: "web/index.php"))
            for id in ["web", "script"] {
                try save("excluded", to: excluded)
                let result = try stack.deleteSiteWithBackup(review(stack, id))
                let (manifest, _) = try SiteBackupArchive.read(result.backup.location)
                XCTAssertEqual(manifest.members.map(\.path), id == "web" ? ["site", "site/index.php"] : ["site"])
                XCTAssertEqual(manifest.purpose, "pre-delete")
                XCTAssertEqual(try String(contentsOf: excluded, encoding: .utf8), "excluded")
                // An uninitialized MariaDB directory must be empty at import.
                try fs.removeItem(at: excluded)
                let file = try stack.reviewGeneration(result.backup.receipt)
                guard case .candidate(let proposed) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
                XCTAssertEqual(proposed.path, id == "web" ? "web-old" : "script-old.php")
                guard case .importPlanned(.ready(let plan)) = try stack.performBackup(.planImport(file, proposed)),
                      case .imported = try stack.performBackup(.confirmImport(plan.review)) else { return XCTFail() }
            }
            XCTAssertTrue(try listed(stack).allSatisfy { $0.pinned && $0.verification == "verified" })
            XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "demo/.hidden"), encoding: .utf8), "demo")
        }
    }

    func testCLIConsentTokenAndJSON() throws {
        try withStaticSite { root, stack, settings in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let prefix = ["--home", stack.layout.root.path]
            let plain = prefix + ["site", "delete", "--id", "demo"]
            let vault = settings.sharedRoot.appending(path: "vault")
            let output = root.appending(path: "archive.lws")
            let protected = plain + ["--full-backup", "--json", "--vault", vault.path, "--output", output.path]
            XCTAssertNotEqual(command(cli, protected + ["--dry-run"]).code, 0)
            let allowed = protected + ["--allow-shared-vault"]
            func json(_ args: [String]) throws -> [String: Any] {
                let result = command(cli, args)
                XCTAssertTrue(result.ok)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
            }
            let dry = try json(allowed + ["--dry-run"])
            XCTAssertEqual(dry["vault"] as? String, vault.path)
            XCTAssertEqual(dry["destination"] as? String, output.path)
            XCTAssertTrue(entryIsMissing(vault) && entryIsMissing(output))
            let yes = ["--yes", "--plan-token", try XCTUnwrap(dry["planToken"] as? String)]
            XCTAssertNotEqual(command(cli, plain + yes).code, 0)
            let deleted = try json(allowed + yes)
            XCTAssertEqual(deleted["pinned"] as? Bool, true)
            XCTAssertEqual(deleted["purpose"] as? String, "pre-delete")
            XCTAssertFalse(entryIsMissing(output))
            let generation = try XCTUnwrap(deleted["generation"] as? String)
            let request = prefix + ["site-backup", "import", "--generation", generation, "--json", "--vault", vault.path,
                "--allow-shared-vault", "--name", "Earlier"]
            XCTAssertEqual(try json(request + ["--dry-run"])["site"] as? String, "demo-old")
            XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
            XCTAssertNotNil(try json(request + ["--confirm"])["creationId"])
            XCTAssertEqual(try SiteRegistry(settings).sites.first?.name, "Earlier")
        }
    }

    func testLegacySQLProvenance() throws {
        try withStaticSite { _, stack, settings in
            let site = Site(id: "old", name: "Old", path: "old", kind: .php, database: "lw_old", php: "8.3", creationId: UUID())
            let deletion = try DeletionRecord(site: site, registration: SiteRegistry.registration(for: site), index: 0,
                settings: settings, layout: stack.layout, folderIdentity: nil, trash: false, schema: site.database, pending: nil)
            let sql = deletion.backup(stack.layout)
            try writePrivateFile(Data("sample\n-- Dump completed\n".utf8), to: sql)
            let stamp = try BackupFileIdentity(sql)
            func entry() throws -> LocalArchiveEntry { try XCTUnwrap(stack.listLocalArchives().first) }
            XCTAssertEqual(try entry().legacySQL?.creationSource, .noRecord)
            XCTAssertNotNil(try entry().legacySQL?.fileCreatedAt)
            XCTAssertNil(try entry().createdAt)
            try encode(deletion, to: deletion.file(stack.layout))
            XCTAssertEqual(try entry().legacySQL?.schemaSource, .deletionRecord)
            XCTAssertEqual(try entry().schema, site.database)
            try fs.removeItem(at: deletion.file(stack.layout))
            try directory(deletion.archive)
            let row = Generation(site: site.id, database: "lw_old", id: "first", parent: nil,
                sha256: String(repeating: "a", count: 64), size: 42, createdAt: Date(), host: "example",
                product: "MariaDB", version: "11.8", appVersion: "1.3.0", complete: true, creationId: site.creationId)
            try encode(row, to: deletion.archive.appending(path: "first.json"))
            XCTAssertEqual(try entry().legacySQL?.creationSource, .generationManifests)
            XCTAssertEqual(try entry().creationId, site.creationId)
            let second = Generation(site: row.site, database: row.database, id: "second", parent: row.id,
                sha256: row.sha256, size: row.size, createdAt: Date(), host: row.host, product: row.product,
                version: row.version, appVersion: row.appVersion, complete: true, creationId: UUID())
            try encode(second, to: deletion.archive.appending(path: "second.json"))
            XCTAssertEqual(try entry().legacySQL?.creationSource, .inconsistent)
            XCTAssertNil(try entry().schema)
            try save("{}", to: deletion.archive.appending(path: "second.json"))
            XCTAssertNil(try entry().schema)
            XCTAssertNil(try entry().creationId)
            XCTAssertEqual(try BackupFileIdentity(sql), stamp)
        }
    }
}
#endif
