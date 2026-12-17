import XCTest
@testable import LocalWebCore
@testable import LocalWebStack

private final class ReviewProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var choices: [ResolutionChoice] = []
    private var cancelled = 0
    var runs: [ResolutionChoice] { lock.withLock { choices } }
    var discarded: Int { lock.withLock { cancelled } }

    func review(_ comparison: RecreationComparison, risks: [StartBlocker] = [],
                gate: DispatchSemaphore? = nil, failure: ResolutionFailure? = nil) -> ReviewedRecreation {
        ReviewedRecreation(comparison: comparison, archiveReasons: [], deleteReasons: risks, discard: {
            self.lock.withLock { self.cancelled += 1 }
        }, run: { choice, context throws(ResolutionFailure) in
            self.lock.withLock { self.choices.append(choice) }
            context.progress(.verifying)
            _ = gate?.wait(timeout: .now() + 10)
            if let failure { throw failure }
            let sql = fs.temporaryDirectory.appending(path: "backups/detached-demo-\(UUID())/database.sql")
            return ResolutionResult(operationID: UUID(), siteID: comparison.siteID,
                                    archiveSQL: choice == .archiveAndUseNew ? sql : nil,
                                    newDBRestored: true, started: true)
        })
    }
}

@MainActor
final class ResolutionPanelTests: XCTestCase {
    private let old = UUID()
    private let new = UUID()
    private var mismatch: StartBlocker { .differentCreations(local: old, shared: new) }

    private func fixture() throws -> (DashboardModel, DashboardSite, RecreationComparison) {
        let parent = ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? fs.temporaryDirectory
        let root = canonical(parent).appending(path: UUID().uuidString)
        try directory(root, privateAccess: true)
        addTeardownBlock { try removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups] {
            try directory(folder, privateAccess: true)
        }
        let model = DashboardModel(stack: stack)
        let site = Site(id: "demo", name: "新しいサイト", path: "demo", kind: .php, database: "lw_demo", creationId: new)
        let comparison = RecreationComparison(site, state: GenerationState(generation: "earlier", creationId: old,
                                                                           database: site.database), history: nil)
        let displayed = DashboardSite(id: site.id, name: site.name, php: nil, usesDatabase: true, url: root,
                                      published: false, generations: nil, lastError: nil,
                                      startBlocker: mismatch, comparison: comparison)
        model.selected = site.id
        return (model, displayed, comparison)
    }

