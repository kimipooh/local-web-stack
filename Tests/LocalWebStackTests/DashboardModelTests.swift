import XCTest
@testable import LocalWebCore
@testable import LocalWebStack

final class DashboardModelTests: XCTestCase {
    @MainActor
    func testDatabaseObservationFailureDoesNotRestoreAnOldSetupRecord() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let preferences = stack.layout.config.appending(path: "db-admin.json")
        let marker = ["username": LocalStack.databaseAdminUsername, "configuredAt": 0] as [String: Any]
        try writePrivateFile(JSONSerialization.data(withJSONObject: ["results": [], "accounts": ["stack": marker]]), to: preferences)
        let fixture = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in
            throw LocalWebError("Observation failed")
        }, readDatabaseAdminStatus: { _, _ in fixture.read() })
        XCTAssertEqual(model.databaseAdminAccountState, .recorded)
        try removeIfPresent(preferences)
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertEqual(model.databaseAdminAccountState, .unconfigured)
        model.dashboardBecameActive()
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertNil(model.databaseAdminConnection)
        XCTAssertEqual(model.databaseAdminAccountState, .unverified)
    }

    @MainActor
    func testManualRefreshSupersedesAutomaticObservation() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let entered = expectation(description: "observer entered")
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "observer returned")
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            defer { finished.fulfill() }
            throw LocalWebError("obsolete observation")
        }, readDatabaseAdminStatus: { _, _ in throw LocalWebError("manual result") })
        model.dashboardBecameActive()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databaseAdminChecking)
        XCTAssertTrue(model.databasePanelChecking)
        model.refreshDatabaseAdmin()
        XCTAssertTrue(model.databasePanelChecking)
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertEqual(model.databaseAdminMessage, "manual result")
        release.signal()
        await fulfillment(of: [finished], timeout: 3)
        await Task.yield()
        XCTAssertEqual(model.databaseAdminMessage, "manual result")
    }

    @MainActor
    func testPeriodicDatabaseObservationRequiresChangedServiceState() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readStatus: { _ in observations.stackStatus() },
                                   readDatabaseObservation: { _, _ in observations.read() })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        for _ in 0..<5 {
            let previous = model.status?.services.first?.checkedAt
            model.checkStatus()
            await waitUntil { model.status?.services.first?.checkedAt != previous }
            XCTAssertEqual(observations.calls, 1)
        }

        let entered = expectation(description: "changed service state observed")
        let release = DispatchSemaphore(value: 0)
        observations.setRunning()
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.checkStatus()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databasePanelChecking)
        XCTAssertNil(model.databaseAdminStatus)
        release.signal()
        await waitUntil { model.databaseAdminStatus?.databaseRunning == true && !model.databaseAdminChecking }
        let previous = model.status?.services.first?.checkedAt
        model.checkStatus()
        await waitUntil { model.status?.services.first?.checkedAt != previous }
        XCTAssertEqual(observations.calls, 2)
    }

    @MainActor
    func testAutomaticDatabaseObservationPreservesDisplayAndActions() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in observations.read() })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        let label = model.databaseVerificationLabel
        let reasons = model.databaseActionReasons
        let account = model.databaseAdminConfigured
        func blocks() -> [String?] {
            [model.databaseStartBlock, model.databaseStopBlock, model.databaseAdminOpenBlock, model.databaseCloseBlock]
        }
        let before = blocks()
        XCTAssertNil(before[0])
        let entered = expectation(description: "foreground observation entered")
        let release = DispatchSemaphore(value: 0)
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.dashboardBecameActive()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databaseAdminChecking)
        XCTAssertFalse(model.databasePanelChecking)
        XCTAssertFalse(model.databaseAdminUnavailable)
        XCTAssertFalse(model.databaseAdminInteractionLocked)
        XCTAssertEqual(model.databaseVerificationLabel, label)
        XCTAssertEqual(model.databaseActionReasons, reasons)
        XCTAssertEqual(model.databaseAdminConfigured, account)
        XCTAssertEqual(blocks(), before)
        release.signal()
        await waitUntil { !model.databaseAdminChecking }
    }

    @MainActor
    func testDatabaseObservationChecksAfterActionAndRetriesBusyOnNextPoll() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let busyReturned = expectation(description: "busy observation entered")
        let model = DashboardModel(stack: stack, readStatus: { _ in observations.stackStatus() },
                                   readDatabaseObservation: { _, _ in
            let status = observations.read()
            if observations.calls == 3 {
                busyReturned.fulfill()
                throw DatabaseObservationBusy()
            }
            return status
        })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        let entered = expectation(description: "post-action observation entered")
        let release = DispatchSemaphore(value: 0)
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.start("missing")
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databasePanelChecking)
        XCTAssertTrue(model.databaseAdminUnavailable)
        release.signal()
        await waitUntil { !model.databaseAdminChecking && model.databaseAdminStatus != nil }

        model.dashboardBecameActive()
        await fulfillment(of: [busyReturned], timeout: 3)
        await waitUntil { model.databasePanelChecking }
        XCTAssertEqual(observations.calls, 3)

        model.checkStatus()
        await waitUntil { !model.databaseAdminChecking && model.databaseAdminStatus != nil }
        XCTAssertFalse(model.databasePanelChecking)
        XCTAssertEqual(observations.calls, 4)
    }

    @MainActor
    func testDashboardAndSiteOperationsLeaveDatabaseAdminIdle() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        var checks = 0
        var actions = 0
        let checking = model.$databaseAdminChecking.sink { if $0 { checks += 1 } }
        let working = model.$databaseAdminWorking.sink { if $0 { actions += 1 } }
        defer { checking.cancel(); working.cancel() }
        model.reloadPHP()
        await waitUntil { model.status != nil && !model.busy }
        model.selected = nil
        model.selected = "demo"
        model.checkStatus()
        XCTAssertFalse(model.databaseAdminConfigured == true)
        for action in [{ model.start("missing") }, { model.save("demo") }, { model.stop() },
                       { model.restore("demo", generation: UUID().uuidString.lowercased()) }] {
            action()
            await waitUntil { !model.busy }
        }
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(actions, 0)
        XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".db-admin.lock")))
    }

    // Use a private real listener and native PID record for ownership checks. The SQL
    // client remains a fixture so the tests can count queries and simulate grant errors.
    @MainActor
    func testDatabaseAdminMonitorInvalidatesCachedStackStatusWithoutAdminCommands() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let client = try stack.settings().client
        try directory(client.deletingLastPathComponent())
        try save("""
            #!/bin/sh
            case "$(cat)" in
                'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
                'SELECT JSON_VALUE('*) echo account-check >> "$HOME/admin-commands"; printf '*%040d\n' 0 ;;
                'SELECT 1;') echo 1 ;;
                '[client]'*) [ "$1" = '--defaults-file=/dev/fd/0' ] && echo 1 ;;
                *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let record = stack.layout.record("mariadb")
        let process = try startDashboardTestDatabase(stack)
        defer { _ = signalOwned(process, SIGTERM) }
        let service = ServiceRecord(process: process, transition: nil, error: nil,
                                    dataDirectory: try FolderIdentity(stack.layout.data))
        try encode(service, to: record)
        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { !model.busy && model.status != nil }
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.databaseRunning, true)
        XCTAssertEqual(model.databaseAdminState, .running)
        XCTAssertNotNil(model.databaseAdminLastChecked)
        let commands = stack.home.appending(path: "admin-commands")
        let checked = try Data(contentsOf: commands)
        try removeIfPresent(record)
        model.checkStatus()
        await waitUntil { model.status?.services.first(where: { $0.service == "mariadb" })?.state == .stopped }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertEqual(model.databaseAdminState, .stopped)
        XCTAssertNotNil(model.databaseAdminLastChecked)
        XCTAssertEqual(try Data(contentsOf: commands), checked)
        XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .unverified)
        try encode(service, to: record)
        model.checkStatus()
        await waitUntil { model.status?.services.first(where: { $0.service == "mariadb" })?.alive == true }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertNotEqual(model.databaseAdminState, .stopped)
        XCTAssertEqual(try Data(contentsOf: commands), checked)
        XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
    }

    @MainActor
    func testPasswordSubmissionClearsBothFieldsAndKeepsErrorsInline() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        var draft = DatabaseAdminPasswordDraft()
        let secret = randomSecret()
        draft.password = secret
        draft.confirmation = randomSecret()
        model.submitDatabaseAdminPassword(&draft)
        XCTAssertFalse(model.databaseAdminWorking)
        XCTAssertNotNil(draft.validationError)
        draft.confirmation = secret
        model.submitDatabaseAdminPassword(&draft)
        XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
        XCTAssertTrue(model.databaseAdminWorking)
        await waitUntil { !model.databaseAdminWorking && !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.reason, coreText("dbAdmin.start-site-first"))
        XCTAssertEqual(model.databaseAdminGuidance?.next, "")
        XCTAssertNil(model.alertText)
    }

    @MainActor
    func testFirstSetupChangeAndConnectionDetailsForRunningTarget() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        XCTAssertEqual(chmod(stack.layout.config.path, 0o700), 0)
        let client = try stack.settings().client
        try directory(client.deletingLastPathComponent())
        try save("""
            #!/bin/sh
            statement=$(cat)
            case "$statement" in
            'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
            'SELECT JSON_VALUE('*)
                if [ -f "$HOME/fail-account-query" ]; then exit 1; fi
                if [ -f "$HOME/account" ]; then cat "$HOME/account"; fi ;;
            'SHOW GRANTS FOR CURRENT_USER;') echo "GRANT ALL PRIVILEGES ON *.* TO bootstrap WITH GRANT OPTION" ;;
            'CREATE OR REPLACE USER '*) printf '%s' "$statement" | sed -n "s/.* USING '\\(\\*[A-F0-9]*\\)'.*/\\1/p" > "$HOME/account" ;;
            *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let process = try startDashboardTestDatabase(stack)
        defer { _ = signalOwned(process, SIGTERM) }
        let model = DashboardModel(stack: stack)
        XCTAssertEqual(model.databaseAdminConfigured, false)
        model.openDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.blocked, .unset)
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.next, appText("databaseAdmin.setup-guidance"))
        model.openDatabaseAdminSettings()
        XCTAssertEqual(model.panel, .databaseAdminSettings)
        for _ in 0..<2 {
            let secret = randomSecret()
            var draft = DatabaseAdminPasswordDraft(password: secret, confirmation: secret)
            model.submitDatabaseAdminPassword(&draft)
            XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
            await waitUntil { !model.databaseAdminUnavailable }
            XCTAssertEqual(model.databaseAdminConfigured, true)
            XCTAssertEqual(model.databaseAdminMessage, appText("databaseAdmin.password-saved"))
            let recorded = try String(contentsOf: stack.home.appending(path: "account"), encoding: .utf8)
            XCTAssertTrue(try recorded.trimmingCharacters(in: .newlines) == DatabaseAdminAccount.hash(secret))
        }
        model.showDatabaseAdminConnection()
        await waitUntil { !model.databaseAdminUnavailable }
        let connection = try XCTUnwrap(model.databaseAdminConnection)
        XCTAssertEqual(connection.username, DatabaseAdminAccount.username)
        XCTAssertEqual(connection.target.id, "stack")
        XCTAssertEqual(connection.socket, stack.layout.socket("mariadb"))
        XCTAssertTrue(connection.configured)
        XCTAssertTrue(try stack.databaseAdminDisplayPreferences().configured.contains("stack"))
        let displayModel = DashboardModel(stack: stack)
        var adminChecks = 0
        let observation = displayModel.$databaseAdminChecking.sink { if $0 { adminChecks += 1 } }
        defer { observation.cancel() }
        XCTAssertEqual(LocalStack.databaseAdminUsername, connection.username)
        XCTAssertNil(displayModel.databaseAdminConfigured)
        XCTAssertEqual(displayModel.databaseAdminAccountState, .recorded)
        XCTAssertEqual(displayModel.databaseAdminSelection, .stack)
        XCTAssertNil(displayModel.databaseAdminConfigured)
        XCTAssertNil(displayModel.databaseAdminStatus)
        XCTAssertNil(displayModel.databaseAdminConnection)
        XCTAssertFalse(displayModel.databaseAdminWorking)
        XCTAssertEqual(adminChecks, 0)

        XCTAssertEqual(model.databaseAdminSelection, .stack)
        XCTAssertEqual(model.databaseAdminConnection?.username, connection.username)
        XCTAssertEqual(model.databaseAdminConnection?.username, connection.username)

        // An account query failure must remove a previously confirmed account and
        // its connection details while retaining the local setup record.
        try save("", to: stack.home.appending(path: "fail-account-query"))
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminAccountState, .recorded)
        XCTAssertNil(model.databaseAdminConfigured)
        XCTAssertNil(model.databaseAdminConnection)

        // Refuse the socket administrator before any account change.
        try save("""
            #!/bin/sh
            case "$(cat)" in
            'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
            'SELECT JSON_VALUE('*) cat "$HOME/account" ;;
            *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let rejected = randomSecret()
        var draft = DatabaseAdminPasswordDraft(password: rejected, confirmation: rejected)
        model.submitDatabaseAdminPassword(&draft)
        await waitUntil { !model.databaseAdminUnavailable }
        let reason = Localization.text("dbAdmin.socket-admin-required", arguments: [])
        XCTAssertTrue(model.databaseAdminMessage?.contains(reason) == true)
        XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
        XCTAssertNil(model.alertText)
    }

    @MainActor
    func testDatabaseAdminGuidanceForBlockedStates() throws {
        func status(_ block: DatabaseAdminBlock?,
                    compatibility: DatabaseAdminCompatibility = .untested) -> DatabaseAdminStatus {
            .init(connection: .init(target: .init(id: "stack", name: "Demo"),
                                    socket: URL(fileURLWithPath: "/synthetic"), username: DatabaseAdminAccount.username,
                                    configured: true, instructions: ""),
                  databaseRunning: block != .databaseStopped,
                  phpMyAdminVersion: "5.2.3", phpMyAdminInstalled: block != .distributionMissing,
                  phpOptions: [DatabaseAdminPHP(series: "8.3", version: "8.3.1", fpm: URL(fileURLWithPath: "/fake"),
                                                compatibility: compatibility, reasons: [], lastResult: nil, lastError: nil)],
                  selectedPHP: "8.3", instanceTarget: nil, instanceRunning: false, instanceURL: nil,
                  blocked: block)
        }
        XCTAssertNil(DatabaseAdminPresentation.guidance(status: nil))
        let cases: [(DatabaseAdminBlock, String)] = [
            (.unset, appText("databaseAdmin.setup-guidance")),
            (.databaseStopped, appText("databaseAdmin.start-db-guidance")),
            (.accountUnavailable, DatabaseAdminBlock.accountUnavailable.nextAction),
            (.databaseUnresponsive, DatabaseAdminBlock.databaseUnresponsive.nextAction),
            (.distributionMissing, DatabaseAdminBlock.distributionMissing.nextAction),
            (.phpMissing, DatabaseAdminBlock.phpMissing.nextAction),
            (.incompatible, DatabaseAdminBlock.incompatible.nextAction),
            (.requirementsUnavailable, DatabaseAdminBlock.requirementsUnavailable.nextAction)
        ]
        for (block, next) in cases {
            let guidance = try XCTUnwrap(DatabaseAdminPresentation.guidance(status: status(block)))
            XCTAssertEqual(guidance.reason, block.reason)
            XCTAssertEqual(guidance.next, next)
        }
        let failed = try XCTUnwrap(DatabaseAdminPresentation.guidance(status: status(nil, compatibility: .startupError)))
        XCTAssertEqual(failed.reason, DatabaseAdminCompatibility.startupError.label)
        XCTAssertEqual(failed.next, appText("databaseAdmin.retry"))
        XCTAssertNil(DatabaseAdminPresentation.guidance(status: status(nil)))
    }

    @MainActor
    func testDatabaseAdminFailureAndProgressStayWithinItsPanel() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let settings = try stack.settings()
        let siteID = "static"
        try directory(settings.htdocs.appending(path: siteID))
        try encode([Site(id: siteID, name: "Static fixture", path: siteID, kind: .staticSite, database: nil)],
                   to: settings.sites)
        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { model.status != nil }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".db-admin.lock")))
        let site = try XCTUnwrap(model.selectedSite)
        let siteError = model.siteError(site)
        let canStart = model.canStart(site)
        XCTAssertTrue(canStart)

        model.openDatabaseAdmin()
        XCTAssertTrue(model.databaseAdminWorking)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.operation)
        XCTAssertEqual(model.canStart(site), canStart)
        await waitUntil { !model.databaseAdminWorking && !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.reason, coreText("dbAdmin.start-site-first"))
        XCTAssertEqual(model.siteError(site), siteError)
        XCTAssertEqual(model.canStart(site), canStart)
        XCTAssertNil(model.alertText)
        XCTAssertNil(model.message)
        XCTAssertNil(model.statusError)

        let previousCheck = model.apache?.checkedAt
        var adminChecks = 0
        let observation = model.$databaseAdminChecking.sink { if $0 { adminChecks += 1 } }
        defer { observation.cancel() }
        model.checkStatus()
        await waitUntil { model.apache?.checkedAt != previousCheck }
        XCTAssertEqual(adminChecks, 0)
    }

    @MainActor
    func testMAMPImportWarnsOncePerFailedAttempt() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root.appending(path: "local")))
        var warnings = 0
        let observation = model.$showsMAMPImportWarning.sink { if $0 { warnings += 1 } }
        defer { observation.cancel() }

        for attempt in 1...2 {
            model.importMAMPSite(folder: root.appending(path: "missing"), id: "demo", name: nil, php: nil)
            await waitUntil { !model.busy }
            XCTAssertEqual(warnings, attempt)
            XCTAssertTrue(model.showsMAMPImportWarning)
            XCTAssertNil(model.alertText)
            XCTAssertNil(model.mampImportResult)
            XCTAssertFalse(model.mampImportError?.contains("MySQLのバージョンを検出できませんでした。") == true)
            XCTAssertFalse(model.mampImportError?.contains("The MySQL server version could not be detected.") == true)
            model.showsMAMPImportWarning = false
            XCTAssertNotNil(model.mampImportError)
            XCTAssertEqual(warnings, attempt)
        }
    }

    @MainActor
    func testRestoreButtonAllowsVerifiedGenerationDespiteOtherHistoryIssues() {
        let stack = LocalStack(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let model = DashboardModel(stack: stack)
        var entry = GenerationSummary(id: "good", createdAt: Date(), host: "test", parent: nil)
        func info(pending: Bool) -> SiteGenerations {
            SiteGenerations(local: nil, unsaved: false, pending: pending, newer: false, branched: false,
                            issues: ["incomplete sibling"], blocked: nil, entries: [entry])
        }
        XCTAssertTrue(model.canRestore(entry, in: info(pending: false)))
        XCTAssertFalse(model.canRestore(entry, in: info(pending: true)))
        entry.pruned = true
        XCTAssertFalse(model.canRestore(entry, in: info(pending: false)))
    }

    @MainActor
    func testOpenSettingsLeavesExistingPresentationsIntact() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = DashboardModel(stack: LocalStack(home: root))
        var presentations: [DashboardModel.Panel?] = []
        let observation = model.$panel.sink { presentations.append($0) }
        defer { observation.cancel() }

        model.openSettings()
        model.openSettings()
        XCTAssertEqual(presentations, [nil, .settings])
        model.panel = nil

        for other in [DashboardModel.Panel.diagnostics, .createSite, .importMAMP] {
            model.panel = other
            model.openSettings()
            XCTAssertEqual(model.panel, other)
        }
        model.panel = nil
        model.showingHelp = true
        model.openSettings()
        XCTAssertNil(model.panel)
        XCTAssertTrue(model.showingHelp)
        model.showingHelp = false
        model.alertText = "An existing alert"
        model.openSettings()
        XCTAssertNil(model.panel)
        XCTAssertEqual(model.alertText, "An existing alert")
    }

    @MainActor
    func testOpenSettingsWhileBusy() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root))
        model.showConnection("missing")
        XCTAssertTrue(model.busy)
        model.openSettings()
        XCTAssertNil(model.panel)
        await waitUntil { !model.busy }
        model.alertText = nil
        model.openSettings()
        XCTAssertEqual(model.panel, .settings)
    }

    @MainActor
    func testCreateReviewDeleteAndLoadConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let shared = root.appending(path: "shared")
        let settings = Settings(sharedRoot: canonical(shared), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        let databaseSite = Site(id: "php", name: "PHP", path: "php", kind: .php, database: "lw_php", php: "8.3")
        try encode([databaseSite], to: settings.sites)
        let password = randomSecret()
        try encode(Accounts(admin: randomSecret(), monitor: randomSecret(), sites: ["php": password]), to: layout.account)
        try save("fixture", to: siteConfig("php", layout: layout))
        let model = DashboardModel(stack: stack)

        model.selectLaunchMethod(.apachePHP)
        model.createSite(id: "demo", name: "Demo", path: nil, kind: .staticSite, php: nil,
                         database: false, existingFolder: false, wordpress: nil)
        XCTAssertNotNil(model.operation)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.selected, "demo")
        XCTAssertEqual(model.launchMode, .site)
        XCTAssertEqual(model.message, "サイトを作成しました（demo）")

        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertNotNil(review.trashFolder)
        XCTAssertTrue(review.keepFolder.keeps.contains { $0.contains("demo") })
        // Exercise the original, explicitly unprotected path.
        XCTAssertTrue(model.deletion.enabled)
        model.changeDeletion { $0.enabled = false }
        await waitUntil { !model.busy }
        model.deleteSite(review, trashFolder: false)
        await waitUntil { !model.busy }
        XCTAssertNil(model.deleteReview)
        XCTAssertEqual(model.configuration?.sites.map(\.id), ["php"])
        XCTAssertEqual(model.message, "サイトを削除しました（demo）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: settings.htdocs.appending(path: "demo").path))

        model.showConnection("php")
        await waitUntil { !model.busy }
        let connection = try XCTUnwrap(model.connectionInfo?.connection)
        XCTAssertEqual(connection.user, "lw_php")
        XCTAssertTrue(connection.password == password)
        XCTAssertEqual(connection.host, "localhost:\(connection.socket)")
        model.showConnection("missing")
        await waitUntil { !model.busy }
        XCTAssertTrue(model.alertText?.contains("見つかりません") == true)
    }

    @MainActor
    func testWordPressDeletionReviewCanBeClosedAndExplainsUnavailableFolder() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data,
                       stack.layout.state, stack.layout.staging, stack.layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: stack.layout.settings)
        let site = Site(id: "demo", name: "Demo", path: "blog", kind: .wordpress, database: nil, php: "8.3")
        try encode([site], to: settings.sites)
        let folder = settings.htdocs.appending(path: site.path)
        let marker = folder.appending(path: "wp-config.php")
        try directory(folder)
        try save("fixture", to: marker)
        let model = DashboardModel(stack: stack)
        let registry = try Data(contentsOf: settings.sites)
        let identity = try FolderIdentity(folder)
        let stateBefore = try fs.contentsOfDirectory(atPath: stack.layout.state.path)

        model.reviewDeletion(site.id)
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertTrue(review.keepFolder.isWordPress)
        XCTAssertTrue(review.trashFolder?.removes.contains { $0.contains(folder.path) } == true)
        XCTAssertFalse(review.keepFolder.removes.contains { $0.contains(folder.path) })
        XCTAssertTrue(review.trashFolder?.keeps.isEmpty == true)
        XCTAssertFalse(review.keepFolder.keeps.isEmpty)
        model.deleteReview = nil // The confirmation panel's Close action.
        XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: stack.layout.state.path), stateBefore)
        XCTAssertEqual(try FolderIdentity(folder), identity)

        let elsewhere = root.appending(path: "elsewhere")
        try fs.moveItem(at: marker, to: elsewhere)
        for reason in ["WordPress のフォルダと確認できません", "フォルダが存在しません"] {
            model.reviewDeletion(site.id)
            await waitUntil { !model.busy }
            let review = try XCTUnwrap(model.deleteReview)
            XCTAssertTrue(review.keepFolder.isWordPress)
            XCTAssertNil(review.trashFolder)
            XCTAssertTrue(review.keepFolder.keeps.contains { $0.contains(reason) })
            model.deleteReview = nil
            if !entryIsMissing(folder) { try fs.moveItem(at: folder, to: root.appending(path: "retained")) }
        }
    }

    @MainActor
    func testCancelEnvironmentSwitchClearsPendingWarning() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        try directory(root)
        let current = root.appending(path: "local")
        let target = root.appending(path: "missing")
        let file = root.appending(path: "preferences.json")
        try encode(["active": current, "pending": target], to: file)
        let preferences = LocalEnvironmentPreferences(file: file, defaultHome: current)
        let environment = preferences.prepareForLaunch()
        let model = DashboardModel(stack: LocalStack(home: environment.current),
                                   environmentPreferences: preferences, environment: environment)
        XCTAssertNotNil(model.environmentWarning)
        XCTAssertNotNil(model.pendingEnvironment)

        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }

        XCTAssertNil(model.environmentWarning)
        XCTAssertNil(model.pendingEnvironment)
        XCTAssertNil(preferences.resolve().pending)
    }

    @MainActor
    func testEnvironmentErrorsAreInlineAndStaleCancellationRefreshesChoice() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: String(UUID().uuidString.prefix(8)))
        defer { try? removeIfPresent(root) }
        let current = root.appending(path: "a")
        let first = root.appending(path: "b")
        let latest = root.appending(path: "c")
        for folder in [current, first, latest] { try directory(folder) }
        let preferences = LocalEnvironmentPreferences(file: root.appending(path: "prefs.json"), defaultHome: current)
        let model = DashboardModel(stack: LocalStack(home: current), environmentPreferences: preferences,
                                   environment: preferences.resolve())

        model.scheduleEnvironment(current)
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.environmentError)
        XCTAssertNil(model.alertText)

        model.scheduleEnvironment(first)
        XCTAssertNil(model.environmentError)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.pendingEnvironment?.path, canonical(first).path)

        try preferences.schedule(latest, from: current)
        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.pendingEnvironment?.path, canonical(latest).path)
        XCTAssertEqual(model.environmentError, appText("environment.pending-changed"))
        XCTAssertNil(model.alertText)

        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }
        XCTAssertNil(model.environmentError)
        XCTAssertNil(model.pendingEnvironment)
    }

    @MainActor
    func testTopStopPublishesStoppedPendingDatabaseThenQuitDoesNotSaveAgain() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })

        model.stop()
        await waitUntil { !model.busy }
        XCTAssertNil(model.alertText)
        XCTAssertTrue(model.message?.contains(id) == true)
        XCTAssertTrue(model.message?.contains("同期の完了は未確認") == true)
        XCTAssertEqual(try store.state().generation, id)
        XCTAssertNil(try store.state().pending)
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              showSaveReport: { XCTFail("Unexpected second save: \($0)") },
                              choose: { XCTFail($0); return .cancel })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(try store.scan().heads, [id])
    }

    @MainActor
    func testQuitShowsPreparationBeforeWaitingForPendingOperation() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gate = Task.detached {
            try stack.locked {
                locked.signal()
                release.wait()
            }
        }
        XCTAssertEqual(locked.wait(timeout: .now() + 2), .success)
        let model = DashboardModel(stack: stack)
        model.stop()
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              waitForPreparationFrame: {
                XCTAssertEqual(model.quitState, .preparing)
                XCTAssertNotNil(model.operation)
                model.recordQuitPreparationFrame()
                release.signal()
            }, choose: { XCTFail($0); return .cancel })
            XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.preparing-to-quit"))
            model.requestQuit(completion: { _ in XCTFail("Duplicate quit attempted a second shutdown") },
                              choose: { _ in XCTFail("Duplicate quit showed an alert"); return .cancel })
        }
        try await gate.value
        XCTAssertTrue(allowed)
    }

    private func pendingQuitFixture(kind: SiteKind = .php) throws -> (URL, LocalStack, GenerationStore, String) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] ?? "/private/tmp")
            .appending(path: "dq-" + UUID().uuidString.prefix(8))
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        let site = Site(id: "demo", name: "Save Fixture", path: "demo", kind: kind, database: "lw_demo", php: "8.3",
                        creationId: UUID())
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs, store.folder] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        let id = UUID().uuidString.lowercased()
        try save("pending archive", to: store.staged(id))
        let digest = try fileDigest(store.staged(id))
        let pending = Generation(site: site.id, database: "lw_demo", id: id, parent: nil, sha256: digest.sha256,
                                 size: digest.size, createdAt: Date(), host: "Test", product: "MariaDB", version: "11.8",
                                 appVersion: LocalStack.version, complete: true, creationId: site.creationId)
        try store.write(GenerationState(pending: pending))
        return (root, stack, store, id)
    }

    @MainActor
    func testQuitDisplaysSavingBeforePublicationAndRetriesAfterFailure() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { model.configuration != nil && !model.busy }
        var displayed: [QuitState] = []
        var choices = 0
        let allowed = await withCheckedContinuation { continuation in
            XCTAssertEqual(chmod(store.folder.path, 0o500), 0)
            model.requestQuit(completion: { continuation.resume(returning: $0) }, displayProgress: {
                displayed.append(model.quitState)
                if model.quitState == .preparing {
                    XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.preparing-database-save"))
                }
                if model.quitState == .saving {
                    XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.saving-site-before-quit", "Save Fixture"))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: store.archive(id).path))
                }
            }, choose: { _ in
                choices += 1
                XCTAssertEqual(model.quitState, .failed)
                XCTAssertNil(model.quitProgressLabel)
                XCTAssertEqual(chmod(store.folder.path, 0o700), 0)
                return choices == 1 ? .retry : .cancel
            })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(displayed, [.preparing, .saving, .preparing, .saving, .stopping])
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(try store.scan().heads, [id])
    }

    @MainActor
    func testPendingArchiveAlreadyMovedShowsVerifiedSaveRetry() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        for (name, output) in [("bin/php", "8.3.0"), ("sbin/php-fpm", "PHP 8.3.0 (fpm-fcgi)")] {
            let file = store.settings.formula("php@8.3").appending(path: name)
            try directory(file.deletingLastPathComponent())
            try save("#!/bin/sh\nprintf '%s' '\(output)'\n", to: file)
            try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        try directory(store.settings.htdocs.appending(path: "demo"))
        let state = try store.state()
        let pending = try XCTUnwrap(state.pending)
        let manifest = store.folder.appending(path: "\(id).json")
        // The SQL move succeeds, but the metadata move meets a directory.
        XCTAssertThrowsError(try store.publish(pending, state: state) { try directory(manifest) })
        try fs.removeItem(at: manifest)
        XCTAssertFalse(entryIsMissing(store.archive(id)))
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        let row = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertEqual(row.startBlocker, .pendingDump)
        XCTAssertEqual(row.secondaryBlockers, [.missingManifest])
        XCTAssertEqual(StartPresentation(row)?.retryPending, true)
        XCTAssertFalse(model.canStart(row))
        let bytes = try Data(contentsOf: store.archive(id))
        try save("unrelated", to: store.archive(id))
        XCTAssertEqual(try stack.dashboard()?.sites.first?.generations?.canRetryPending, false)
        try bytes.write(to: store.archive(id))
        // Simulate a crash between the two renames, before defer could clean up.
        let temp = store.folder.appending(path: ".\(id)-\(UUID()).upload.manifest")
        try encode(pending, to: temp)
        XCTAssertEqual(try stack.dashboard()?.sites.first?.generations?.canRetryPending, false)
        XCTAssertThrowsError(try store.publish(pending, state: state))
        try fs.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: temp.path)
        // Core can also resume from the verified shared file alone.
        try fs.removeItem(at: store.staged(id))
        var legacy = PublishedSites()
        legacy.setSaveError(.text("retry"), for: row.id)
        legacy.errorKinds = nil
        legacy.setError(.text("keep"), for: "peer")
        try encode(legacy, to: stack.publicationFile)
        model.reloadSites()
        await waitUntil { !model.busy }
        XCTAssertEqual(StartPresentation(try XCTUnwrap(model.configuration?.sites.first))?.retryPending, true)
        XCTAssertNil(try stack.publicationState().saveFailed(row.id))
        model.saveSnapshot(row.id)
        await waitUntil { !model.busy }
        XCTAssertNil(model.alertText)
        XCTAssertNil(try store.state().pending)
        XCTAssertEqual(try store.verified(id).id, id)
        XCTAssertFalse(entryIsMissing(temp))
        let status = try await stack.status()
        XCTAssertNil(status.sites.first?.error)
        XCTAssertNil(try stack.publicationState().recordedError(for: row.id))
        XCTAssertEqual(try stack.publicationState().statusText("peer"), "keep")
    }

    @MainActor
    func testRecheckUsesCurrentHtaccessAndKeepsPastRecord() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
        let file = settings.htdocs.appending(path: "demo/.htaccess")
        try save("php_value memory_limit 8M\n", to: file)
        var active = PublishedSites()
        active.recordHtaccess(Publication([site], settings: settings, available: []), checked: [site])
        try encode(active, to: stack.publicationFile)
        let bytes = try Data(contentsOf: stack.publicationFile)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.configuration?.sites.first?.startBlocker, .serviceUnavailable)
        try save("# fixed\n", to: file)
        model.reloadSites()
        await waitUntil { !model.busy }
        let current = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertNil(current.startBlocker)
        XCTAssertTrue(model.canStart(current))
        let status = try await stack.status(detectedPHP: [])
        XCTAssertNotNil(status.sites.first?.error)
        XCTAssertEqual(try stack.dashboard()?.sites.first?.startBlocker, .serviceUnavailable)
        await waitUntil { model.status != nil }
        XCTAssertNil(model.siteError(current))
        XCTAssertEqual(try Data(contentsOf: stack.publicationFile), bytes)
    }

    @MainActor
    func testStartShowsSameHtaccessProblemAgainAfterRecheck() async throws {
        guard let brew = Discovery.brewPrefix() else { throw XCTSkip("Homebrew Apache required") }
        let (root, stack, original) = try backupFixture()
        defer { _ = try? stack.stop(); try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: brew,
                                sitePort: original.sitePort, healthPort: original.healthPort)
        try encode(settings, to: stack.layout.settings)
        let file = settings.htdocs.appending(path: "demo/.htaccess")
        let directive = "php_value memory_limit 8M\n"
        try save(directive, to: file)
        try stack.start(site: "demo")
        let first = try XCTUnwrap(stack.publicationState().htaccessProblems?["demo"])
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy && model.status?.sites.first?.error == first.message.display }
        XCTAssertEqual(model.configuration?.sites.first?.startBlocker, .serviceUnavailable)

        try save("# fixed\n", to: file)
        model.recheckGenerations()
        await waitUntil { !model.busy && model.status?.sites.first?.error == nil }
        let cleared = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertTrue(model.canStart(cleared))
        XCTAssertNil(model.siteError(cleared))
        try save(directive, to: file)
        model.start(cleared.id)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let rejected = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertFalse(model.isPublished(rejected))
        XCTAssertEqual(rejected.startBlocker, .serviceUnavailable)
        XCTAssertFalse(model.canStart(rejected))
        await waitUntil { model.siteError(rejected) == first.message.display }
        XCTAssertEqual(try stack.publicationState().htaccessProblems?["demo"]?.message, first.message)
    }

    @MainActor
    func testRegularStartRechecksDisplayedHeadAndReportsProtectedRecovery() async throws {
        guard let brew = Discovery.brewPrefix(),
              let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Homebrew PHP and MariaDB are required") }
        // Short root keeps the MariaDB Unix socket path within the OS limit.
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] ?? "/private/tmp")
            .appending(path: "lw-" + UUID().uuidString.prefix(8))
        let stack = LocalStack(home: root.appending(path: "local"))
        defer { try? stack.stop(); try? removeIfPresent(root) }
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        let ports = (UInt16(48400)...UInt16(48430)).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
        try stack.setPorts(site: XCTUnwrap(ports.first), health: XCTUnwrap(ports.dropFirst().first))
        try stack.createSite(id: "demo", kind: .php, php: php, database: true)
        try stack.createSite(id: "other", kind: .staticSite, php: nil, database: false)
        let settings = try stack.settings()
        let site = try XCTUnwrap(stack.readSites(settings).first { $0.id == "demo" })
        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
        try stack.start(site: site.id)
        _ = try stack.save(site: site.id)
        let old = try XCTUnwrap(store.state().generation)
        try stack.start(site: site.id)
        let database = Database(settings: settings, layout: stack.layout)
        _ = try database.serverValue("CREATE TABLE lw_demo.marker (v int)")
        _ = try database.serverValue("INSERT INTO lw_demo.marker VALUES (2)")
        _ = try stack.save(site: site.id)
        let latest = try store.verified(XCTUnwrap(store.state().generation))
        try stack.start(site: site.id)
        _ = try database.serverValue("UPDATE lw_demo.marker SET v = 3")
        try stack.stop()
        try store.write(GenerationState(generation: old, unsaved: true))
        try stack.start(site: "other")
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })
        func waitForAction() async {
            let deadline = ContinuousClock.now + .seconds(90)
            while model.busy && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(model.busy)
        }
        model.reloadPHP()
        await waitForAction()
        let displayed = try XCTUnwrap(model.configuration?.sites.first { $0.id == site.id })
        XCTAssertEqual(displayed.startBlocker, .unsaved)
        XCTAssertTrue(model.canStart(displayed))
        XCTAssertNotNil(model.startExplanation(displayed))
        let original = try stack.inode(stack.layout.data)
        let originalState = try Data(contentsOf: store.stateFile)
        let incoming = store.archive("incoming")
        try save("still syncing", to: incoming)
        model.start(site.id)
        await waitForAction()
        XCTAssertNotNil(model.alertText)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(try stack.inode(stack.layout.data), original)
        XCTAssertTrue(model.canStart(try XCTUnwrap(model.configuration?.sites.first { $0.id == "other" })))
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        try removeIfPresent(incoming)
        let invalidID = UUID().uuidString.lowercased()
        let sql = stack.layout.staging.appending(path: "invalid.sql")
        try save("THIS IS INVALID SQL;\n-- Dump completed\n", to: sql)
        XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-c", sql.path], outputFile: store.archive(invalidID)).ok)
        let digest = try fileDigest(store.archive(invalidID))
        let invalid = Generation(site: site.id, database: latest.database, id: invalidID, parent: latest.id,
                                 sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "Test",
                                 product: latest.product, version: latest.version, appVersion: latest.appVersion,
                                 complete: true, collation: latest.collation, creationId: site.creationId)
        let manifest = store.folder.appending(path: "\(invalidID).json")
        try encode(invalid, to: manifest)
        model.alertText = nil
        model.recheckGenerations()
        await waitForAction()
        model.start(site.id)
        await waitForAction()
        XCTAssertTrue(model.alertText?.contains("SQL") == true)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(try stack.inode(stack.layout.data), original)
        XCTAssertEqual(try database.serverValue("SELECT v FROM lw_demo.marker"), "3")
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        try removeIfPresent(manifest)
        try removeIfPresent(store.archive(invalidID))
        model.alertText = nil
        model.recheckGenerations()
        await waitForAction()
        model.start(site.id)
        await waitForAction()
        XCTAssertNil(model.alertText)
        XCTAssertEqual(try database.serverValue("SELECT v FROM lw_demo.marker"), "2")
        XCTAssertEqual(try store.state().generation, latest.id)
        XCTAssertEqual(try stack.publicationState().sites, [site.id, "other"])
        let backup = try XCTUnwrap(stack.retentionOverview().sites.first { $0.id == site.id }?.protectedBackups.first)
        XCTAssertEqual(try stack.inode(stack.layout.backups.appending(path: backup)), original)
        for detail in [latest.id, AppLocalization.date(latest.createdAt), latest.host, backup] {
            XCTAssertTrue(model.message?.contains(detail) == true)
        }
        let branch = UUID().uuidString.lowercased()
        try fs.copyItem(at: store.archive(latest.id), to: store.archive(branch))
        var fork = try configurationObject(at: store.folder.appending(path: "\(latest.id).json"))
        fork["id"] = branch
        try JSONSerialization.data(withJSONObject: fork).write(to: store.folder.appending(path: "\(branch).json"))
        model.selected = site.id
        model.recheckGenerations()
        await waitForAction()
        let branched = try XCTUnwrap(model.selectedSite)
        XCTAssertEqual(branched.startBlocker, .multipleHeads)
        XCTAssertTrue(model.canStart(branched))
        XCTAssertNotNil(model.startExplanation(branched))
        model.start(site.id)
        XCTAssertEqual(model.branchDialog?.startAfterAdoption, true)
        XCTAssertEqual(Set(model.branchDialog?.candidates.map(\.id) ?? []), [latest.id, branch])
        let dialog = try XCTUnwrap(model.branchDialog)
        model.chooseBranchCandidate(branch, in: dialog.id)
        // A foreign generation arriving during confirmation does not affect
        // the fingerprint. Adoption can finish, but both start gates must stop.
        let foreign = UUID().uuidString.lowercased()
        fork["id"] = foreign
        fork["creationId"] = UUID().uuidString
        let foreignManifest = store.folder.appending(path: "\(foreign).json")
        try fs.copyItem(at: store.archive(latest.id), to: store.archive(foreign))
        try JSONSerialization.data(withJSONObject: fork).write(to: foreignManifest)
        model.adoptBranch(dialog.id)
        await waitForAction()
        XCTAssertEqual(model.selectedAdoptedBranch?.id, branch)
        XCTAssertEqual(model.selectedSite?.startBlocker, .foreignGeneration)
        XCTAssertEqual(model.selectedBranchError, appText("dashboardView.branch-start-unavailable"))
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        XCTAssertThrowsError(try stack.startReviewedBranchForDashboard(site: site.id, generation: branch,
                                                                       fingerprint: dialog.fingerprint))
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        try fs.removeItem(at: foreignManifest)
        try fs.removeItem(at: store.archive(foreign))
        try stack.startReviewedBranchForDashboard(site: site.id, generation: branch, fingerprint: dialog.fingerprint)
        XCTAssertEqual(try stack.publicationState().sites, [site.id, "other"])
    }

    @MainActor
    func testQuitCancelsWhenSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.cancel, expectedState: .idle)
    }

    @MainActor
    func testQuitRetriesAfterSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.retry, expectedState: .finished)
    }

    @MainActor
    func testQuitCanDiscardAfterSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.discard, expectedState: .finished)
    }

    @MainActor
    func testQuitWithoutSaveCandidatesDoesNotShowSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: root.appending(path: "brew"), sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        try encode([Site](), to: settings.sites)
        let model = DashboardModel(stack: stack)
        var displayed: [QuitState] = []
        let allowed = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              displayProgress: {
                                  displayed.append(model.quitState)
                                  if model.quitState == .preparing {
                                      XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.preparing-to-quit"))
                                  }
                              },
                              choose: { _ in XCTFail("Quit should succeed"); return .cancel })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(displayed, [.preparing, .stopping])
        XCTAssertNil(model.quitProgressLabel)
    }

    @MainActor
    private func checkQuitAfterSaveFailure(_ choice: DashboardModel.QuitChoice,
                                           expectedState: QuitState) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: root.appending(path: "brew"), sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        let invalidRegistry = "invalid site registry"
        try save(invalidRegistry, to: settings.sites)
        let model = DashboardModel(stack: stack)
        var choices = 0

        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { _ in
                choices += 1
                XCTAssertEqual(model.quitState, .failed)
                guard choices == 1 else {
                    XCTFail("The shutdown attempt failed again")
                    return .cancel
                }
                if choice == .retry {
                    do {
                        try encode([Site](), to: settings.sites)
                    } catch {
                        XCTFail("Could not repair the test registry: \(error)")
                        return .cancel
                    }
                }
                return choice
            })
            XCTAssertEqual(model.quitState, .preparing)
            model.requestQuit(completion: { _ in XCTFail("A quit request is already pending") },
                              choose: { _ in XCTFail("Duplicate quit must not show an alert"); return .cancel })
        }
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(allowed, expectedState == .finished)
        XCTAssertEqual(model.quitState, expectedState)
        XCTAssertNil(model.operation)
        if choice != .retry {
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), invalidRegistry)
        }
    }

    @MainActor
    func testStoppedServicesKeepStartAvailableWhileStatusCheckTimesOut() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "local")
        let shared = root.appending(path: "shared")
        for folder in ["config", "run", "logs", "mariadb", "state", "dumps-staging", "backups"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: shared.appending(path: "htdocs/demo"), withIntermediateDirectories: true)
        let sitePort: UInt16 = 48080
        let healthPort: UInt16 = 48079
        try encode(Settings(sharedRoot: shared, brewPrefix: root.appending(path: "brew"),
                            sitePort: sitePort, healthPort: healthPort), to: home.appending(path: "config/local.json"))
        try encode([Site(id: "demo", name: "Demo", path: "demo", kind: .staticSite, database: nil, php: nil)],
                   to: shared.appending(path: "sites.json"))
        let stack = LocalStack(home: home)
        let site = try XCTUnwrap(stack.dashboard()?.sites.first)
        let stopped = try await stack.status(checkPages: true)
        XCTAssertEqual(stopped.services.map(\.state), [.stopped, .stopped])

        let model = DashboardModel(stack: stack)
        model.checkStatus()
        await waitUntil { model.status != nil }
        XCTAssertTrue(model.canStart(site))

        let gate = StatusReadGate()
        let delayed = DashboardModel(stack: stack, statusTimeout: .milliseconds(150)) { _ in
            await gate.suspend()
            return stopped
        }
        delayed.checkStatus()
        XCTAssertNil(delayed.operation)
        XCTAssertTrue(delayed.canStart(site))
        await waitUntil { delayed.statusError != nil }
        XCTAssertEqual(delayed.statusError, "サービスの状態確認がタイムアウトしました")
        XCTAssertNil(delayed.status)
        XCTAssertTrue(delayed.canStart(site))
        await gate.release()
    }

    func testProgressTracksIndependentStartsFailureAndStopsAcrossPHPSeries() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root)
        try directory(stack.layout.run)
        let child = try XCTUnwrap(identity(ProcessInfo.processInfo.processIdentifier))
        let pool = "php-fpm-8.3"
        let other = "php-fpm-8.4"
        let baseline = ["apache", "mariadb", pool, "php-fpm-8.2"].map {
            ServiceStatus(service: $0, state: .stopped, alive: false, responding: false, pid: nil,
                          checkedAt: Date(), error: nil)
        }
        func write(_ name: String, _ state: ServiceState) throws {
            let record = ServiceRecord(process: state == .failed ? nil : child, transition: state,
                                       error: state == .failed ? "port busy" : nil)
            try encode(record, to: stack.layout.record(name))
        }
        func tiles(_ previous: [ServiceStatus] = []) -> [String: DashboardServiceGroups.Tile] {
            let statuses = previous.isEmpty ? baseline : previous
            let progress = stack.serviceProgress(previous: statuses, tracked: [other])
            let groups = DashboardServiceGroups(statuses: statuses, progress: progress, statusFailed: false,
                                                versions: [:], phpVersions: [:], expectedPHP: [])
            return Dictionary(uniqueKeysWithValues: (groups.web + groups.database + groups.php).map { ($0.id, $0) })
        }

        try stack.locked {
            try write("mariadb", .starting)
            XCTAssertEqual(tiles()["apache"]?.state, ServiceState.stopped.label)
            XCTAssertTrue(tiles()["mariadb"]?.inProgress == true)
            try stack.ready("mariadb")
            try write(pool, .starting)
            XCTAssertEqual(tiles()["mariadb"]?.running, true)
            XCTAssertEqual(tiles()[pool]?.state, ServiceState.starting.label)
            try stack.ready(pool)
            try write(other, .starting)
            let running = ["mariadb", pool].map {
                ServiceStatus(service: $0, state: .running, alive: true, responding: true, pid: child.pid,
                              checkedAt: Date(), error: nil)
            }
            let adding = tiles(running)
            XCTAssertEqual(adding[pool]?.running, true)
            XCTAssertEqual(adding[other]?.state, ServiceState.starting.label)
            XCTAssertEqual(adding["mariadb"]?.inProgress, false)
            try stack.ready(other)
            try write("apache", .failed)
            let failed = tiles()
            XCTAssertEqual(failed["apache"]?.state, ServiceState.failed.label)
            XCTAssertEqual(failed["apache"]?.error, "port busy")
            XCTAssertEqual(failed["php-fpm-8.2"]?.state, ServiceState.stopped.label)
            XCTAssertEqual(failed.values.filter(\.running).count, 3)
            try write(pool, .stopping)
            XCTAssertEqual(tiles(running)[pool]?.state, ServiceState.stopping.label)
            XCTAssertEqual(tiles(running)[pool]?.inProgress, true)
            try removeIfPresent(stack.layout.record(pool))
            try write("mariadb", .stopping)
            let stopping = tiles(running)
            XCTAssertEqual(stopping[pool]?.state, ServiceState.stopped.label)
            XCTAssertEqual(stopping["mariadb"]?.state, ServiceState.stopping.label)
            XCTAssertEqual(stopping[other]?.running, true)
        }
        XCTAssertEqual(tiles()["apache"]?.error, "port busy")
    }

    @MainActor
    func testStopLabelsFollowPublicationAndStatusRefreshRegardlessOfPicker() async throws {
        let (root, stack, store, _) = try pendingQuitFixture(kind: .wordpress)
        defer { try? removeIfPresent(root) }
        let plain = Site(id: "plain", name: "Static", path: "plain", kind: .staticSite, database: nil)
        let php = Site(id: "php", name: "PHP", path: "php", kind: .php, database: nil, php: "8.3")
        try encode([store.site, plain, php], to: store.settings.sites)
        try store.write(GenerationState())
        let model = DashboardModel(stack: stack, readStatus: { stack in
            let active = try stack.publicationState()
            let running = active.currentMode != .site || !active.sites.isEmpty
            let apache = ServiceStatus(service: "apache", state: running ? .running : .stopped,
                                       alive: running, responding: running, pid: nil, checkedAt: Date(), error: nil)
            return StackStatus(services: [apache], sites: [], mode: active.currentMode, php: active.php)
        })
        model.reloadSites()
        await waitUntil { model.status != nil }
        XCTAssertEqual(model.regularStopLabel, "停止")
        let sites = try XCTUnwrap(model.configuration?.sites)
        XCTAssertEqual(sites.map { model.stopLabel(for: $0) }, ["停止してDBを保存", "停止", "停止"])

        func refresh(_ active: PublishedSites, expected: String, line: UInt = #line) async throws {
            try encode(active, to: stack.publicationFile)
            let previous = model.apache?.checkedAt
            model.checkStatus()
            await waitUntil { model.apache?.checkedAt != previous }
            XCTAssertEqual(model.regularStopLabel, expected, line: line)
        }
        try await refresh(PublishedSites(mode: .apache), expected: "停止")
        try await refresh(PublishedSites(mode: .apachePHP, php: "8.3"), expected: "停止")
        try await refresh(PublishedSites(sites: [plain.id]), expected: "停止")
        try await refresh(PublishedSites(sites: [php.id]), expected: "停止")
        try await refresh(PublishedSites(sites: [store.site.id]), expected: "停止してDBを保存")
        model.selectLaunchMethod(.apache)
        XCTAssertEqual(model.regularStopLabel, "停止してDBを保存")
        try await refresh(PublishedSites(sites: [store.site.id, plain.id]), expected: "停止してDBを保存")
        try await refresh(PublishedSites(sites: [plain.id]), expected: "停止")
    }

    @MainActor
    func testHtdocsStopIncludesStoppedDatabaseSaveCandidates() async throws {
        let (root, stack, store, _) = try pendingQuitFixture(kind: .wordpress)
        defer { try? removeIfPresent(root) }
        var active = PublishedSites(mode: .apache)
        try encode(active, to: stack.publicationFile)
        let model = DashboardModel(stack: stack, readStatus: { _ in
            let apache = ServiceStatus(service: "apache", state: .running, alive: true, responding: true,
                                       pid: nil, checkedAt: Date(), error: nil)
            return StackStatus(services: [apache], sites: [], mode: .apache, php: nil)
        })
        func check(_ expected: String, line: UInt = #line) async {
            model.reloadSites()
            await waitUntil { !model.busy }
            XCTAssertEqual(model.regularStopLabel, expected, line: line)
        }
        await check("停止してDBを保存") // Pending publication
        try store.write(GenerationState(unsaved: true))
        await check("停止してDBを保存")
        try store.write(GenerationState())
        await check("停止")
        XCTAssertTrue(stack.stopSavesDatabase(retrying: [store.site.id]))
        active.setSaveError(.text("fixture"), for: store.site.id)
        try encode(active, to: stack.publicationFile)
        await check("停止してDBを保存")
        try encode(PublishedSites(mode: .apache), to: stack.publicationFile)
        try save("unreadable", to: store.stateFile)
        XCTAssertTrue(stack.stopSavesDatabase(retrying: []))
    }

    @MainActor
    func testIndependentMariaDBOnlyCountsRegisteredWritableDatabases() async throws {
        let (root, stack, store, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        try store.write(GenerationState())
        let fixture = DatabaseObservationFixture()
        fixture.setRunning()
        let model = DashboardModel(stack: stack, readStatus: { _ in fixture.stackStatus() })
        model.reloadSites()
        await waitUntil { model.status != nil }
        XCTAssertEqual(model.regularStopLabel, "停止")
        XCTAssertEqual(model.stopLabel(for: try XCTUnwrap(model.configuration?.sites.first)), "停止してDBを保存")
        let creation = try XCTUnwrap(store.site.creationId)
        try stack.trackWritableDatabases(["lw_demo": store.site.id + ":" + creation.uuidString])
        model.checkStatus()
        await waitUntil { model.regularStopLabel == "停止してDBを保存" }
    }

    @MainActor
    func testHtdocsUsesConfiguredRootAndActualServingMode() async throws {
        let (root, stack, store, _) = try pendingQuitFixture()
        let settings = store.settings
        defer { try? removeIfPresent(root) }
        for mode in StackMode.allCases {
            for running in [false, true] {
                let model = DashboardModel(stack: stack, readStatus: { _ in
                    let apache = ServiceStatus(service: "apache", state: running ? .running : .stopped,
                                               alive: running, responding: running, pid: nil, checkedAt: Date(), error: nil)
                    return StackStatus(services: [apache], sites: [], mode: mode, php: nil)
                })
                model.requestedMode = .apache
                model.reloadSites()
                await waitUntil { model.status != nil }
                XCTAssertEqual(model.configuration?.documentRoot.path, settings.htdocs.path)
                XCTAssertEqual(model.configuration?.accessURL.absoluteString, "http://localhost:\(settings.sitePort)/")
                XCTAssertEqual(model.canOpenHtdocs, running && mode != .site)
            }
        }
    }

    @MainActor
    func testHtdocsGuidesPublishedSiteToManualSaveAndAttemptsStartWhenStopped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "missing-brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        let site = Site(id: "demo", name: "DB デモ", path: "demo", kind: .wordpress, database: "lw_demo", php: "8.3")
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        try store.write(GenerationState(unsaved: true))
        let originalState = try Data(contentsOf: store.stateFile)
        let model = DashboardModel(stack: stack)
        let apache = Process()
        apache.executableURL = URL(fileURLWithPath: "/bin/sleep")
        apache.arguments = ["30"]
        try apache.run()
        defer { if apache.isRunning { apache.terminate(); apache.waitUntilExit() } }
        let process = try XCTUnwrap(identity(apache.processIdentifier))
        try encode(ServiceRecord(process: process, transition: nil, error: nil), to: layout.record("apache"))
        try save(#"{"sites":["demo"],"errors":{}}"#, to: layout.run.appending(path: "publication.json"))

        model.startHtdocs(php: nil)
        await waitUntil { model.alertText != nil && !model.busy }
        let guide = try XCTUnwrap(model.alertText)
        XCTAssertTrue(guide.contains("公開中"))
        XCTAssertTrue(guide.contains(site.name))
        XCTAssertTrue(guide.contains("「停止」"))
        XCTAssertTrue(guide.contains("「停止してDBを保存」"))
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(owned(readRecord("apache", layout)), process)
        XCTAssertEqual(model.configuration?.sites.map(\.id), [site.id])

        XCTAssertThrowsError(try stack.stop())
        XCTAssertTrue(apache.isRunning)
        apache.terminate()
        apache.waitUntilExit()
        try stack.stop()
        model.alertText = nil
        model.startHtdocs(php: nil)
        await waitUntil { model.alertText != nil && !model.busy }
        // With no httpd binary, the startup attempt reaches validation and stops before publication.
        let validationError = try XCTUnwrap(model.alertText)
        XCTAssertTrue(validationError.contains("config/apache.conf"))
        XCTAssertTrue(validationError.contains("httpd -t"))
        XCTAssertNil(readRecord("apache", layout))
        XCTAssertEqual(model.configuration?.sites.map(\.id), [site.id])
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "状態の更新を待機中にタイムアウト", file: file, line: line)
    }
}

private final class DatabaseObservationFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var readCount = 0
    private var running = false
    private var nextRead: (@Sendable () -> Void)?

    var calls: Int { lock.withLock { readCount } }

    func setRunning() { lock.withLock { running = true } }


    func onNextRead(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { nextRead = action }
    }

    func stackStatus() -> StackStatus {
        let running = lock.withLock { running }
        let service = ServiceStatus(service: "mariadb", state: running ? .running : .stopped,
                                    alive: running, responding: running, pid: nil, checkedAt: Date(), error: nil)
        return StackStatus(services: [service], sites: [], mode: .site, php: nil)
    }

    func read(target: DatabaseAdminTargetIdentity = .stack) -> DatabaseAdminStatus {
        let (running, action) = lock.withLock {
            readCount += 1
            let action = nextRead
            nextRead = nil
            return (running, action)
        }
        action?()
        let connection = DatabaseAdminConnection(target: .init(id: target.id, name: target.id),
                                                 socket: URL(fileURLWithPath: "/unused"), username: "fixture",
                                                 configured: running, instructions: "")
        let permissions = DatabaseServicePermissions(state: running ? .running : .stopped, reason: nil, users: [],
                                                      connectionBlock: nil, startBlock: running ? "Already running" : nil,
                                                      stopBlock: nil)
        return DatabaseAdminStatus(connection: connection, databaseRunning: running, phpMyAdminVersion: nil,
                                   phpMyAdminInstalled: false, phpOptions: [], selectedPHP: nil, instanceTarget: nil,
                                   instanceRunning: false, instanceURL: nil, permissions: permissions,
                                   phpMyAdminBlock: "PHP unavailable", closePHPMyAdminBlock: "Web stopped",
                                   blocked: running ? nil : .databaseStopped)
    }
}

private actor StatusReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func suspend() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

extension DashboardModelTests {
    @MainActor
    func testSnapshotRetriesPendingWithoutChangingPublicationAndBlocksDoubleSave() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        let site = Site(id: "demo", name: "DB デモ", path: "demo", kind: .wordpress, database: "lw_demo", php: "8.3")
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups, settings.htdocs, store.folder] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        let publication = layout.run.appending(path: "publication.json")
        try encode(PublishedSites(sites: [site.id]), to: publication)
        let originalPublication = try Data(contentsOf: publication)
        let apache = Process()
        apache.executableURL = URL(fileURLWithPath: "/bin/sleep")
        apache.arguments = ["30"]
        try apache.run()
        defer { if apache.isRunning { apache.terminate(); apache.waitUntilExit() } }
        let process = try XCTUnwrap(identity(apache.processIdentifier))
        try encode(ServiceRecord(process: process, transition: nil, error: nil), to: layout.record("apache"))

        let previous = UUID().uuidString.lowercased()
        let next = UUID().uuidString.lowercased()
        let previousArchive = store.archive(previous)
        try Data("previous".utf8).write(to: previousArchive)
        let original = try fileDigest(previousArchive)
        func generation(_ id: String, parent: String? = nil, archive: (size: UInt64, sha256: String)) -> Generation {
            Generation(site: site.id, database: "lw_demo", id: id, parent: parent, sha256: archive.sha256,
                       size: archive.size, createdAt: Date(), host: "Test", product: "MariaDB", version: "11.8",
                       appVersion: LocalStack.version, complete: true)
        }
        try encode(generation(previous, archive: original), to: store.folder.appending(path: "\(previous).json"))
        let staged = store.staged(next)
        let data = Data("next".utf8)
        try data.write(to: staged)
        let pending = generation(next, parent: previous, archive: try fileDigest(staged))
        try removeIfPresent(staged)
        let originalState = GenerationState(generation: previous, unsaved: true,
                                            pending: pending, pendingWhilePublished: true)
        try store.write(originalState)
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })

        model.saveSnapshot(site.id)
        await waitUntil { !model.busy }
        XCTAssertTrue(model.failedSaves.contains(site.id))
        XCTAssertNotNil(model.alertText)
        XCTAssertEqual(try store.state().generation, previous)
        XCTAssertEqual(try fileDigest(previousArchive).sha256, original.sha256)

        model.alertText = nil
        // Resume an interrupted publish in which the archive arrived before its manifest.
        try data.write(to: store.archive(next))
        model.saveSnapshot(site.id)
        XCTAssertTrue(model.busy)
        model.saveSnapshot("invalid-second-save")
        await waitUntil { !model.busy }
        XCTAssertNil(model.alertText)
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try store.state().generation, next)
        XCTAssertTrue(try store.state().unsaved)
        XCTAssertNil(try store.state().pending)
        XCTAssertEqual(try Data(contentsOf: publication), originalPublication)
        XCTAssertEqual(owned(readRecord("apache", layout)), process)
        let refreshed = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertTrue(refreshed.published)
        XCTAssertEqual(refreshed.generations?.local, next)
        XCTAssertEqual(model.generationLabels(refreshed), ["未保存"])
        XCTAssertEqual(refreshed.startBlocker, .serviceUnavailable)
        XCTAssertEqual(StartPresentation(refreshed)?.label, StartBlocker.serviceUnavailable.label)
        XCTAssertFalse(model.canStart(refreshed))

        let other = UUID().uuidString.lowercased()
        try data.write(to: store.archive(other))
        try encode(generation(other, parent: next, archive: try fileDigest(store.archive(other))),
                   to: store.folder.appending(path: "\(other).json"))
        XCTAssertThrowsError(try stack.saveKeepingServices(site: site.id)) {
            XCTAssertTrue($0.localizedDescription.contains("新しい世代"))
        }
        XCTAssertEqual(try store.state().generation, next)
        XCTAssertEqual(try store.verified(other).id, other)

        let lock = try FileHandle(forUpdating: layout.root.appending(path: ".lock"))
        defer { try? lock.close() }
        XCTAssertEqual(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try stack.saveKeepingServices(site: site.id)) {
            XCTAssertTrue($0.localizedDescription.contains("別の操作"))
        }
    }
}

func startDashboardTestDatabase(_ stack: LocalStack) throws -> ProcessIdentity {
    guard let prefix = Discovery.brewPrefix() else { throw XCTSkip("MariaDB required") }
    let settings = try stack.settings()
    let real = Settings(sharedRoot: settings.sharedRoot, brewPrefix: prefix, sitePort: settings.sitePort,
                        healthPort: settings.healthPort)
    let executable = real.maria.appending(path: "bin/mariadbd")
    guard fs.isExecutableFile(atPath: executable.path) else { throw XCTSkip("MariaDB required") }
    let fixture = settings.maria.appending(path: "bin/mariadbd")
    try directory(fixture.deletingLastPathComponent())
    try fs.createSymbolicLink(at: fixture, withDestinationURL: executable)
    var started: [String] = []
    do {
        try stack.startDatabase(Database(settings: real, layout: stack.layout), started: &started)
        return try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
    } catch {
        if !started.isEmpty { try stack.stop("mariadb") }
        throw error
    }
}

extension DashboardModelTests {
    private func backupFixture(empty: Bool = false) throws -> (URL, LocalStack, Settings) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] ?? "/private/tmp")
            .appending(path: "gb-" + UUID().uuidString.prefix(8))
        let stack = LocalStack(home: root.appending(path: "local"))
        let ports = (UInt16(48400)...UInt16(48430)).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: try XCTUnwrap(ports.first), healthPort: try XCTUnwrap(ports.dropFirst().first))
        let layout = stack.layout
        for url in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                    layout.backups, settings.htdocs, settings.dumps] {
            try directory(url, privateAccess: true)
        }
        try encode(settings, to: layout.settings)
        try encode([Site](), to: settings.sites)
        try SharedConfiguration.initialize(in: settings)
        if !empty { try stack.createSite(id: "demo", kind: .staticSite) }
        return (root, stack, settings)
    }

    @MainActor
    func testBackupZeroSitesAndExplicitVaultCreation() async throws {
        let (root, stack, _) = try backupFixture(empty: true)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.canOpenBackup)
        model.openBackup(.file)
        XCTAssertEqual(model.panel, .backup)
        XCTAssertEqual(model.backup.entry, .file)
        model.closeBackup()
        model.openBackup(.vault(nil))
        await waitUntil { !model.busy }
        let folder = try XCTUnwrap(model.backup.folder)
        XCTAssertTrue(entryIsMissing(folder))
        model.requestBackup(.perform(.createVault))
        XCTAssertNotNil(model.backup.prompt)
        XCTAssertTrue(entryIsMissing(folder))
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backup.marker)
        XCTAssertTrue(model.backup.rows.isEmpty)
        XCTAssertNil(model.backup.failure)
    }

    @MainActor
    func testBackupImportConflictsStalePlanAndExactSelection() async throws {
        let (root, stack, _) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let file = root.appending(path: "日本語 100%")
        _ = try stack.performBackup(.createVault)
        _ = try stack.performBackup(.create(stack.reviewBackupSite("demo"), output: file))
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.file)
        model.requestBackup(.perform(.verifyFile(file)))
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.importing.target.id, "demo")
        XCTAssertTrue(model.backup.importing.requiresTrust)
        model.planBackupImport()
        XCTAssertFalse(model.busy)
        model.backup.importing.trusted = true
        model.planBackupImport()
        await waitUntil { !model.busy }
        guard case .blocked(let issues) = model.backup.importing.decision else { return XCTFail() }
        XCTAssertTrue(issues.contains(.reservedID))
        model.confirmBackupImport()
        XCTAssertFalse(model.busy)
        model.backup.importing.target = .init(id: "copy", path: "copy")
        model.planBackupImport()
        await waitUntil { !model.busy }
        let ready = try XCTUnwrap(model.backup.importing.ready)
        let old = model.backup.importing.revision
        model.backup.importing.target.path = "second"
        XCTAssertNil(model.backup.importing.ready)
        model.backup.importing.target.path = "copy"
        model.backup.importing.accept(.ready(ready), revision: old)
        XCTAssertNil(model.backup.importing.ready)
        model.planBackupImport()
        await waitUntil { !model.busy }
        model.confirmBackupImport()
        model.confirmBackupImport()
        await waitUntil { !model.busy }
        let created = try XCTUnwrap(model.backup.created)
        XCTAssertEqual(model.selected, "copy")
        XCTAssertEqual(model.selectedSite?.backupReview?.creationId, created.creationId)
        XCTAssertEqual(model.selectedSite?.published, false)
        XCTAssertEqual(model.configuration?.sites.count, 2)
        let other = BackupCreatedSite(id: created.id, creationId: UUID(), url: created.url, notices: [])
        model.requestBackup(.reselect(other))
        await waitUntil { !model.busy }
        XCTAssertTrue(model.backup.selectionFailed)
        XCTAssertNil(model.selected)
    }

    @MainActor
    func testBackupExclusionRefreshesRunningPeersWhilePanelIsOpen() async throws {
        let (root, stack, original) = try backupFixture()
        defer { _ = try? stack.stop(); try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: original.sharedRoot, brewPrefix: try XCTUnwrap(Discovery.brewPrefix()),
                                sitePort: original.sitePort, healthPort: original.healthPort)
        try encode(settings, to: stack.layout.settings)
        try stack.createSite(id: "peer", kind: .staticSite)
        _ = try stack.performBackup(.createVault)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy && model.apache?.state == .stopped }
        model.openBackup(.vault("demo"))
        await waitUntil { !model.busy }
        let target = try XCTUnwrap(model.backupSite?.backupReview)
        try stack.start()
        var sites = try SiteRegistry(settings).sites
        let index = try XCTUnwrap(sites.firstIndex { $0.id == "peer" })
        sites[index].creationId = UUID()
        try encode(sites, to: settings.sites)
        model.requestBackup(.perform(.create(target)))
        let deadline = ContinuousClock.now + .seconds(15)
        while model.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.panel, .backup)
        XCTAssertTrue(model.backup.failure?.safeDetail.contains("peer") == true)
        XCTAssertEqual(model.apache?.state, .running)
        let rows = try XCTUnwrap(model.configuration?.sites)
        XCTAssertEqual(rows.filter { model.isPublished($0) }.map(\.id), ["demo"])
    }

    @MainActor
    func testBackupBusyDoesNotWaitForDashboardOrAcceptSecondOperation() async throws {
        let (root, stack, _) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        let revision = model.configurationRevision
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gate = Task.detached {
            try stack.locked {
                locked.signal()
                _ = release.wait(timeout: .now() + 6)
            }
        }
        XCTAssertEqual(locked.wait(timeout: .now() + 2), .success)
        model.openBackup(.vault("demo"))
        let first = try XCTUnwrap(model.backup.operationID)
        model.requestBackup(.perform(.createVault))
        model.selectSite(nil)
        model.selectLaunchMethod(.apache)
        model.closeBackup()
        XCTAssertEqual(model.selected, "demo")
        XCTAssertEqual(model.launchMode, .site)
        XCTAssertEqual(model.panel, .backup)
        XCTAssertEqual(model.backup.operationID, first)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.failure?.kind, .busy)
        XCTAssertEqual(model.configurationRevision, revision)
        release.signal()
        try await gate.value
        model.requestBackup(.destination(nil))
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backup.folder)
    }

    @MainActor
    func testBackupExportOnlyFailureWaitsForWorkerRepliesOnceAndRetriesReceipt() async throws {
        let (root, original, _) = try backupFixture()
        defer { try? removeIfPresent(root) }
        var stack = original
        let output = root.appending(path: "collision.lws")
        let gate = DispatchSemaphore(value: 0)
        stack.backupCheckpoint = { phase in
            if phase == "before-export" {
                _ = gate.wait(timeout: .now() + 5)
                try? Data([42]).write(to: output)
            }
        }
        _ = try stack.performBackup(.createVault)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.vault("demo"))
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.backupSite?.backupReview)
        model.requestBackup(.perform(.create(review, output: output)))
        var replies: [Bool] = []
        model.requestQuit(completion: { replies.append($0) }, waitForPreparationFrame: {
            XCTAssertTrue(model.backupRunning)
            XCTAssertTrue(replies.isEmpty)
            gate.signal()
        }, choose: { _ in XCTFail(); return .cancel })
        model.requestQuit(completion: { _ in XCTFail("Duplicate reply") }, choose: { _ in .cancel })
        await waitUntil { !replies.isEmpty }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(model.quitState, .idle)
        XCTAssertEqual(model.panel, .backup)
        let receipt = try XCTUnwrap(model.backup.retryExport)
        XCTAssertEqual(model.backup.row?.receipt, receipt)
        XCTAssertEqual(try Data(contentsOf: output), Data([42]))
        let retry = root.appending(path: "other")
        model.requestBackup(.perform(.export(receipt, output: retry)))
        await waitUntil { !model.busy }
        XCTAssertEqual(try Data(contentsOf: retry), try Data(contentsOf: receipt.archive))
        XCTAssertEqual(model.backup.rows.count, 1)
        XCTAssertFalse(model.backup.needsAttention)
    }

    @MainActor
    func testBackupUnresolvedJournalBlocksActionsAndRequiresSecondExplicitQuit() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let journal = stack.layout.state.appending(path: ".full-restore-")
        try writePrivateFile(Data("{}".utf8), to: journal)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.recoveries.first?.notPossible, .invalidJournal)
        XCTAssertTrue(model.recoveries.first?.actions.isEmpty == true)
        XCTAssertTrue(model.databaseAdminInteractionLocked)
        model.start("demo")
        model.reviewDeletion("demo")
        model.openBackup(.duplicate("demo"))
        model.setPorts(site: settings.healthPort, health: settings.sitePort)
        XCTAssertNil(model.panel)
        XCTAssertFalse(model.busy)
        var replies: [Bool] = []
        var confirmations = 0
        for count in 1...2 {
            model.requestQuit(completion: { replies.append($0) }, confirmKeepingBackup: {
                confirmations += 1
                return true
            }, choose: { _ in XCTFail(); return .cancel })
            await waitUntil { replies.count == count }
            XCTAssertEqual(confirmations, count - 1)
        }
        XCTAssertEqual(replies, [false, true])
        XCTAssertFalse(entryIsMissing(journal))
    }

    @MainActor
    func testBackupDuplicateReplansSameTemporarySnapshotAndSelectsCopy() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let file = settings.htdocs.appending(path: "demo/data")
        try save("snapshot", to: file)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        let original = try XCTUnwrap(model.selectedSite?.backupReview?.creationId)
        model.openBackup(.duplicate("demo"))
        await waitUntil { !model.busy }
        model.planBackupImport()
        await waitUntil { !model.busy }
        let vault = try XCTUnwrap(model.backup.importing.session?.temporaryVault)
        try save("later", to: file)
        model.backup.importing.target = .init(id: "new", path: "new")
        XCTAssertNil(model.backup.importing.ready)
        model.planBackupImport()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.importing.session?.temporaryVault, vault)
        model.confirmBackupImport()
        await waitUntil { !model.busy }
        XCTAssertNil(model.backup.failure)
        XCTAssertTrue(entryIsMissing(vault))
        XCTAssertEqual(model.selected, "new")
        XCTAssertNotEqual(model.selectedSite?.backupReview?.creationId, original)
        XCTAssertEqual(model.selectedSite?.published, false)
        XCTAssertEqual(try String(contentsOf: settings.htdocs.appending(path: "new/data"), encoding: .utf8), "snapshot")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "later")
    }

    @MainActor
    func testBackupQuitRetiresPendingDuplicateWithoutCreatingSite() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.duplicate("demo"))
        await waitUntil { !model.busy }
        model.planBackupImport()
        await waitUntil { !model.busy }
        let vault = try XCTUnwrap(model.backup.importing.session?.temporaryVault)
        XCTAssertNotNil(model.backup.importing.ready)
        var replies: [Bool] = []
        model.requestQuit(completion: { replies.append($0) }, choose: { _ in XCTFail(); return .cancel })
        await waitUntil { !replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertTrue(entryIsMissing(vault))
        XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo"])
    }
}

extension DashboardModelTests {
    @MainActor
    func testBackupRestoreRequiresSyncAndSelectsFrozenBeforeGeneration() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let file = settings.htdocs.appending(path: "demo/test")
        try save("before", to: file)
        _ = try stack.performBackup(.createVault)
        let review = try stack.reviewBackupSite("demo")
        _ = try stack.performBackup(.create(review))
        try save("after", to: file)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.vault("demo"))
        await waitUntil { !model.busy }
        let candidate = try XCTUnwrap(model.backup.row)
        XCTAssertTrue(model.canRestoreBackup(candidate))
        model.requestBackup(.perform(.restore(review, candidate.receipt, confirmSharedFiles: true)))
        model.confirmBackupPrompt()
        XCTAssertFalse(model.busy)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "after")
        model.backup.synchronized = true
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertNil(model.backup.failure)
        let before = try XCTUnwrap(model.backup.row)
        XCTAssertEqual(before.purpose, "pre-restore")
        XCTAssertEqual(before.freeze, .frozen(before.receipt.generation))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before")
        model.requestBackup(.perform(.change(before.receipt, .unfreeze, representative: before.receipt.generation)))
        _ = try stack.performBackup(.change(candidate.receipt, .freeze))
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.failure?.kind, .freezeChanged)
        XCTAssertNil(model.backup.prompt)
        XCTAssertEqual(model.backup.row?.freeze, .frozen(candidate.receipt.generation))
        model.requestBackup(.perform(.change(before.receipt, .unfreeze, representative: candidate.receipt.generation)))
        XCTAssertNotNil(model.backup.prompt)
        XCTAssertFalse(model.backup.synchronized)
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.rows.map(\.freeze), [.unfrozen, .unfrozen])
    }

    @MainActor
    func testBackupRecoveryFinishesUnchangedUsingOnlyReviewedChoice() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let review = try stack.reviewBackupSite("demo")
        _ = try stack.performBackup(.createVault)
        guard case .captured(let receipt, _, _) = try stack.performBackup(.create(review)) else { return XCTFail() }
        let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false, mode: .openExisting)
        try stack.beginBackupRestore(review.site, settings: settings, vault: vault, id: receipt.generation, recovery: nil)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.selected = nil
        XCTAssertTrue(model.recoveryBlocked)
        model.openBackup(.recovery)
        await waitUntil { !model.busy }
        let record = try XCTUnwrap(model.recoveries.first)
        XCTAssertEqual(record.actions, [.resume, .finishUnchanged])
        XCTAssertEqual(record.review?.target, review)
        XCTAssertEqual(record.review?.target.location.path, canonical(settings.htdocs.appending(path: "demo")).path)
        let request = BackupRequest.recover(try XCTUnwrap(record.review), .rollback, confirmSharedFiles: true)
        model.requestBackup(.perform(request))
        XCTAssertEqual(model.backup.prompt?.requiresSync, true)
        model.backup.synchronized = true
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertFalse(model.recoveryBlocked)
        XCTAssertTrue(model.backup.result.contains(appText("backup.unchanged")))
        XCTAssertFalse(model.backup.result.contains(appText("backup.restored")))
        model.requestBackup(.perform(request))
        XCTAssertNil(model.backup.prompt)
    }

    @MainActor
    func testBackupSharedApprovalScopedToOneOperationAndVault() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let shared = settings.sharedRoot.appending(path: "vault")
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.vault("demo"))
        await waitUntil { !model.busy }
        model.requestBackup(.destination(shared))
        await waitUntil { !model.busy }
        XCTAssertTrue(model.backup.shared)
        XCTAssertTrue(entryIsMissing(shared))
        model.requestBackup(.perform(.createVault))
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backup.marker)
        model.requestBackup(.perform(.list()))
        XCTAssertNotNil(model.backup.prompt)
        XCTAssertFalse(model.busy)
        model.closeBackup()
        model.requestBackup(.destination(nil))
        await waitUntil { !model.busy }
        XCTAssertFalse(model.backup.shared)
        XCTAssertNil(model.backup.marker)
    }
}

extension DashboardModelTests {
    @MainActor
    func testBackupFailedReverseDoesNotAnnounceRollback() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let first = try stack.reviewBackupSite("demo")
        _ = try stack.performBackup(.createVault)
        guard case .captured(let receipt, _, _) = try stack.performBackup(.create(first)) else { return XCTFail() }
        try stack.setPorts(site: 48441, health: 48442)
        let current = try stack.settings()
        let review = try stack.reviewBackupSite("demo")
        guard case .listed(_, let rows) = try stack.performBackup(.list()) else { return XCTFail() }
        XCTAssertEqual(rows.first?.originalURL, "http://localhost:\(settings.sitePort)/demo/")
        XCTAssertEqual(review.currentURL, "http://localhost:48441/demo/")
        XCTAssertThrowsError(try stack.performBackup(.restore(first, receipt, confirmSharedFiles: true)))
        let vault = try BackupVault(stack: stack, settings: current, location: nil, allowShared: false, mode: .openExisting)
        try stack.beginBackupRestore(review.site, settings: current, vault: vault, id: receipt.generation, recovery: nil)
        _ = try stack.restoreFullBackup(review.site, settings: current, vault: vault, recovery: nil, db: nil)
        var journal = try decode(BackupRestoreJournal.self, from: stack.backupJournal("demo"))
        let checked = try XCTUnwrap(stack.fullRestoreRecoveries().first?.review)
        XCTAssertEqual(BackupJob.perform(.recover(checked, .resume, confirmSharedFiles: true)).confirmation,
                       appText("backup.finishChecked"))
        // Exercise a failed reverse switch before verification, when rollback is still available.
        journal.phase = "switching-files"
        try writePrivateFile(backupJSON(journal), to: stack.backupJournal("demo"))
        try directory(stack.layout.staging.appending(path: "restore-full-" + journal.workID.uuidString), privateAccess: true)
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.recovery)
        await waitUntil { !model.busy }
        let pending = try XCTUnwrap(model.recoveries.first?.review)
        model.requestBackup(.perform(.recover(pending, .rollback, confirmSharedFiles: true)))
        model.backup.synchronized = true
        model.confirmBackupPrompt()
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backup.failure)
        XCTAssertFalse(model.backup.result.contains(appText("backup.rolledBack")))
        XCTAssertTrue(model.backup.result.contains(appText("backup.checkState")))
        XCTAssertEqual(model.recoveries.first?.actions, [.continueRollback])
    }
}

extension DashboardModelTests {
    @MainActor
    func testRunningSiteNeedsExplicitStopBeforeDeletion() async throws {
        guard let brew = Discovery.brewPrefix() else { throw XCTSkip("Homebrew Apache required") }
        let (root, stack, previous) = try backupFixture()
        defer { _ = try? stack.stop(); try? removeIfPresent(root) }
        try encode(Settings(sharedRoot: previous.sharedRoot, brewPrefix: brew,
                            sitePort: previous.sitePort, healthPort: previous.healthPort), to: stack.layout.settings)
        try stack.start(site: "demo")
        let model = DashboardModel(stack: stack)
        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let running = try XCTUnwrap(model.deleteReview)
        XCTAssertTrue(model.deletion.requiresStop)
        XCTAssertEqual(running.keepFolder.blocked, coreText("siteLifecycle.site-published-stop-it-before-deleting"))
        XCTAssertEqual(running.keepFolder.conditions?.published, true)
        XCTAssertFalse(DeletionDraft(enabled: false).permits(running.keepFolder))
        model.deleteSite(running, trashFolder: false)
        XCTAssertFalse(model.busy)
        XCTAssertNotNil(try stack.siteDeletionPlan(id: "demo").blocked)
        model.stopForDeletion()
        let deadline = ContinuousClock.now + .seconds(30)
        while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.busy)
        let stopped = try XCTUnwrap(model.deleteReview?.keepFolder)
        XCTAssertEqual(stopped.conditions?.published, false)
        XCTAssertNil(stopped.blocked)
        XCTAssertTrue(DeletionDraft(enabled: false).permits(stopped))
        XCTAssertNotNil(model.deletion.reviewed)
        XCTAssertEqual(try SiteRegistry(previous).sites.map(\.id), ["demo"])
    }

    @MainActor
    func testClearedRestoreNameIsRejectedByCore() async throws {
        let (root, stack, _) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let checked = try stack.reviewPreDelete(stack.siteDeletionPlan(id: "demo"))
        let model = DashboardModel(stack: stack)
        model.deletion.result = try stack.deleteSiteWithBackup(checked)
        model.closeDeletion(restore: true)
        model.deletionDidClose()
        await waitUntil { !model.busy }
        XCTAssertFalse(model.backup.importing.name.isEmpty)
        model.backup.importing.name = ""
        XCTAssertEqual(model.backup.importing.target.name, "")
        model.planBackupImport()
        await waitUntil { !model.busy }
        guard case .blocked(let issues) = model.backup.importing.decision else { return XCTFail() }
        XCTAssertEqual(issues.filter { $0.field == .name }, [.invalidName])
        XCTAssertNil(model.backup.importing.ready)
    }

    @MainActor
    func testRestoreFromCustomLocalAndSharedVaultsRequiresTrust() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        for shared in [false, true] {
            let location = (shared ? settings.sharedRoot : root).appending(path: "vault")
            let selection = BackupVaultSelection(location: location, allowShared: shared)
            _ = try stack.performBackup(.createVault, vault: selection)
            _ = try stack.performBackup(.create(stack.reviewBackupSite("demo")), vault: selection)
            guard case .listed(let vault, let rows) = try stack.performBackup(.list(), vault: selection)
            else { return XCTFail() }
            let model = DashboardModel(stack: stack)
            model.panel = .backup
            model.backup.list(vault, rows: rows)
            XCTAssertEqual(vault.shared, shared)
            model.restoreAsNew(try XCTUnwrap(rows.first?.receipt))
            if shared { model.confirmBackupPrompt() }
            await waitUntil { !model.busy }
            XCTAssertNotNil(model.backup.importing.file)
            XCTAssertTrue(model.backup.importing.requiresTrust)
            model.planBackupImport()
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.backup.prompt)
            XCTAssertNil(model.backup.importing.decision)
            model.backup.importing.trusted = true
            model.planBackupImport()
            if shared { model.confirmBackupPrompt() }
            await waitUntil { !model.busy }
            XCTAssertNotNil(model.backup.importing.ready)
            model.backup.importing.trusted = false
            XCTAssertNil(model.backup.importing.ready)
        }
    }

    @MainActor
    func testProtectedDeletionAndImportFromEmptyDashboard() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        XCTAssertTrue(model.deletion.enabled)
        XCTAssertTrue(try XCTUnwrap(model.deletion.reviewed).registrationOnly)
        model.changeDeletion { $0.trash = true }
        XCTAssertNil(model.deletion.reviewed)
        await waitUntil { !model.busy }
        XCTAssertFalse(try XCTUnwrap(model.deletion.reviewed).registrationOnly)
        let output = root.appending(path: "safe.lws")
        model.changeDeletion { $0.trash = false; $0.output = output }
        await waitUntil { !model.busy }
        model.deleteSite(try XCTUnwrap(model.deleteReview), trashFolder: false)
        await waitUntil { !model.busy }
        let result = try XCTUnwrap(model.deletion.result)
        XCTAssertEqual(result.output, output)
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: result.backup.location))
        XCTAssertEqual(model.configuration?.sites.count, 0)
        model.closeDeletion(restore: true)
        model.deletionDidClose()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.importing.target.id, "demo-old")
        XCTAssertFalse(model.backup.importing.requiresTrust)
        XCTAssertFalse(model.backup.importing.trusted)
        model.backup.importing.target.path = "demo"
        model.planBackupImport()
        await waitUntil { !model.busy }
        guard case .blocked(let issues) = model.backup.importing.decision else { return XCTFail() }
        XCTAssertTrue(issues.contains(.destination))
        model.backup.importing.target.path = "demo-old"
        model.planBackupImport()
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backup.importing.ready)
        model.backup.importing.target.name = "Recovered"
        XCTAssertNil(model.backup.importing.ready)
        model.planBackupImport()
        await waitUntil { !model.busy }
        model.confirmBackupImport()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.selected, "demo-old")
        XCTAssertEqual(try SiteRegistry(settings).sites.first?.name, "Recovered")
        XCTAssertNotEqual(model.backup.created?.creationId, result.backup.receipt.creationId)
        model.closeBackup()
        model.openBackup(.vault(nil))
        await waitUntil { !model.busy }
        let row = try XCTUnwrap(model.backup.row)
        XCTAssertEqual(row.purpose, "pre-delete")
        XCTAssertEqual(row.pinned, true)
        XCTAssertNotNil(row.name)
        let vault = try BackupVault(stack: stack, settings: settings, location: row.receipt.vault.folder,
                                    allowShared: false, mode: .openExisting)
        let run = BackupRun(.init())
        run.published(try vault.requireSupported(row.receipt.generation), in: vault)
        run.committed.output = output
        var draft = DeletionDraft()
        draft.failed(PreDeleteFailure(PreDeleteFailure.Cause.changed, run: run))
        XCTAssertEqual(draft.retained, row.receipt)
        XCTAssertEqual(draft.written, output)
        XCTAssertTrue(draft.enabled)
        XCTAssertFalse(draft.permits(try stack.siteDeletionPlan(id: "demo-old")))
    }

    #if DEBUG
    @MainActor
    func testReopenOrdinaryDeletionReviewFromInterruption() async throws {
        let (root, stack, _) = try backupFixture()
        defer { try? removeIfPresent(root) }
        XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: true) { _ in throw POSIXError(.EIO) })
        XCTAssertEqual(try stack.deletionRecords().first?.mayReviewAgain, true)
        let model = DashboardModel(stack: LocalStack(home: stack.home))
        await model.inspectRecoveries()
        _ = await model.refreshConfiguration()
        model.reviewResume("demo")
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.resumeReview)
        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        XCTAssertNil(model.resumeReview)
        XCTAssertFalse(model.deletion.enabled)
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertTrue(model.deletion.permits(review.keepFolder))
        XCTAssertEqual(try stack.interruptedDeletions(), ["demo"])
    }

    @MainActor
    func testInterruptedDeletionReviewWithSecondaryBlocker() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        try store.write(GenerationState(generation: id))
        var stopping = stack
        stopping.deletionCheckpoint = { if $0 == "after-generations" { throw DeletionInterruption() } }
        XCTAssertThrowsError(try stopping.deleteSite(id: "demo")) { XCTAssertTrue($0 is DeletionInterruption) }
        let model = DashboardModel(stack: stack)
        await model.inspectRecoveries()
        _ = await model.refreshConfiguration()
        let row = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertEqual(row.startBlocker, .interruptedDeletion)
        XCTAssertFalse(row.secondaryBlockers.isEmpty)
        XCTAssertFalse(model.canManageSite(row.id))
        XCTAssertTrue(model.canReviewDeletion(row.id))
        model.reviewResume(row.id)
        await waitUntil { !model.busy }
        let plan = try XCTUnwrap(model.resumeReview)
        model.discardDeletionRecord(plan)
        await waitUntil { !model.busy }
        XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
    }

    @MainActor
    func testReviewDiscardFromDashboardWithoutUsableRegistration() async throws {
        for row in ["[", #"[{"id":"demo","kind":"other","path":"demo","database":null}]"#] {
            let (root, stack, settings) = try backupFixture()
            defer { try? removeIfPresent(root) }
            var stopping = stack
            stopping.deletionCheckpoint = { if $0 == "before-registration" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try stopping.deleteSite(id: "demo"))
            try save(row, to: settings.sites)
            let model = DashboardModel(stack: stack)
            await model.inspectRecoveries()
            let refreshed = await model.refreshConfiguration()
            XCTAssertTrue(refreshed)
            XCTAssertEqual(model.configuration?.interruptedDeletions, ["demo"])
            XCTAssertTrue(model.canManageSite("demo"))
            model.reviewResume("demo")
            await waitUntil { !model.busy }
            let review = try XCTUnwrap(model.resumeReview)
            XCTAssertNotNil(review.blocked)
            model.discardDeletionRecord(review)
            await waitUntil { !model.busy }
            XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), row)
        }
    }
    #endif

    @MainActor
    func testReviewDeletionReadErrorAllowsRetry() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let opened = try XCTUnwrap(model.deleteReview?.keepFolder)
        let original = try Data(contentsOf: settings.sites)
        try save("[", to: settings.sites)
        model.changeDeletion { $0.enabled = false }
        await waitUntil { !model.busy }
        XCTAssertThrowsError(try stack.siteDeletionPlan(id: "demo")) {
            XCTAssertEqual(model.deletion.error, stack.redacted($0.localizedDescription))
        }
        XCTAssertFalse(model.deletion.targetChanged)
        XCTAssertFalse(model.deletion.permits(opened))
        try original.write(to: settings.sites)
        model.changeDeletion { $0.enabled = true }
        await waitUntil { !model.busy }
        XCTAssertNil(model.deletion.error)
        XCTAssertTrue(model.deletion.permits(opened))
        try encode([Site](), to: settings.sites)
        model.changeDeletion { $0.enabled = false }
        await waitUntil { !model.busy }
        XCTAssertTrue(model.deletion.targetChanged)
        XCTAssertEqual(model.deletion.error, appText("delete.targetChanged"))
        XCTAssertFalse(model.deletion.permits(opened))
    }

    @MainActor
    func testReviewDeletionTargetStaysPinnedAcrossChanges() async throws {
        for change in ["creation", "row", "folder"] {
            let (root, stack, settings) = try backupFixture()
            defer { try? removeIfPresent(root) }
            let model = DashboardModel(stack: stack)
            model.reviewDeletion("demo")
            await waitUntil { !model.busy }
            let original = try XCTUnwrap(model.deleteReview?.keepFolder)
            var site = try XCTUnwrap(SiteRegistry(settings).sites.first)
            switch change {
            case "creation":
                site.creationId = UUID()
                try encode([site], to: settings.sites)
            case "row":
                site.createdFolder = false
                try encode([site], to: settings.sites)
            default:
                let folder = settings.htdocs.appending(path: site.path)
                try fs.moveItem(at: folder, to: root.appending(path: "kept"))
                try directory(folder)
            }
            for enabled in [false, true] {
                model.changeDeletion { $0.enabled = enabled }
                await waitUntil { !model.busy }
                let current = try XCTUnwrap(model.deleteReview?.keepFolder)
                XCTAssertEqual(current, original)
                XCTAssertFalse(model.deletion.permits(current))
                XCTAssertNotNil(model.deletion.error)
                XCTAssertNil(model.deletion.reviewed)
            }
        }
    }

    @MainActor
    func testReviewOtherMacCannotOverwriteBackup() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        var site = try XCTUnwrap(SiteRegistry(settings).sites.first)
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(site.folderIdentity)) as? [String: Any])
        metadata["volumeUUID"] = UUID().uuidString
        site.folderIdentity = try JSONDecoder().decode(FolderIdentity.self, from: JSONSerialization.data(withJSONObject: metadata))
        try encode([site], to: settings.sites)
        _ = try stack.performBackup(.createVault)
        _ = try stack.performBackup(.create(stack.reviewBackupSite("demo")))
        let model = DashboardModel(stack: stack)
        model.reloadSites()
        await waitUntil { !model.busy }
        model.openBackup(.vault("demo"))
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.backupSite?.backupReview)
        XCTAssertFalse(model.canRestoreBackup(try XCTUnwrap(model.backup.row)))
    }

    @MainActor
    func testDeletionFailureAndSharedVaultRequireNewReview() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let plan = try XCTUnwrap(model.deleteReview)
        model.changeDeletion { $0.location = settings.sharedRoot.appending(path: "shared-vault") }
        await waitUntil { !model.busy }
        XCTAssertTrue(model.deletion.shared)
        XCTAssertNil(model.deletion.reviewed)
        model.changeDeletion { $0.approved = true }
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.deletion.reviewed)
        model.changeDeletion { $0.location = nil; $0.output = settings.sites }
        await waitUntil { !model.busy }
        XCTAssertFalse(model.deletion.approved)
        XCTAssertEqual(model.deletion.failure?.cause, .export)
        model.deleteSite(plan, trashFolder: false)
        XCTAssertFalse(model.busy)
        model.changeDeletion { $0.output = nil }
        await waitUntil { !model.busy }
        try save("changed", to: settings.htdocs.appending(path: "demo/new"))
        model.deleteSite(plan, trashFolder: false)
        await waitUntil { !model.busy }
        XCTAssertTrue(model.deletion.enabled)
        XCTAssertNotNil(model.deleteReview)
        XCTAssertNil(model.deletion.reviewed)
        XCTAssertEqual(model.deletion.failure?.cause, .changed)
        XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["demo"])
        model.deleteSite(plan, trashFolder: false)
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testRestoreEarlierReturnsToFreshReviewWithoutResolution() async throws {
        let (root, stack, settings) = try backupFixture()
        defer { try? removeIfPresent(root) }
        let checked = try stack.reviewPreDelete(stack.siteDeletionPlan(id: "demo"))
        let receipt = try stack.deleteSiteWithBackup(checked).backup.receipt
        try stack.createSite(id: "demo", path: "new", kind: .staticSite)
        let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
        let calls = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack)
        model.reviewRecreation = { _, _, _ in
            _ = calls.read()
            let current = try XCTUnwrap(SiteRegistry(settings).sites.first { $0.id == site.id })
            let comparison = RecreationComparison(current, state: .init(unsaved: true, creationId: receipt.creationId), history: nil)
            return ReviewedRecreation(comparison: comparison, archiveReasons: [], deleteReasons: [.unsaved], discard: {},
                run: { _, _ throws(ResolutionFailure) in XCTFail(); throw ResolutionFailure(kind: .ineligible) })
        }
        model.panel = .backup
        model.returnToConflict("demo")
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.earlier.candidate?.change, .unsaved)
        let candidate = try XCTUnwrap(model.backup.earlier.candidate)
        XCTAssertEqual(candidate.row.receipt.generation, receipt.generation)
        model.restoreAsNew(candidate.row.receipt)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.backup.importing.target.id, "demo-old")
        XCTAssertFalse(model.backup.importing.requiresTrust)
        XCTAssertEqual(calls.calls, 1)
        var changed = site
        changed.creationId = UUID()
        try encode([changed], to: settings.sites)
        model.planBackupImport()
        await waitUntil { !model.busy }
        model.confirmBackupImport()
        await waitUntil { !model.busy }
        guard case .review(let current) = model.backup.resolution else { return XCTFail() }
        XCTAssertEqual(calls.calls, 2)
        XCTAssertEqual(current.comparison.sharedCreationID, changed.creationId)
        XCTAssertEqual(model.backup.importedCopy?.id, "demo-old")
        XCTAssertEqual(model.selected, "demo")
        XCTAssertEqual(try SiteRegistry(settings).sites.count, 2)
    }
}
