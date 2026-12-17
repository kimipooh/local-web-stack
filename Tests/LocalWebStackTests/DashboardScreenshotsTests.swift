import AppKit
import LocalWebCore
import SwiftUI
import WebKit
import XCTest
@testable import LocalWebCore
@testable import LocalWebStack

final class DashboardScreenshotsTests: XCTestCase {
    @MainActor
    func testHelpDocumentIsBundled() throws {
        var referenceIDs: Set<String>?
        for (language, title) in [("ja", "Local Web Stack のヘルプ"), ("en", "Local Web Stack Help")] {
            try Localization.$languageOverride.withValue(language) {
                let document = try XCTUnwrap(DashboardHelp.documentURL)
                let html = try String(contentsOf: document, encoding: .utf8)
                XCTAssertTrue(html.contains("<title>\(title)</title>"))
                XCTAssertTrue(html.contains("href=\"#architecture\""))
                XCTAssertTrue(html.contains("id=\"architecture\""))
                XCTAssertTrue(html.contains("<svg "))
                let ids = html.matches(of: /\bid="([^"]+)"/).map { String($0.1) }
                let links = html.matches(of: /\bhref="#([^"]+)"/).map { String($0.1) }
                let anchors = Set(ids)
                XCTAssertEqual(anchors.count, ids.count)
                XCTAssertTrue(Set(links).isSubset(of: anchors))
                if let referenceIDs { XCTAssertEqual(anchors, referenceIDs) }
                referenceIDs = anchors
            }
        }
    }

    @MainActor
    func testDatabaseAdminTextWrapsAtBothPanelWidths() throws {
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                let socket = "/synthetic/" + String(repeating: "long-directory/", count: 8) + "mariadb.sock"
                let cases: [DatabaseAdminBlock] = [.unset, .databaseStopped, .accountUnavailable]
                let samples = cases.map { block in
                    let guidance = DatabaseAdminPresentation.guidance(block: block, hasPHP: true)
                    return guidance.reason + " " + guidance.next
                } + [socket, Localization.text("dbAdmin.login-steps", arguments: [])]
                for windowWidth in [800, 1040] {
                    let width = CGFloat(windowWidth - 1) / 2 - 24
                    for sample in samples {
                        let text = DatabaseAdminText(sample).font(.callout).lineLimit(1)
                        let natural = try XCTUnwrap(ImageRenderer(content: text).cgImage)
                        let wrapped = try XCTUnwrap(ImageRenderer(content: text.frame(width: width)).cgImage)
                        if CGFloat(natural.width) > width {
                            XCTAssertGreaterThan(wrapped.height, natural.height, "\(language) / \(windowWidth): \(sample)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testRenderDashboardScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALWEB_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALWEB_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        for (language, start) in [("ja", "起動"), ("en", "Start")] {
            try await Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(appText("dashboardView.start"), start)
                let output = URL(fileURLWithPath: path, isDirectory: true).appending(path: language)
                try await renderDashboardScreenshots(to: output)
            }
        }
    }

    @MainActor
    private func renderDashboardScreenshots(to output: URL) async throws {
        try directory(output)
        let fixtures = canonical(fs.temporaryDirectory)
            .appending(path: "lws-screens-" + UUID().uuidString.prefix(8))
        defer { try? removeIfPresent(fixtures) }
        let unconfigured = LocalStack(home: FileManager.default.temporaryDirectory
            .appending(path: "screen-" + UUID().uuidString.prefix(8)))
        try render(DashboardView(model: DashboardModel(stack: unconfigured)), width: 1040, height: 668,
                   to: output.appending(path: "first-launch.png"))
        let date = Date(timeIntervalSince1970: 1_795_320_240)
        for count in [3, 10] {
            let root = fixtures.appending(path: "php\(count)")
            let model = try await makeModel(phpCount: count, date: date, root: root)
            if count == 3 {
                model.selected = nil
                try render(DashboardView(model: model), width: 800, height: 520,
                           to: output.appending(path: "dashboard-db-admin-no-site-min.png"))
                model.selected = model.configuration?.sites.first?.id
            }
            for (size, width, height) in [("default", 1040, 800), ("min", 800, 520)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "dashboard-php\(count)-\(size).png"),
                           measureSiteArea: true)
                if count == 10 {
                    try render(DashboardView(model: model, showsAllPHP: true), width: width, height: height,
                               to: output.appending(path: "dashboard-php\(count)-expanded-\(size).png"))
                }
            }
            if count == 3 {
                try render(DashboardView(model: model), width: 1040, height: 800,
                           to: output.appending(path: "dashboard.png"))
                model.requestedMode = .apachePHP
                try render(DashboardView(model: model), width: 1040, height: 800,
                           to: output.appending(path: "htdocs.png"), measureSiteArea: true)
                model.requestedMode = .site
                try await renderDatabaseAdminStates(model, to: output)
                try render(SettingsView(model: model, chooseSharedRoot: {}, focusDatabaseAdmin: false),
                           width: 560, height: 510, to: output.appending(path: "settings.png"))
                try render(SettingsView(model: model, chooseSharedRoot: {}, focusDatabaseAdmin: true),
                           width: 560, height: 510, to: output.appending(path: "settings-db-admin.png"))
                let htdocs = root.appending(path: "shared/htdocs")
                for (kind, file) in [(SiteKind.wordpress, "add-site.png"), (.php, "add-php-site.png")] {
                    try render(SiteCreationPanel(model: model, htdocs: htdocs, kind: kind, close: {}),
                               width: 660, height: 435, to: output.appending(path: file))
                }
                let discovery = MAMPSiteDiscovery(
                    sites: [.init(folder: fixtures.appending(path: "mamp/wordpress"), database: "wp_demo",
                                  tablePrefix: "wp_", multisite: false)], mysqlRunning: false)
                let mamp = MAMPImportPanel(model: model, discovery: discovery, close: {})
                try render(mamp, width: 660, height: 435, to: output.appending(path: "mamp-import.png"))
            }
        }
        let branch = try await makeModel(phpCount: 3, date: date, root: fixtures.appending(path: "branch"),
                                         published: false, branched: true)
        branch.openBranchDialog(try XCTUnwrap(branch.selected))
        let dialog = try XCTUnwrap(branch.branchDialog)
        try render(BranchGenerationPanel(model: branch, id: dialog.id), width: 660, height: 435,
                   to: output.appending(path: "branch-chooser.png"))
        for published in [true, false] {
            let root = fixtures.appending(path: published ? "running" : "stopped")
            let site = Site(id: "shop-demo", name: "Shop Demo", path: "shop-demo", kind: .php, database: "lw_shop_demo", php: "8.3")
            let model = try await makeModel(phpCount: 3, date: date, root: root, site: site, published: published)
            if published {
                try render(DashboardView(model: model), width: 1040, height: 740, to: output.appending(path: "php-site-running.png"))
                if let generation = model.configuration?.sites.first?.generations?.local {
                    model.message = coreText("stack.dashboard-saved", site.name, site.id, generation)
                }
            } else {
                model.message = coreText("stack.saved-unchanged", site.name, site.id)
            }
            let filename = published ? "save-database.png" : "stop-save-result.png"
            try render(DashboardView(model: model), width: 1040, height: 960, to: output.appending(path: filename))
        }
        let report = SoftwareCheck(items: [
            .assess(name: "Homebrew", formula: nil, reasons: [coreText("softwareCheck.used-install-manage-apache-mariadb-php")],
                    installed: .installed("5.0.1"), packageVersion: nil, candidate: nil),
            .assess(name: "Apache", formula: "httpd", reasons: [coreText("softwareCheck.used-serve-sites")],
                    installed: .installed("2.4.71"), packageVersion: "2.4.71", candidate: "2.4.72"),
            .assess(name: "MariaDB", formula: "mariadb@11.8", reasons: [coreText("softwareCheck.uses-database", "WordPress")],
                    installed: .installed("11.8.10"), packageVersion: "11.8.10", candidate: "11.8.10"),
            .assess(name: "PHP 8.3", formula: "php@8.3", reasons: [coreText("softwareCheck.used-by", "WordPress")],
                    installed: .missing, packageVersion: nil, candidate: "8.3.37"),
        ], freshness: .stale(date - 8 * 24 * 60 * 60))
        try render(SoftwareCheckPanel(report: report, databaseAdminPHP: nil, checking: false, close: {}), width: 660, height: 435,
                   to: output.appending(path: "software-check.png"))
    }

    private enum XCTUnwrapFailure: Error {
        case reload
    }

    @MainActor
    private func renderDatabaseAdminStates(_ model: DashboardModel, to output: URL) async throws {
        func capture(_ state: String) throws {
            for (width, height) in [(800, 520), (1040, 640), (1170, 720), (1040, 1000)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "db-admin-\(state)-\(width)x\(height).png"))
            }
        }
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.status?.services.first { $0.service == "mariadb" }?.state, .running)
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .running)
        XCTAssertEqual(model.databaseAdminStatus?.databaseRunning, true)
        try capture("running")
    }

    @MainActor
    func testRenderBackupPanels() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALWEB_SCREENSHOTS_DIR"],
              let sandbox = ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] else {
            throw XCTSkip("Set both isolated fixture and screenshot directories to render backup panels.")
        }
        for language in ["ja", "en"] {
            try await Localization.$languageOverride.withValue(language) {
                let output = URL(fileURLWithPath: path).appending(path: language)
                let root = URL(fileURLWithPath: sandbox).appending(path: "screen-" + UUID().uuidString)
                try directory(output)
                defer { try? removeIfPresent(root) }
                let model = try await makeModel(phpCount: 3, date: Date(), root: root, published: false)
                for (width, height) in [(800, 520), (1040, 640)] {
                    try render(DashboardView(model: model), width: width, height: height,
                               to: output.appending(path: "sites-\(width).png"), measureSiteArea: true)
                }
                let stack = model.stack
                let file = root.appending(path: "file 100%")
                let review = try stack.reviewBackupSite("static-demo")
                _ = try stack.performBackup(.createVault)
                _ = try stack.performBackup(.create(review, output: file))
                guard case .listed(let vault, let rows) = try stack.performBackup(.list()),
                      case .fileVerified(let verified) = try stack.performBackup(.verifyFile(file)),
                      case .duplicatePreview(let preview) = try stack.performBackup(.previewDuplicate(review.id))
                else { return XCTFail() }
                model.backup = BackupWorkspace(entry: .vault(review.id))
                model.backup.list(vault, rows: rows)
                model.backup.folder = root.appending(path: String(repeating: "Long Path 100%/", count: 8))
                try render(SiteBackupPanel(model: model), width: 710, height: 450, to: output.appending(path: "vault.png"))
                model.backup = BackupWorkspace(entry: .file)
                model.backup.importing.file = verified
                model.backup.importing.target = verified.source.original
                try render(SiteBackupPanel(model: model), width: 710, height: 450, to: output.appending(path: "import.png"))
                model.backup = BackupWorkspace(entry: .duplicate(review.id))
                model.backup.importing.preview = preview
                model.backup.importing.target = try XCTUnwrap(preview.target)
                try render(SiteBackupPanel(model: model), width: 710, height: 450, to: output.appending(path: "copy.png"))
            }
        }
    }

    @MainActor
    func testRenderHelpScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALWEB_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALWEB_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        for (language, title) in [("ja", "Local Web Stack のヘルプ"), ("en", "Local Web Stack Help")] {
            try await Localization.$languageOverride.withValue(language) {
                let output = URL(fileURLWithPath: path, isDirectory: true).appending(path: language)
                try directory(output)
                _ = NSApplication.shared
                try await renderHelp(appearance: .aqua, title: title, to: output.appending(path: "help.png"))
                try await renderHelp(appearance: .darkAqua, title: title, to: output.appending(path: "help-dark.png"))
            }
        }
    }

    @MainActor
    private func renderHelp(appearance: NSAppearance.Name, title: String, to output: URL) async throws {
        let rect = NSRect(x: 0, y: 0, width: 760, height: 530)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let hosting = NSHostingView(rootView: DashboardHelp(close: {}))
        window.contentView = hosting
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let webView = try XCTUnwrap(findWebView(in: hosting))

        let deadline = ContinuousClock.now + .seconds(10)
        while (webView.isLoading || webView.title != title), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(webView.title, title)
        let loadedImages = try await webView.evaluateJavaScript(
            "Array.from(document.images, image => image.complete && image.naturalWidth > 0)")
        XCTAssertEqual(loadedImages as? [Bool], [true, true])
        let dark = try await webView.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches")
        XCTAssertEqual(dark as? Bool, appearance == .darkAqua)
        try await webView.evaluateJavaScript("document.querySelector('a[href=\"#architecture\"]').click(); undefined")
        while webView.url?.fragment != "architecture", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(webView.url?.fragment, "architecture")
        let snapshot = try await webView.takeSnapshot(configuration: nil)
        let tiff = try XCTUnwrap(snapshot.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output)
    }

    @MainActor
    private func findWebView(in view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let webView = findWebView(in: subview) { return webView }
        }
        return nil
    }

    @MainActor
    private func makeModel(phpCount: Int, date: Date, root: URL,
                           site: Site = Site(id: "wordpress", name: "WordPress Demo", path: "wordpress", kind: .wordpress,
                                             database: "lw_wordpress", php: "8.3"), published: Bool = true,
                           branched: Bool = false) async throws -> DashboardModel {
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups,
                       store.folder, settings.htdocs.appending(path: site.path)] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        let otherSites = [
            Site(id: "static-demo", name: "Static Demo", path: "static-demo", kind: .staticSite, database: nil),
            Site(id: "php-demo", name: "PHP Demo", path: "php-demo", kind: .php, database: nil, php: "8.3")
        ]
        for other in otherSites { try directory(settings.htdocs.appending(path: other.path)) }
        try encode([site] + otherSites, to: settings.sites)
        try JSONSerialization.data(withJSONObject: ["sites": published ? [site.id] : [], "errors": [:]])
            .write(to: stack.publicationFile)
        let id = "ec160804-9bb7-49d6-9378-30f70446a001"
        try Data("fixture".utf8).write(to: store.archive(id))
        let digest = try fileDigest(store.archive(id))
        try encode(Generation(site: site.id, database: try XCTUnwrap(site.database), id: id, parent: nil, sha256: digest.sha256,
                              size: digest.size, createdAt: date, host: "Demo Mac B", product: "MariaDB", version: "11.8.10",
                              appVersion: LocalStack.version, complete: true, creationId: site.creationId), to: store.folder.appending(path: "\(id).json"))
        if branched {
            let peer = "ec160804-9bb7-49d6-9378-30f70446a002"
            try Data("peer fixture".utf8).write(to: store.archive(peer))
            let peerDigest = try fileDigest(store.archive(peer))
            try encode(Generation(site: site.id, database: try XCTUnwrap(site.database), id: peer, parent: nil,
                                  sha256: peerDigest.sha256, size: peerDigest.size, createdAt: date, host: "Fixture 2",
                                  product: "MariaDB", version: "11.8.10", appVersion: LocalStack.version, complete: true),
                       to: store.folder.appending(path: "\(peer).json"))
        }
        try store.write(GenerationState(generation: id, unsaved: published))

        let series = (1...phpCount).map { "8.\($0)" }
        for version in series {
            let opt = settings.formula("php@\(version)")
            try executable(opt.appending(path: "bin/php"), output: "\(version).12")
            try executable(opt.appending(path: "sbin/php-fpm"), output: "PHP \(version).12 (fpm-fcgi)")
        }
        try executable(settings.httpd, output: "Server version: Apache/2.4.71 (Unix)")
        try executable(settings.maria.appending(path: "bin/mariadbd"), output: "mariadbd Ver 11.8.10-MariaDB for arm64")
        let databaseRunning = published && site.database != nil
        let model = DashboardModel(stack: stack, readStatus: { _ in
            let services = (["apache", "mariadb"] + series.map { "php-fpm-\($0)" }).map { service in
                let running = service == "mariadb" ? databaseRunning
                    : published && ["apache", "php-fpm-8.2", "php-fpm-8.3"].contains(service)
                return ServiceStatus(service: service, state: running ? .running : .stopped,
                                     alive: running, responding: running, pid: nil, checkedAt: date, error: nil)
            }
            return StackStatus(services: services, sites: [SiteStatus(id: site.id, php: "8.3", version: "8.3.12", error: nil)],
                               mode: .site, php: nil)
        }, readDatabaseObservation: { stack, target in
            // Keep the fixture in step with the service tiles. Runtime ownership is tested separately.
            let running = databaseRunning
            let connection = DatabaseAdminConnection(
                target: .init(id: target.id, name: target.id),
                socket: stack.layout.socket("mariadb"),
                username: LocalStack.databaseAdminUsername,
                configured: false,
                instructions: DatabaseAdminBlock.unset.nextAction
            )
            let permissions = DatabaseServicePermissions(
                state: running ? .running : .stopped, reason: nil, users: running ? [site.id] : [],
                connectionBlock: running ? nil : DatabaseAdminBlock.databaseStopped.reason,
                startBlock: nil, stopBlock: running ? coreText("dbAdmin.in-use", site.id) : nil
            )
            return DatabaseAdminStatus(
                connection: connection, databaseRunning: running,
                phpMyAdminVersion: "5.2.3", phpMyAdminInstalled: true, phpOptions: [], selectedPHP: nil,
                instanceTarget: nil, instanceRunning: false, instanceURL: nil, permissions: permissions,
                phpMyAdminBlock: DatabaseAdminBlock.unset.reason,
                closePHPMyAdminBlock: coreText("dbAdmin.no-web-for-target"), blocked: running ? .unset : .databaseStopped
            )
        })
        model.reloadPHP()
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.busy || model.status == nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.availablePHP.count, phpCount)
        XCTAssertEqual(model.selected, site.id)
        XCTAssertEqual(model.configuration?.sites.first?.generations?.local, id)
        XCTAssertEqual(model.serviceVersions["mariadb"], .installed("11.8.10"))
        return model
    }

    private func executable(_ url: URL, output: String) throws {
        try directory(url.deletingLastPathComponent())
        try save("#!/bin/sh\nprintf '%s' '\(output)'\n", to: url)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    @MainActor
    private func settleDatabaseAdmin(_ model: DashboardModel) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.databaseAdminUnavailable, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.databaseAdminUnavailable)
        XCTAssertNotNil(model.databaseAdminStatus)
    }

    @MainActor
    private func render<V: View>(_ content: V, width: Int, height: Int, to output: URL,
                                 measureSiteArea: Bool = false, dark: Bool = false) throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.locale, AppLocalization.locale)
            .environment(\.colorScheme, dark ? .dark : .light))
        window.contentView = hosting
        defer { window.close() }
        window.setContentSize(rect.size)
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        // Let the geometry change update the scroll viewport before measuring or drawing.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func firstView<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
            if let view = view as? T, matches(view) { return view }
            for child in view.subviews {
                if let match = firstView(type, in: child, where: matches) { return match }
            }
            return nil
        }
        if output.lastPathComponent.hasPrefix("restore-focused-") {
            let field = try XCTUnwrap(firstView(NSTextField.self, in: hosting, where: \.isEditable))
            XCTAssertTrue(window.makeFirstResponder(field))
            hosting.layoutSubtreeIfNeeded()
            let clip = try XCTUnwrap(field.enclosingScrollView?.contentView)
            let bounds = field.convert(field.bounds, to: clip)
            XCTAssertGreaterThanOrEqual(clip.bounds.maxX - bounds.maxX, 5)
        }
        if measureSiteArea {
            let siteArea = try XCTUnwrap(firstView(NSSplitView.self, in: hosting, where: \.isVertical))
            let siteFrame = siteArea.convert(siteArea.bounds, to: hosting)
            let upperScroll = try XCTUnwrap(firstView(NSScrollView.self, in: hosting) { scroll in
                let frame = scroll.convert(scroll.bounds, to: hosting)
                return abs(frame.width - hosting.bounds.width) <= 1
                    && (hosting.isFlipped ? frame.maxY <= siteFrame.minY : frame.minY >= siteFrame.maxY)
            })
            let upperFrame = upperScroll.convert(upperScroll.bounds, to: hosting)
            let upperContent = try XCTUnwrap(upperScroll.documentView).bounds.height
            let gap = hosting.isFlipped ? siteFrame.minY - upperFrame.maxY : upperFrame.minY - siteFrame.maxY
            let spare = max(0, upperFrame.height - upperContent)
            XCTAssertGreaterThanOrEqual(siteFrame.height, hosting.bounds.height / 2)
            XCTAssertEqual(gap, 1, accuracy: 0.5)
            XCTAssertLessThanOrEqual(spare, 0.5)
            if height == 800 {
                XCTAssertGreaterThan(siteFrame.height, hosting.bounds.height / 2)
            }
            print("Dashboard layout \(output.deletingLastPathComponent().lastPathComponent)/\(output.lastPathComponent) "
                  + "site=\(siteFrame.height)/\(hosting.bounds.height) upper=\(upperFrame.height) "
                  + "upperContent=\(upperContent) divider=\(gap) spare=\(spare)")
        }
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output)
    }
}

