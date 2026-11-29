import XCTest
@testable import LocalWebCore
@testable import LocalWebStack

final class DashboardModelTests: XCTestCase {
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

        model.createSite(id: "demo", name: "Demo", path: nil, kind: .staticSite, php: nil,
                         database: false, existingFolder: false, wordpress: nil)
        XCTAssertNotNil(model.operation)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.selected, "demo")
        XCTAssertEqual(model.message, "サイトを作成しました（demo）")

        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertNotNil(review.trashFolder)
        XCTAssertTrue(review.keepFolder.keeps.contains { $0.contains("demo") })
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
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: UUID().uuidString)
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
            XCTAssertEqual(model.quitState, .saving)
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
        XCTAssertTrue(guide.contains("「停止して保存」"))
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(owned(readRecord("apache", layout)), process)
        XCTAssertEqual(model.configuration?.sites.map(\.id), [site.id])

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
        try save(#"{"sites":["demo"],"errors":{}}"#, to: publication)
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