    private func waitFor(_ condition: () -> Bool, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testEveryReasonBlocksStartWithVisibleLocalizedText() async throws {
        let (model, original, _) = try fixture()
        let reasons: [StartBlocker] = [
            .busy, .interruptedResolution, .interruptedFullRestore, .interruptedRestore, .interruptedDeletion,
            .registrationChanged, .unreadableState, .missingLocalID, .missingSharedID, .legacyRegistration,
            .sameCreation, .unverifiedIdentity, .unknownOrigin, .databaseMismatch, .invalidConnection,
            .sharedDatabase, .invalidPending, .pendingDump, .syncIncomplete, .missingDump, .missingManifest,
            .incompleteGeneration, .invalidManifest, .corruptDump, .invalidHistory, .foreignGeneration,
            .noHead, .multipleHeads, .missingApplied, mismatch, .unsaved, .pendingWhilePublished, .branchChoice,
            .saveFailure, .unknownSaveState, .published, .adminWrites, .unregisteredDatadir, .serviceUnavailable, .planChanged,
        ]
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                let bundle = try XCTUnwrap(Localization.resourceBundle(in: AppLocalization.bundle))
                for key in ["resolution.blocked", "resolution.cannotStart", "resolution.banner", "resolution.choose"] {
                    XCTAssertNotEqual(bundle.localizedString(forKey: key, value: nil, table: nil), key)
                }
                var site = original
                site.startBlocker = nil
                XCTAssertTrue(model.canStart(site))
                var texts = Set<String>()
                for blocker in reasons {
                    site.startBlocker = blocker
                    let display = try XCTUnwrap(StartPresentation(site))
                    XCTAssertFalse(model.canStart(site))
                    XCTAssertEqual(model.startExplanation(site), display.startText)
                    XCTAssertEqual(display.label, blocker.label)
                    XCTAssertEqual(display.guidance, blocker.guidance)
                    XCTAssertFalse(display.guidance.isEmpty)
                    XCTAssertTrue(texts.insert(display.startText).inserted)
                    if blocker == mismatch {
                        XCTAssertEqual(display.title, language == "ja" ? "このMacに以前のサイトのデータが残っています"
                                       : "This Mac still has data from an earlier site")
                        XCTAssertEqual(display.startText, language == "ja" ? "起動できません: 以前のサイトのデータの扱いを選んでください"
                                       : "Can’t start: Choose what to do with the earlier site’s data")
                    } else {
                        XCTAssertTrue(display.startText.contains(blocker.label))
                    }
                }
                XCTAssertEqual(texts.count, 40)
                for event in ResolutionProgress.allCases { XCTAssertTrue(DataPresentation.phase(event).hasSuffix("…")) }
                for action in ResolutionAction.allCases { XCTAssertFalse(DataPresentation.action(action).hasPrefix("resolution.")) }
                XCTAssertEqual(DataPresentation.flag(nil), language == "ja" ? "不明" : "Unknown")
                XCTAssertEqual(DataPresentation.date(nil), DataPresentation.unknown)
                XCTAssertEqual(DataPresentation.short(old.uuidString), String(old.uuidString.prefix(8)))
            }
        }
    }

    func testOverlappingProblemsOnlyOfferValidActions() async throws {
        let (model, original, _) = try fixture()
        var site = original
        site.canAdoptLocalData = true
        site.canArchiveLocalData = true
        site.secondaryBlockers = [.unsaved, .pendingDump]
        XCTAssertTrue(try XCTUnwrap(StartPresentation(site)).canReview)
        site.secondaryBlockers = [.unknownSaveState]
        XCTAssertTrue(try XCTUnwrap(StartPresentation(site)).canReview)
        site.secondaryBlockers = [.interruptedDeletion]
        for primary in [mismatch, .syncIncomplete, .multipleHeads, .unsaved, .legacyRegistration] {
            site.startBlocker = primary
            let reason = try XCTUnwrap(StartPresentation(site))
            XCTAssertFalse(reason.canReview || reason.allowsBranch || reason.allowsAdoption ||
                           reason.allowsSave || reason.allowsRestore || reason.allowsArchive)
            model.openResolution(site)
            XCTAssertNil(model.panel)
        }
        site.secondaryBlockers = []
        XCTAssertTrue(try XCTUnwrap(StartPresentation(site)).allowsAdoption)
    }

    func testReviewCancelAndArchive() async throws {
        let (model, site, comparison) = try fixture()
        let probe = ReviewProbe()
        model.reviewRecreation = { _, _, _ in probe.review(comparison, risks: [.unsaved]) }
        model.openResolution(site)
        XCTAssertTrue(model.operation?.contains(DataPresentation.phase(.checking)) == true)
        await waitFor { !model.busy }
        model.chooseResolution(.deleteAndUseNew)
        XCTAssertFalse(model.canDeleteEarlier(site.id))
        model.closeBackup()
        XCTAssertNil(model.panel)
        XCTAssertEqual(probe.discarded, 1)
        XCTAssertTrue(probe.runs.isEmpty)
        model.openResolution(site)
        await waitFor { !model.busy }
        model.chooseResolution(.archiveAndUseNew)
        await waitFor { !model.busy }
        XCTAssertEqual(probe.runs, [.archiveAndUseNew])
        guard case .outcome(let result) = model.backup.resolution else { return XCTFail() }
        XCTAssertTrue(result.started && result.restored)
        XCTAssertNotNil(result.sql)
        XCTAssertFalse(result.removed)
    }

    func testDeleteRequiresSeparateExactConfirmation() async throws {
        let (model, site, comparison) = try fixture()
        let probe = ReviewProbe()
        model.reviewRecreation = { _, _, _ in probe.review(comparison) }
        model.openResolution(site)
        await waitFor { !model.busy }
        model.confirmDeleteEarlier("demo")
        model.chooseResolution(.deleteAndUseNew)
        for input in ["", "Demo", "demo ", "new"] {
            XCTAssertFalse(model.canDeleteEarlier(input))
            model.confirmDeleteEarlier(input)
        }
        XCTAssertTrue(probe.runs.isEmpty)
        XCTAssertTrue(model.canDeleteEarlier("demo"))
        model.confirmDeleteEarlier("demo")
        model.confirmDeleteEarlier("demo")
        await waitFor { !model.busy }
        XCTAssertEqual(probe.runs, [.deleteAndUseNew])
        guard case .outcome(let result) = model.backup.resolution else { return XCTFail() }
        XCTAssertTrue(result.removed)
        XCTAssertNil(result.sql)
    }

    func testRunExcludesOtherOperationsAndQuitWaitsForFailure() async throws {
        let (model, site, comparison) = try fixture()
        let probe = ReviewProbe()
        let gate = DispatchSemaphore(value: 0)
        let sql = model.stack.layout.backups.appending(path: ".retiring-\(UUID())/database.sql")
        let failure = ResolutionFailure(kind: .removeCopy, phase: .removingCopy, oldDBPresent: false,
            archiveSQL: sql, newDBRestored: true, started: true, nextAction: .keepCopyAndClose)
        model.reviewRecreation = { _, _, _ in probe.review(comparison, gate: gate, failure: failure) }
        model.openResolution(site)
        await waitFor { !model.busy }
        model.chooseResolution(.deleteAndUseNew)
        model.confirmDeleteEarlier("demo")
        let operation = try XCTUnwrap(model.backup.operationID)
        await waitFor { model.operation?.contains(DataPresentation.phase(.verifying)) == true }
        model.selectSite("other")
        model.selectLaunchMethod(.apache)
        model.setSharedRoot(sql)
        model.scheduleEnvironment(sql)
        model.selectDatabaseAdminPHP("8.3")
        model.openBackup(.duplicate(site.id))
        model.openBackup(.file)
        model.openArchives()
        model.reviewDeletion(site.id)
        model.restore(site.id, generation: "other")
        model.openResolution(site)
        model.closeBackup()
        XCTAssertEqual(model.selected, site.id)
        XCTAssertEqual(model.launchMode, .site)
        XCTAssertFalse(model.databaseAdminWorking)
        XCTAssertNil(model.pendingEnvironment)
        XCTAssertEqual(model.backup.operationID, operation)
        XCTAssertTrue(model.busy)
        var replies: [Bool] = []
        model.requestQuit(completion: { replies.append($0) }, waitForPreparationFrame: {
            XCTAssertTrue(replies.isEmpty && model.backupRunning)
            gate.signal()
        }, choose: { _ in XCTFail(); return .cancel })
        await waitFor { !replies.isEmpty }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(probe.runs, [.deleteAndUseNew])
        XCTAssertEqual(model.panel, .backup)
        XCTAssertEqual(model.quitState, .idle)
        guard case .outcome(let result) = model.backup.resolution else { return XCTFail() }
        XCTAssertEqual(result.failure?.nextAction, .keepCopyAndClose)
        XCTAssertEqual(result.failure?.phase, .removingCopy)
        XCTAssertEqual(result.oldDB, false)
        XCTAssertTrue(result.started && result.restored)
        XCTAssertEqual(result.sql, sql)
        XCTAssertTrue(result.title.contains(sql.path))
        XCTAssertTrue(ResolutionOutcome.retiring(sql))
    }
}

