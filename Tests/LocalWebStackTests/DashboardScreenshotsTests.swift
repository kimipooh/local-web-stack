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
        let fixtures = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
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
            for (width, height) in [(800, 520), (1040, 640), (1040, 1000)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "db-admin-\(state)-\(width)x\(height).png"))
            }
        }
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .stopped)
        try capture("stopped")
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
                              size: digest.size, createdAt: date, host: "Fixture", product: "MariaDB", version: "11.8.10",
                              appVersion: LocalStack.version, complete: true), to: store.folder.appending(path: "\(id).json"))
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
        let model = DashboardModel(stack: stack, readStatus: { _ in
            let services = (["apache", "mariadb"] + series.map { "php-fpm-\($0)" }).map { service in
                let running = published && (["apache", "php-fpm-8.2", "php-fpm-8.3"].contains(service) || (site.kind == .php && service == "mariadb"))
                return ServiceStatus(service: service, state: running ? .running : .stopped,
                                     alive: running, responding: running, pid: nil, checkedAt: date, error: nil)
            }
            return StackStatus(services: services, sites: [SiteStatus(id: site.id, php: "8.3", version: "8.3.12", error: nil)],
                               mode: .site, php: nil)
        }, readDatabaseObservation: { stack, target in
            // Keep the fixture in step with the service tiles. Runtime ownership is tested separately.
            let running = published && site.kind == .php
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
                                 measureSiteArea: Bool = false) throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingView(rootView: content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.locale, AppLocalization.locale)
            .environment(\.colorScheme, .light))
        window.contentView = hosting
        defer { window.close() }
        window.setContentSize(rect.size)
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        // Let the geometry change update the scroll viewport before measuring or drawing.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if measureSiteArea {
            func firstView<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
                if let view = view as? T, matches(view) { return view }
                for child in view.subviews {
                    if let match = firstView(type, in: child, where: matches) { return match }
                }
                return nil
            }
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
