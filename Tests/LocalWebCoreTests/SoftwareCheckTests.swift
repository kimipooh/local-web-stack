import Foundation
import XCTest
@testable import LocalWebCore

final class SoftwareCheckTests: XCTestCase {
    func testServiceVersionsUseConfiguredBinariesWhileStopped() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let prefix = root.appending(path: "brew")
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: prefix,
                                sitePort: 18080, healthPort: 18079)
        try directory(stack.layout.config)
        try encode(settings, to: stack.layout.settings)
        XCTAssertEqual(stack.serviceVersions(), ["apache": .missing, "mariadb": .missing])

        let maria = settings.maria.appending(path: "bin/mariadbd")
        try makeExecutable(settings.httpd, "printf 'Server version: Apache/2.4.71 (Unix)\\nServer built: 2026\\n'")
        try makeExecutable(maria, "printf 'mariadbd  Ver 11.8.10-MariaDB for osx10.23 on arm64 (Homebrew)\\n'")
        XCTAssertEqual(stack.serviceVersions(), ["apache": .installed("2.4.71"), "mariadb": .installed("11.8.10")])

        try makeExecutable(settings.httpd, "echo 'unrecognized Apache output'")
        try makeExecutable(maria, "echo 'mariadbd  Ver 11.8.10-MariaDB'; exit 1")
        XCTAssertEqual(stack.serviceVersions(), ["apache": .unavailable, "mariadb": .unavailable])
    }

    func testRequiredSoftwareUsesRegisteredSitesAndHtdocsSelection() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let prefix = root.appending(path: "brew")
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: prefix,
                                sitePort: 18080, healthPort: 18079)
        try directory(stack.layout.config)
        try encode(settings, to: stack.layout.settings)
        let empty = stack.checkSoftware(sites: [], htdocsPHP: nil, php: []).report
        XCTAssertEqual(empty.items.map(\.required), [true, true, false])
        XCTAssertEqual(empty.items.last?.command, "brew install mariadb@11.8")

        let wordpress = DashboardSite(id: "wp", name: "wordpress", php: "8.3", usesDatabase: true,
                                      url: URL(string: "http://localhost:18080/wordpress/")!,
                                      published: false, generations: nil, lastError: nil)
        let items = stack.checkSoftware(sites: [wordpress], htdocsPHP: "8.4", php: []).report.items
        XCTAssertEqual(items.map(\.required), [true, true, true, true, true])
        XCTAssertEqual(items[2].reasons, ["wordpress が DB を使用"])
        XCTAssertEqual(items[3].reasons, ["wordpress が使用"])
        XCTAssertEqual(items[4].reasons, ["「Apache＋PHP」で選択"])
        XCTAssertEqual(items[4].command, "brew install php@8.4")
        XCTAssertFalse(items.contains { $0.updateKnown })
    }

    func testHomebrewCandidatesAndMalformedMetadata() throws {
        let data = Data(#"{"formulae":[{"name":"httpd","versions":{"stable":"2.4.71"},"revision":1}]}"#.utf8)
        let versions = try XCTUnwrap(BrewFormulaInfo.versions(from: data))
        let item = SoftwareCheck.Item.assess(name: "Apache", formula: "httpd", reasons: ["配信"],
                                            installed: .installed("2.4.71"), packageVersion: "2.4.71",
                                            candidate: versions["httpd"])
        XCTAssertTrue(item.updateKnown)
        XCTAssertEqual(item.update, "2.4.71_1")
        XCTAssertEqual(item.command, "brew upgrade httpd")

        let malformed = BrewFormulaInfo.versions(from: Data(#"{"formulae":[{"name":"httpd"}]}"#.utf8))
        XCTAssertNil(malformed)
        let unknown = SoftwareCheck.Item.assess(name: "Apache", formula: "httpd", reasons: ["配信"],
                                               installed: .installed("2.4.71"), packageVersion: "2.4.71",
                                               candidate: malformed?["httpd"])
        XCTAssertFalse(unknown.updateKnown)
        XCTAssertNil(unknown.update)
        XCTAssertNil(unknown.command)
    }

    func testHomebrewFreshnessBoundaryIsSevenDays() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let boundary = now - 7 * 24 * 60 * 60
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(boundary, now: now), .stale(boundary))
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(boundary + 1, now: now), .recent(boundary + 1))
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(nil, now: now), .unknown)
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(now + 1, now: now), .unknown)
    }

    private func makeExecutable(_ url: URL, _ script: String) throws {
        try directory(url.deletingLastPathComponent())
        try save("#!/bin/sh\n" + script + "\n", to: url)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