extension DashboardScreenshotsTests {
    @MainActor
    func testRenderResolutionScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALWEB_SCREENSHOTS_DIR"], !path.isEmpty else {
            throw XCTSkip("Set LOCALWEB_SCREENSHOTS_DIR to render the site data review.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try directory(output)
        for language in ["ja", "en"] {
            try await Localization.$languageOverride.withValue(language) {
                let root = fs.temporaryDirectory.appending(path: "demo-" + UUID().uuidString)
                defer { try? removeIfPresent(root) }
                let date = Date(timeIntervalSince1970: 1_797_300_000)
                let old = try XCTUnwrap(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
                let new = try XCTUnwrap(UUID(uuidString: "22222222-2222-4222-8222-222222222222"))
                let site = Site(id: "demo-wp", name: "デモ WordPress 同名サイトの再作成とデータ引き継ぎを確認する長い日本語名",
                                path: "demo-wp", kind: .wordpress, database: "lw_demo_new", php: "8.3", creationId: new)
                let model = try await makeModel(phpCount: 3, date: date, root: root, site: site, published: false)
                let applied = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
                let local = GenerationState(generation: applied, creationId: old, database: "lw_demo_old")
                try encode(local, to: model.stack.layout.state.appending(path: "\(site.id).json"))
                let refreshed = await model.refreshConfiguration()
                XCTAssertTrue(refreshed)
                let row = try XCTUnwrap(model.selectedSite)
                XCTAssertEqual(row.startBlocker, .differentCreations(local: old, shared: new))
                XCTAssertTrue(StartPresentation(row)?.canReview == true)
                var comparison = try XCTUnwrap(row.comparison)
                comparison.applied = GenerationSummary(id: applied, createdAt: date - 3600, host: "Demo Mac A", parent: nil)
                XCTAssertEqual(comparison.head?.host, "Demo Mac B")
                let archive = try demoArchive(model.stack, site: site.id, creation: old, generation: applied, date: date)
                let sql = URL(fileURLWithPath: "/Demo/LocalWeb/\(archive.relativeLocation)/database.sql")
                let record = try demoRecord(comparison, archive: archive, sql: sql)
                try await renderProtectedDeletion(model, comparison: comparison, root: root, to: output)
                try renderResolution(model, comparison: comparison, archive: archive, record: record,
                                     sql: sql, to: output)
            }
        }
    }

    private func demoArchive(_ stack: LocalStack, site: String, creation: UUID, generation: String,
                             date: Date) throws -> LocalArchiveEntry {
        let id = try XCTUnwrap(UUID(uuidString: "33333333-3333-4333-8333-333333333333"))
        let folder = stack.layout.backups.appending(path: "detached-\(site)-\(id)")
        try directory(folder, privateAccess: true)
        var bytes = Data(repeating: 32, count: 115_760)
        bytes.append(Data("\n-- Dump completed\n".utf8))
        let manifest = LocalArchiveManifest(formatVersion: 1, archiveID: id, operationID: UUID(),
            purpose: .recreationResolution, createdAt: date, siteID: site, creationId: creation, schema: "lw_demo_old",
            appliedGeneration: generation, unsaved: false, pending: false,
            members: [.init(name: "database.sql", role: .database, bytes: UInt64(bytes.count),
                            sha256: SiteBackupArchive.digest(bytes))], sealed: true)
        try writePrivateFile(bytes, to: folder.appending(path: "database.sql"))
        try writePrivateFile(backupJSON(manifest), to: folder.appending(path: "archive.json"))
        let entry = try XCTUnwrap(stack.listLocalArchives().first)
        XCTAssertEqual(entry.integrity, .verified)
        return entry
    }

    private func demoRecord(_ comparison: RecreationComparison, archive: LocalArchiveEntry,
                            sql: URL) throws -> UnresolvedResolution {
        let hash = String(repeating: "a", count: 64)
        let identity = ["device": 1, "inode": 2, "birthSeconds": 3, "birthNanoseconds": 4]
        let fields: [String: Any] = [
            "formatVersion": 1, "operationID": try XCTUnwrap(archive.operationID).uuidString,
            "siteID": comparison.siteID, "choice": "archiveAndUseNew",
            "oldCreationID": try XCTUnwrap(comparison.localCreationID).uuidString,
            "newCreationID": try XCTUnwrap(comparison.sharedCreationID).uuidString,
            "oldSchema": "lw_demo_old", "newSchema": "lw_demo_new", "registrySHA256": hash,
            "rowSHA256": hash, "stateHash": hash, "connectionHash": hash, "localRoot": identity, "sharedRoot": identity,
            "head": ["id": try XCTUnwrap(comparison.head).id, "manifestSHA256": hash, "manifestSize": 1,
                     "dumpSHA256": hash, "dumpSize": 1] as [String: Any],
            "archiveID": archive.archiveID.uuidString, "phase": "restoring", "oldDBPresent": false,
            "newDBRestored": false, "started": false
        ]
        let journal = try JSONDecoder().decode(ResolutionJournal.self, from: JSONSerialization.data(withJSONObject: fields))
        return UnresolvedResolution(record: journal, archiveSQL: sql, nextAction: .restoreAndStart, currentHead: nil,
                                    reviewedRegistry: nil, sqlVerified: true, inspectionReason: nil)
    }

    @MainActor
    private func renderResolution(_ model: DashboardModel, comparison: RecreationComparison, archive: LocalArchiveEntry,
                                  record: UnresolvedResolution, sql: URL, to output: URL) throws {
        func review(_ common: [StartBlocker] = [], risks: [StartBlocker] = []) -> ReviewedRecreation {
            ReviewedRecreation(comparison: comparison, archiveReasons: common, deleteReasons: common + risks,
                               discard: {}, run: { _, _ throws(ResolutionFailure) in
                XCTFail("Rendering must never resolve a site")
                throw ResolutionFailure(kind: .ineligible)
            })
        }
        let site = comparison.siteID
        let result = ResolutionResult(operationID: record.record.operationID, siteID: site, archiveSQL: sql,
                                      newDBRestored: true, started: true, sqlVerified: true)
        let failure = ResolutionFailure(kind: .restore, phase: .restoring, oldDBPresent: false, archiveSQL: sql,
                                        nextAction: .restoreAndStart, sqlVerified: true)
        for dark in [false, true] {
            for (size, width, height) in [("normal", 1040, 668), ("min", 800, 548)] {
                func capture(_ name: String, _ screen: ResolutionScreen? = nil) throws {
                    model.backup.resolution = screen
                    let prefix = "\(Localization.language)-\(dark ? "dark" : "light")-\(size)"
                    // Host the real fixed-size sheet over the parent without presenting a second window.
                    let content = DashboardView(model: model).overlay {
                        if name != "warning" {
                            Color.black.opacity(0.18)
                            SiteBackupPanel(model: model)
                                .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                    try render(content, width: width, height: height,
                               to: output.appending(path: "\(prefix)-\(name).png"), dark: dark)
                }
                model.backup = BackupWorkspace(entry: .vault(site))
                try capture("warning")
                try capture("comparison", .review(review()))
                try capture("blocked", .review(review([.serviceUnavailable], risks: [.pendingDump, .unsaved])))
                try capture("confirm-b", .confirmDelete(review()))
                model.backup.operationID = result.operationID
                model.backup.target = appText("backup.progress", site, DataPresentation.phase(.restoring))
                try capture("progress", .reviewing)
                model.backup.operationID = nil
                try capture("success", .outcome(.init(site: site, result: .success(result), choice: .archiveAndUseNew)))
                try capture("failure", .outcome(.init(site: site, result: .failure(failure), choice: .archiveAndUseNew)))
                try capture("resume", .record(record))
                model.backup.archives = ArchiveWorkspace(visible: true, entries: [archive])
                model.backup.archives.locationText = { _ in sql.deletingLastPathComponent().path }
                try capture("archives")
                model.backup.archives.confirmation = archive
                try capture("archive-delete")
            }
        }
    }
}

extension DashboardScreenshotsTests {
    private func wordpressDeletion(root: URL) throws -> PreDeleteReview {
        let stack = LocalStack(home: root.appending(path: "wp-local"))
        let settings = Settings(sharedRoot: root.appending(path: "wp-shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        let site = Site(id: "studio-wp", name: "Studio WP", path: "studio-wp", kind: .wordpress,
                        database: "lw_studio_wp", php: "8.3", createdFolder: true, creationId: UUID())
        let folder = settings.htdocs.appending(path: site.path)
        for url in [layout.config, layout.run, layout.logs, layout.data.appending(path: "mysql"), layout.state,
                    layout.staging, layout.backups, folder, settings.dumps] { try directory(url, privateAccess: true) }
        try encode(settings, to: layout.settings)
        try SharedConfiguration.initialize(in: settings)
        try encode([site], to: settings.sites)
        try save("""
        <?php
        \(localWordPressConnectionBlock)
        $table_prefix='wp_';
        if (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }
        require_once ABSPATH.'wp-settings.php';
        """, to: folder.appending(path: "wp-config.php"))
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try store.write(GenerationState(creationId: site.creationId, database: site.database))
        try save("'database' => 'lw_studio_wp',\n'user' => 'lw_studio_wp',\n", to: siteConfig(site.id, layout: layout))
        try encode(Accounts(admin: "", monitor: "", sites: [site.id: ""]), to: layout.account)
        try encode(DatabaseDirectoryRegistration(layout: layout, settings: settings), to: stack.databaseRegistrationFile)
        return try stack.reviewPreDelete(stack.siteDeletionPlan(id: site.id))
    }

    @MainActor
    private func renderProtectedDeletion(_ dashboard: DashboardModel, comparison: RecreationComparison,
                                         root: URL, to output: URL) async throws {
        let stack = LocalStack(home: root.appending(path: "earlier"))
        let settings = Settings(sharedRoot: root.appending(path: "earlier-shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for url in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups,
                    settings.htdocs, settings.dumps] { try directory(url, privateAccess: true) }
        try encode(settings, to: layout.settings)
        try SharedConfiguration.initialize(in: settings)
        let site = Site(id: comparison.siteID, name: "Studio", path: "studio", kind: .php, database: nil, php: "8.3",
                        createdFolder: true, creationId: comparison.localCreationID)
        let folder = settings.htdocs.appending(path: site.path)
        try directory(folder, privateAccess: true)
        try save("Demo", to: folder.appending(path: "index.php"))
        try save("body {}", to: folder.appending(path: "style.css"))
        try encode([site], to: settings.sites)
        _ = try stack.siteBackup(action: "create", site: site.id)
        let plan = try stack.siteDeletionPlan(id: site.id)
        let checked = try stack.reviewPreDelete(plan)
        let export = settings.sharedRoot.appending(path: "studio.lws")
        let sharedExport = try stack.reviewPreDelete(plan, output: export)
        var otherSite = site
        var identity = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(FolderIdentity(folder))) as? [String: Any])
        identity["volumeUUID"] = UUID().uuidString
        otherSite.folderIdentity = try JSONDecoder().decode(FolderIdentity.self, from: JSONSerialization.data(withJSONObject: identity))
        try encode([otherSite], to: settings.sites)
        let other = DashboardModel(stack: stack)
        _ = await other.refreshConfiguration()
        other.backup = BackupWorkspace(entry: .vault(site.id))
        try encode([site], to: settings.sites)
        let model = DashboardModel(stack: stack)
        let review = DashboardModel.DeleteReview(keepFolder: plan, trashFolder: plan.selectingFolderForTrash())
        let invalid: PreDeleteFailure
        try save("Edited", to: folder.appending(path: "index.php"))
        do {
            _ = try stack.deleteSiteWithBackup(checked)
            return XCTFail()
        } catch { invalid = error }
        XCTAssertEqual(invalid.cause, .changed)
        let result = try stack.deleteSiteWithBackup(stack.reviewPreDelete(plan))
        let receipt = result.backup.receipt
        let (events, emitter) = AsyncStream.makeStream(of: BackupProgress.self)
        let file = try stack.reviewGeneration(receipt, context: BackupContext(progress: { emitter.yield($0) }))
        emitter.finish()
        let transfer = await events.first { $0.phase == .reading && ($0.bytes ?? 0) > 0 }
        let progress = try XCTUnwrap(transfer)
        let refreshed = await model.refreshConfiguration()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(model.configuration?.sites.count, 0)
        guard case .listed(let vault, let rows) = try stack.performBackup(.list()),
              case .candidate(let proposal) = try stack.performBackup(.importCandidate(file)) else { return XCTFail() }
        var later = comparison
        // Show the same later save that triggers the warning in the review.
        later.applied = GenerationSummary(id: try XCTUnwrap(comparison.appliedID), createdAt: Date() + 3600,
                                          host: "Demo Mac A", parent: nil)
        let generations = try stack.recreationBackups(later, vault: .init())
        let earlier = generations.filter { $0.row.receipt == receipt }
        XCTAssertTrue(earlier.first?.eligible == true)
        let legacy = stack.layout.backups.appending(path: "deleted-studio-44444444-4444-4444-8444-444444444444.sql")
        try writePrivateFile(Data("Demo\n-- Dump completed\n".utf8), to: legacy)
        let entry = try XCTUnwrap(stack.listLocalArchives().first { $0.legacySQL != nil })
        let wordpress = try wordpressDeletion(root: root)
        // Simulate publication without starting a server just to render the sheet.
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        var conditions = try XCTUnwrap(encoded["conditions"] as? [String: Any])
        conditions["published"] = true
        encoded["conditions"] = conditions
        let running = try JSONDecoder().decode(SiteDeletionPlan.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertNotNil(running.blocked)
        var invalidTarget = proposal
        invalidTarget.name = ""
        invalidTarget.id = "Demo!"
        guard case .importPlanned(.blocked(let errors)) = try stack.performBackup(.planImport(file, invalidTarget))
        else { return XCTFail() }
        XCTAssertEqual(errors, [.invalidName, .invalidID])
        let networkSite = Site(id: "network", name: "WordPress Network", path: "network", kind: .wordpress,
                               database: "lw_network", php: "8.3")
        let network = BackupMultisite(mode: .subdirectory, siteCount: 3, networkURL: "http://localhost:48080/network/")
        let source = BackupSource(networkSite, singleFile: false, port: 48080, network: network)
        let networkFile = VerifiedBackupFile(source: source, file: file.file, identity: file.identity,
            generation: file.generation, site: networkSite.id, creationId: file.creationId,
            createdAt: file.createdAt, manifestSHA256: file.manifestSHA256)
        let moved = BackupImportTarget(id: "network-old", path: "network-old", schema: "lw_network_old",
                                       name: "Network Archive", php: "8.3")
        let limits = try stack.importConflicts(moved, source: source, settings: settings,
                                               registry: SiteRegistry(settings))
        XCTAssertEqual(limits, [.networkURL])
        let shots = output.appending(path: "stage3")
        try directory(shots)
        func reviewScreen(_ blockers: [StartBlocker], risks: [StartBlocker] = []) -> ResolutionScreen {
            .review(ReviewedRecreation(comparison: later, archiveReasons: blockers, deleteReasons: blockers + risks,
                discard: {}, run: { _, _ throws(ResolutionFailure) in
                    XCTFail("A screenshot must not trigger resolution")
                    throw ResolutionFailure(kind: .ineligible)
                }))
        }
        for dark in [false, true] {
            for (size, width, height) in [("normal", 1040, 668), ("min", 800, 548)] {
                let suffix = "\(Localization.language)-\(dark ? "dark" : "light")-\(size).png"
                func shot(_ name: String, deletion: Bool = false) throws {
                    let content = DashboardView(model: dashboard).overlay {
                        if name != "conflict-banner" {
                            Color.black.opacity(0.18)
                            Group {
                                if deletion { SiteDeletionPanel(model: model) }
                                else { SiteBackupPanel(model: model) }
                            }.background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                    try render(content, width: width, height: height, to: shots.appending(path: name + "-" + suffix), dark: dark)
                }
                model.backup = BackupWorkspace()
                model.deleteReview = review
                model.deletion = DeletionDraft(folder: checked.vault, reviewed: checked)
                try shot("delete-on", deletion: true)
                if !dark && size == "min" {
                    model.deletion = DeletionDraft(output: export, folder: checked.vault, reviewed: sharedExport)
                    try shot("delete-shared", deletion: true)
                    model.deletion.rejectTarget()
                    try shot("delete-changed", deletion: true)
                    let failing = BackupRun(.init())
                    let opened = try BackupVault(stack: stack, settings: settings, location: vault.folder,
                                                 allowShared: false, mode: .openExisting)
                    failing.published(try opened.requireSupported(receipt.generation), in: opened)
                    failing.begin(.deletingSite)
                    model.deletion = DeletionDraft(folder: checked.vault, failure: PreDeleteFailure(
                        LocalWebError(StoredMessage("deletionRecovery.database-changed", "lw_studio")), run: failing), attempted: true)
                    try shot("delete-db-changed", deletion: true)
                    try render(DashboardPanel(title: appText("dashboardView.interrupted-deletion-2"), close: {}) {
                        Text(coreText("deletionRecovery.registry-unavailable", "studio"))
                        Text(appText("dashboardView.discard-deletion-record-detail"))
                        Button(appText("dashboardView.discard-deletion-record"), role: .destructive) {}
                    }, width: width, height: height, to: shots.appending(path: "discard-" + suffix), dark: dark)
                    for pinned: Bool? in [false, nil] {
                        let name = pinned == false ? "resume-unpinned-" : "resume-unknown-"
                        try render(DashboardPanel(title: appText("dashboardView.interrupted-deletion-2"), close: {}) {
                            SavedBackupView(saved: result.backup, pinned: pinned)
                            Text(coreText(pinned == false ? "preDelete.repin" : "preDelete.reconnect", result.backup.receipt.vault.folder.path))
                            Text(appText("dashboardView.discard-deletion-record-detail"))
                            Button(appText("dashboardView.discard-deletion-record"), role: .destructive) {}
                        }, width: width, height: height, to: shots.appending(path: name + suffix), dark: dark)
                    }
                    other.backup.list(vault, rows: rows)
                    let row = try XCTUnwrap(other.backup.row)
                    XCTAssertEqual(other.backupSite?.backupReview?.canOverwrite, false)
                    XCTAssertFalse(other.canRestoreBackup(row))
                    try render(VStack(alignment: .leading, spacing: 10) {
                        SiteBackupPanel(model: other).details(row)
                    }.padding().frame(width: 710, height: 480, alignment: .topLeading),
                        width: 710, height: 480, to: shots.appending(path: "backup-other-" + suffix), dark: dark)
                    try shot("backup-empty")
                }
                model.deletion = DeletionDraft(enabled: false, trash: true)
                try shot("delete-off", deletion: true)
                model.deletion = DeletionDraft(folder: checked.vault, failure: invalid, attempted: true)
                try shot("error", deletion: true)
                model.deleteReview = .init(keepFolder: wordpress.plan, trashFolder: wordpress.plan.selectingFolderForTrash())
                model.deletion = DeletionDraft(folder: wordpress.vault, reviewed: wordpress)
                try shot("delete-wordpress", deletion: true)
                model.deleteReview = .init(keepFolder: running, trashFolder: running.selectingFolderForTrash())
                model.deletion = DeletionDraft(folder: checked.vault)
                try shot("delete-running", deletion: true)
                model.deleteReview = nil
                model.deletion = DeletionDraft(result: result)
                try shot("delete-result", deletion: true)
                if !dark && size == "min" {
                    model.deletion.result = PreDeleteResult(backup: result.backup, output: nil, reused: false,
                                                            notice: coreText("preDelete.cleanup"))
                    try shot("delete-notice", deletion: true)
                    model.backup.target = appText("dashboardModel.deleting-site")
                    model.backup.progress = BackupProgress(operationID: UUID(), phase: .deletingSite, pass: 1, cancellable: false)
                    XCTAssertTrue(model.backup.cancellation.finish())
                    try render(BackupProgressView(model: model).padding().frame(width: 720, height: 480, alignment: .leading),
                               width: 720, height: 480, to: shots.appending(path: "delete-committed-" + suffix), dark: dark)
                    model.backup = BackupWorkspace()
                }
                model.deletion = DeletionDraft()
                try render(DashboardView(model: model), width: width, height: height,
                           to: shots.appending(path: "main-empty-" + suffix), dark: dark)
                model.backup.list(vault, rows: rows)
                try shot("backup-list")
                if !dark && size == "min" {
                    model.backup.failure = BackupRun(.init()).failure(LocalWebError(StoredMessage("preDelete.inUse", receipt.site)))
                    try shot("vault-in-use")
                    model.backup.entry = .file
                    model.backup.failure = BackupRun(.init()).failure(LocalWebError(StoredMessage("siteBackup.import-definer", "lw_studio")))
                    try shot("restore-definer")
                    var cleanup = BackupCleanup()
                    cleanup.retainedDatabase = "lw_studio"
                    cleanup.retainedAccount = "lw_studio"
                    let example = URL(fileURLWithPath: "/synthetic/LocalWeb", isDirectory: true)
                    cleanup.keep(example.appending(path: "config/db-studio.php"), ImportReviewChanged())
                    cleanup.keep(example.appending(path: "state/studio.json"), ImportReviewChanged())
                    let failure = BackupRun(.init()).failure(ImportReviewChanged())
                    model.backup.failure = failure
                    model.backup.result = BackupPresentation.cleanup(cleanup, reported: failure.safeDetail)
                    let displayed = model.backup.result.joined(separator: "\n")
                    XCTAssertFalse(displayed.contains(failure.safeDetail))
                    XCTAssertTrue(displayed.contains("db-studio.php") && displayed.contains("studio.json"))
                    try shot("rollback-retained")
                    cleanup.retainedAccount = nil
                    cleanup.unknownAccount = "lw_studio"
                    model.backup.result = BackupPresentation.cleanup(cleanup, reported: failure.safeDetail)
                    XCTAssertTrue(model.backup.result.contains(coreText("siteBackup.unknown-account", "lw_studio")))
                    try shot("rollback-unknown")
                    model.backup.result = []
                    let unsupported = StartBlocker.unrecognizedRegistration("#2")
                    model.backup.failure = BackupRun(.init()).failure(LocalWebError(unsupported.guidanceMessage))
                    try shot("unsupported-row")
                    model.backup.failure = nil
                }
                model.backup.entry = .file
                model.backup.restoring = receipt
                model.backup.importing.file = file
                model.backup.importing.target = proposal
                try shot("restore-external")
                model.backup.importing.requiresTrust = false
                try shot("restore")
                try shot("restore-focused")
                model.backup.importing.target = invalidTarget
                model.backup.importing.accept(.blocked(errors), revision: model.backup.importing.revision)
                try shot("restore-errors")
                model.backup.importing.file = networkFile
                model.backup.importing.target = moved
                model.backup.importing.accept(.blocked(limits), revision: model.backup.importing.revision)
                try shot("restore-multisite")
                model.backup = BackupWorkspace(entry: .vault(comparison.siteID))
                try shot("conflict-banner")
                model.backup.resolution = reviewScreen([])
                model.backup.earlier.matches = earlier
                model.backup.folder = vault.folder
                try shot("conflict-available")
                if !dark && size == "min" {
                    var unavailable = try XCTUnwrap(generations.first { $0.row.receipt != receipt })
                    unavailable.proposalFailure = coreText("backupFailure.candidateLimit")
                    model.backup.earlier.matches = [unavailable] + earlier
                    try shot("conflict-proposal")
                    model.backup.earlier.matches = earlier
                }
                model.backup.earlier.comparisonExpanded = true
                try shot("conflict-expanded")
                model.backup.earlier = EarlierBackups()
                model.backup.resolution = reviewScreen([.serviceUnavailable], risks: [.pendingDump, .unsaved])
                try shot("conflict-blocked")
                if !dark && size == "min" {
                    model.backup.earlier.matches = [RecreationBackup(row: try XCTUnwrap(rows.first), source: nil,
                                                                     change: .unknown, limits: [.unrecognized])]
                    try shot("conflict-unavailable")
                }
                model.backup = BackupWorkspace()
                model.backup.archives = ArchiveWorkspace(visible: true, entries: [entry])
                try shot("archives")
                if !dark && size == "min" {
                    model.backup.entry = .vault("different")
                    try shot("archives-filtered")
                    model.backup.entry = .vault(nil)
                }
                model.backup.archives.entries = []
                try shot("archives-empty")
                model.backup = BackupWorkspace()
                model.backup.operationID = progress.operationID
                model.backup.progress = progress
                model.backup.target = appText("backup.progress", site.id, BackupPresentation.phase(progress.phase))
                try shot("progress")
            }
        }
    }
}