extension ResolutionPanelTests {
    func testArchivesWithoutConfigurationAndGuardedDeletion() async throws {
        let (model, _, _) = try fixture()
        let stack = model.stack
        let backups = stack.layout.backups
        let bytes = Data("fixture\n-- Dump completed\n".utf8)
        let earlier = backups.appending(path: "detached-demo-\(UUID())")
        try directory(earlier, privateAccess: true)
        try writePrivateFile(bytes, to: earlier.appending(path: "database.sql"))
        let file = backups.appending(path: "deleted-gone-\(UUID()).sql")
        try writePrivateFile(bytes, to: file)
        let journal = backups.appending(path: "detached-event-\(UUID())")
        try directory(journal, privateAccess: true)
        try writePrivateFile(Data(), to: journal.appending(path: ".restore.json"))
        let invalid = backups.appending(path: "deleted-invalid-\(UUID()).sql")
        try writePrivateFile(Data(), to: invalid)
        for purpose in LocalArchivePurpose.allCases {
            let id = UUID()
            let folder = backups.appending(path: "detached-sample-\(id)")
            try directory(folder, privateAccess: true)
            try writePrivateFile(bytes, to: folder.appending(path: "database.sql"))
            let manifest = LocalArchiveManifest(formatVersion: 1, archiveID: id, operationID: UUID(), purpose: purpose,
                createdAt: Date(timeIntervalSince1970: 1), siteID: "sample", creationId: old, schema: "lw_sample",
                appliedGeneration: nil, unsaved: nil, pending: nil,
                members: [.init(name: "database.sql", role: .database, bytes: UInt64(bytes.count),
                                sha256: SiteBackupArchive.digest(bytes))], sealed: true)
            try writePrivateFile(backupJSON(manifest), to: folder.appending(path: "archive.json"))
        }
        XCTAssertNil(model.configuration)
        model.openArchives()
        await waitFor { !model.busy }
        var state = model.backup.archives
        XCTAssertEqual(state.rows(for: nil).count, 8)
        XCTAssertEqual(Set(state.entries.map(\.integrity)), Set(LocalArchiveIntegrity.allCases))
        for purpose in LocalArchivePurpose.allCases {
            let entry = try XCTUnwrap(state.entries.first { $0.purpose == purpose })
            XCTAssertEqual(entry.archiveReason, purpose.label)
            XCTAssertEqual(entry.archiveStatus, LocalArchiveIntegrity.verified.label)
        }
        let legacy = try XCTUnwrap(state.rows(for: "demo").first)
        XCTAssertEqual(legacy.archiveReason, "旧形式（作成時のハッシュなし）")
        XCTAssertEqual(model.archiveName(legacy), "demo")
        XCTAssertEqual(DataPresentation.date(legacy.createdAt), "不明")
        let deleted = try XCTUnwrap(state.rows(for: "gone").first)
        XCTAssertEqual(deleted.archiveReason, "削除時に保存した SQL")
        XCTAssertEqual(state.rows(for: "invalid").first?.deletionBlock, .invalid)
        XCTAssertEqual(state.rows(for: "event").first?.exportBlock, .noSQL)
        state.all = true
        XCTAssertEqual(state.rows(for: "gone").first?.siteID, "gone")
        let protected = try stack.withLocalArchiveInUse(legacy.archiveID) { try stack.inspectLocalArchive(legacy) }
        XCTAssertEqual(protected.deletionBlock, .inUse)
        model.inspectArchive(protected, action: .delete)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.backup.archives.confirmation)
        model.inspectArchive(deleted, action: .delete)
        await waitFor { !model.busy }
        XCTAssertEqual(model.backup.archives.confirmation?.archiveID, deleted.archiveID)
        model.closeBackup()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        model.inspectArchive(deleted, action: .delete)
        await waitFor { !model.busy }
        model.deleteArchive()
        await waitFor { !model.busy }
        XCTAssertTrue(entryIsMissing(file))
        XCTAssertEqual(model.backup.archives.entries.count, 7)
        state.record(.stopped(.changed, location: earlier, removed: ["demo.json"], remaining: ["database.sql"]))
        XCTAssertEqual(state.error, .changed)
        XCTAssertTrue(state.result.joined().contains("database.sql"))
    }

    func testExportRefusalCancellationAndBytes() async throws {
        let (model, _, _) = try fixture()
        let file = model.stack.layout.backups.appending(path: "deleted-gone-\(UUID()).sql")
        var bytes = Data(repeating: 65, count: 2_000_000)
        bytes.append(Data("\n-- Dump completed\n".utf8))
        try writePrivateFile(bytes, to: file)
        model.openArchives()
        await waitFor { !model.busy }
        let entry = try XCTUnwrap(model.backup.archives.entries.first)
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(entry.sqlSize, ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file))
                XCTAssertEqual(entry.exactSQLSize, language == "ja" ? "\(bytes.count) バイト" : "\(bytes.count) bytes")
            }
        }
        let output = model.stack.home.deletingLastPathComponent().appending(path: "copy.sql")
        try writePrivateFile(Data([42]), to: output)
        model.exportArchive(entry, to: output)
        await waitFor { !model.busy }
        XCTAssertEqual(model.backup.archives.error, .exists)
        XCTAssertEqual(try Data(contentsOf: output), Data([42]))
        try fs.removeItem(at: output)
        model.exportArchive(entry, to: output)
        XCTAssertTrue(model.backup.archives.exporting)
        model.backup.cancellation.request()
        await waitFor { !model.busy }
        XCTAssertEqual(model.backup.archives.error, .cancelled)
        XCTAssertFalse(model.backup.needsAttention)
        XCTAssertTrue(entryIsMissing(output))
        model.exportArchive(entry, to: output)
        await waitFor { !model.busy }
        XCTAssertNil(model.backup.archives.error)
        XCTAssertEqual(model.backup.archives.bytes?.copied, UInt64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }
}

