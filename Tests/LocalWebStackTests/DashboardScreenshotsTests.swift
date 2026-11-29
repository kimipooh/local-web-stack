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
        let date = Date(timeIntervalSince1970: 1_795_320_240)
        for count in [3, 10] {
            let model = try await makeModel(phpCount: count, date: date, under: output.deletingLastPathComponent())
            for (size, width, height) in [("default", 1040, 640), ("min", 800, 520)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "dashboard-php\(count)-\(size).png"))
                if count == 10 {
                    try render(DashboardView(model: model, showsAllPHP: true), width: width, height: height,
                               to: output.appending(path: "dashboard-php\(count)-expanded-\(size).png"))
                }
            }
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
        try render(SoftwareCheckPanel(report: report, checking: false, close: {}), width: 660, height: 435,
                   to: output.appending(path: "software-check.png"))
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
    private func makeModel(phpCount: Int, date: Date, under folder: URL) async throws -> DashboardModel {
        let root = folder.appending(path: "screens-fixture-\(UUID().uuidString)")
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 18080, healthPort: 18079)
        let site = Site(id: "wordpress", name: "WordPress", path: "wordpress", kind: .wordpress,
                        database: "lw_wordpress", php: "8.3")
        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups,
                       store.folder, settings.htdocs.appending(path: site.path)] {
            try directory(folder)
        }
        try encode(settings, to: stack.layout.settings)
        try encode([site], to: settings.sites)
        try save(#"{"sites":["wordpress"],"errors":{}}"#, to: stack.layout.run.appending(path: "publication.json"))
        let id = "ec160804-9bb7-49d6-9378-30f70446a001"
        try Data("fixture".utf8).write(to: store.archive(id))
        let digest = try fileDigest(store.archive(id))
        try encode(Generation(site: site.id, database: "lw_wordpress", id: id, parent: nil, sha256: digest.sha256,
                              size: digest.size, createdAt: date, host: "開発 Mac", product: "MariaDB", version: "11.8.10",
                              appVersion: LocalStack.version, complete: true), to: store.folder.appending(path: "\(id).json"))
        try store.write(GenerationState(generation: id, unsaved: true))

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
                let running = ["apache", "php-fpm-8.2", "php-fpm-8.3"].contains(service)
                return ServiceStatus(service: service, state: running ? .running : .stopped,
                                     alive: running, responding: running, pid: nil, checkedAt: date, error: nil)
            }
            return StackStatus(services: services, sites: [SiteStatus(id: site.id, php: "8.3", version: "8.3.12", error: nil)],
                               mode: .site, php: nil)
        })
        model.reloadPHP()
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.busy || model.status == nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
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
    private func render<V: View>(_ content: V, width: Int, height: Int, to output: URL) throws {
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
        window.setContentSize(rect.size)
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output)
        window.close()
    }
}