extension ResolutionPanelTests {
    func testRetiringSQLAfterRestartRequiresExplicitClose() async throws {
        let (first, _, _) = try fixture()
        let stack = first.stack
        let operation = UUID()
        let archive = UUID()
        let folder = stack.layout.backups.appending(path: ".retiring-\(archive)")
        try directory(folder, privateAccess: true)
        let sql = folder.appending(path: "database.sql")
        try writePrivateFile(Data("fixture".utf8), to: sql)
        func identity(_ url: URL) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(FolderIdentity(url)))
        }
        let hash = String(repeating: "a", count: 64)
        let fields: [String: Any] = [
            "formatVersion": 1, "operationID": operation.uuidString, "siteID": "demo", "choice": "deleteAndUseNew",
            "oldCreationID": old.uuidString, "newCreationID": new.uuidString, "oldSchema": "lw_demo", "newSchema": "lw_demo",
            "registrySHA256": hash, "rowSHA256": hash, "stateHash": hash, "connectionHash": hash,
            "localRoot": try identity(stack.home), "sharedRoot": try identity(stack.home.deletingLastPathComponent()),
            "head": ["id": "reviewed", "manifestSHA256": hash, "manifestSize": 1, "dumpSHA256": hash, "dumpSize": 1],
            "archiveID": archive.uuidString, "archiveFolder": try identity(folder),
            "phase": "removingCopy", "failedPhase": "removingCopy", "failure": "removeCopy",
            "oldDBPresent": false, "newDBRestored": true, "started": true,
        ]
        let journal = stack.layout.state.appending(path: ".site-resolution-\(operation).json")
        // Intermediate records knew the SQL hash but had no member inventory.
        for phase in ["archived", "detached", "restoring", "restored", "starting", "started", "removingCopy", "complete"] {
            var oldRecord = fields
            oldRecord["phase"] = phase
            oldRecord["oldDBPresent"] = phase == "archived"
            oldRecord["archiveSQLHash"] = hash
            let bytes = try JSONSerialization.data(withJSONObject: oldRecord)
            try writePrivateFile(bytes, to: journal)
            let item = try XCTUnwrap(stack.unresolvedResolutions().first)
            XCTAssertEqual(item.nextAction, .inspect, phase)
            XCTAssertEqual(item.inspectionReason, .missingArchiveMembers, phase)
            XCTAssertThrowsError(try stack.continueResolution(item, action: .keepCopyAndClose))
            XCTAssertEqual(try Data(contentsOf: journal), bytes)
            XCTAssertEqual(try Data(contentsOf: sql), Data("fixture".utf8))
        }
        try writePrivateFile(JSONSerialization.data(withJSONObject: fields), to: journal)
        let model = DashboardModel(stack: LocalStack(home: stack.home))
        await model.inspectResolutions()
        let record = try XCTUnwrap(model.resolutionRecords.first)
        XCTAssertEqual(record.archiveSQL?.path, sql.path)
        XCTAssertEqual(record.nextAction, .keepCopyAndClose)
        XCTAssertTrue(model.blocksSite("demo"))
        let held = try XCTUnwrap(stack.listLocalArchives().first)
        XCTAssertEqual(held.kind, .interruptedRemoval)
        XCTAssertEqual(held.protection, .referenced)
        XCTAssertNotNil(held.exportBlock)
        model.openRecord(record)
        model.closeBackup()
        XCTAssertFalse(entryIsMissing(journal))
        model.openRecord(record)
        model.confirmResolutionRecord()
        await waitFor { !model.busy }
        XCTAssertTrue(entryIsMissing(journal))
        XCTAssertFalse(entryIsMissing(sql))
        let retained = try XCTUnwrap(LocalStack(home: stack.home).listLocalArchives().first)
        XCTAssertEqual(retained.location.path, folder.path)
        XCTAssertEqual(retained.members.map(\.name), ["database.sql"])
        XCTAssertNotNil(retained.exportBlock)
        XCTAssertNotNil(retained.deletionBlock)
        XCTAssertTrue(model.resolutionRecords.isEmpty)
        guard case .outcome(let result) = model.backup.resolution else { return XCTFail() }
        XCTAssertNil(result.failure?.kind)
        XCTAssertTrue(result.closed)
        XCTAssertEqual(result.title, appText("resolution.closed"))
        XCTAssertFalse(result.removed)
    }

    func testResolutionClosedWithoutStartingUsesActualDatabaseResult() {
        for restored in [false, true] {
            let result = ResolutionResult(operationID: UUID(), siteID: "demo", archiveSQL: nil,
                                          newDBRestored: restored, started: false)
            let outcome = ResolutionOutcome(site: "demo", result: .success(result), choice: nil, action: .restoreAndStart)
            XCTAssertEqual(outcome.title, appText("resolution.closed"))
            XCTAssertEqual(outcome.oldDB, !restored)
            XCTAssertEqual(outcome.usable, appText(restored ? "resolution.restoredOnly" : "resolution.oldKept"))
        }
    }

    func testDeletionWarningOnlyForDatabasePlans() async throws {
        let (model, _, _) = try fixture()
        let stack = model.stack
        let root = stack.home.deletingLastPathComponent()
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48391, healthPort: 48392)
        try directory(settings.htdocs)
        try encode(settings, to: stack.layout.settings)
        let plain = Site(id: "plain", name: "Plain", path: "plain", kind: .staticSite, database: nil, creationId: old)
        let db = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3", creationId: new)
        try encode([plain, db], to: settings.sites)
        XCTAssertNil(try stack.siteDeletionPlan(id: plain.id).databaseImpact)
        XCTAssertEqual(try stack.siteDeletionPlan(id: db.id).databaseImpact?.shared, false)
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertTrue(appText("sitePanels.sameName").contains(mismatch.label))
            }
        }
    }
}
