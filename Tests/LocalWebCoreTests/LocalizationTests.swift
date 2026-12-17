import Foundation
import XCTest
@testable import LocalWebCore
@testable import localweb

final class LocalizationTests: XCTestCase {
    func testStartBlockerKeysInBothLanguagesHaveNoArguments() throws {
        let cases: [StartBlocker] = [
            .busy, .socketPathTooLong, .interruptedResolution, .interruptedFullRestore, .interruptedRestore,
            .interruptedDeletion, .registrationChanged, .unreadableState, .missingLocalID,
            .missingSharedID, .legacyRegistration, .sameCreation, .unverifiedIdentity,
            .unknownOrigin, .databaseMismatch, .invalidConnection, .sharedDatabase,
            .invalidPending, .pendingDump, .syncIncomplete, .missingDump,
            .missingManifest, .incompleteGeneration, .invalidManifest, .corruptDump,
            .invalidHistory, .foreignGeneration, .noHead, .multipleHeads,
            .missingApplied, .differentCreations(local: UUID(), shared: UUID()), .unsaved, .pendingWhilePublished,
            .branchChoice, .saveFailure, .unknownSaveState, .published,
            .adminWrites, .unregisteredDatadir, .serviceUnavailable, .planChanged,
        ]
        let named: [StartBlocker] = [.unrecognizedRegistration("legacy-row"), .sharedFolder("legacy-row")]
        let expected = Set((cases + named).flatMap { [$0.key + ".label", $0.key + ".guidance"] })
        XCTAssertEqual(expected.count, (cases.count + named.count) * 2)
        for language in ["ja", "en"] {
            let bundle = try XCTUnwrap(Localization.resourceBundle(in: Localization.bundle, language: language))
            let file = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file),
                                                                             format: nil) as? [String: String])
            XCTAssertEqual(Set(table.keys.filter { $0.hasPrefix("startBlocker.") }), expected)
            Localization.$languageOverride.withValue(language) {
                for reason in named {
                    XCTAssertEqual(reason.label, table[reason.key + ".label"])
                    XCTAssertTrue(reason.guidance.contains("legacy-row"))
                    XCTAssertFalse(reason.guidance.contains("%"))
                }
                for reason in cases {
                    XCTAssertEqual(reason.label, table[reason.key + ".label"])
                    XCTAssertEqual(reason.guidance, table[reason.key + ".guidance"])
                    for text in [reason.label, reason.guidance] {
                        XCTAssertFalse(text.isEmpty)
                        XCTAssertFalse(text.contains("%"))
                    }
                }
            }
        }
    }

    func testLanguagePreferenceAndFallback() {
        XCTAssertEqual(Localization.selectLanguage(["fr-CA", "ja-JP", "en-US"]), "ja")
        XCTAssertEqual(Localization.selectLanguage(["en-GB", "ja"]), "en")
        XCTAssertEqual(Localization.selectLanguage(["zh-Hant", "fr"]), "en")
        XCTAssertEqual(Localization.selectLanguage(["fr-CA", "ja"]), "ja")
        XCTAssertEqual(Localization.selectLanguage([]), "en")
        XCTAssertEqual(Localization.$languageOverride.withValue("fr") { Localization.language }, "en")
    }

    func testCLIHelpLocalizesTextAndKeepsCommandSyntax() throws {
        let japanese = Localization.$languageOverride.withValue("ja") { CLI.help }
        let english = Localization.$languageOverride.withValue("en") { CLI.help }
        XCTAssertTrue(japanese.contains("CLI の出力言語は macOS"))
        XCTAssertTrue(english.contains("The CLI output language follows your macOS language preferences."))
        XCTAssertTrue(japanese.contains("db-status は照合状態・使用元・操作可否を表示します"))
        XCTAssertTrue(english.contains("db-status shows verification, users and permitted actions"))
        XCTAssertTrue(japanese.contains("拡張子は追加しません"))
        XCTAssertTrue(english.contains("No extension is added"))
        for help in [japanese, english] {
            XCTAssertTrue(help.contains("site-backup create --site S [--output FILE]"))
            XCTAssertTrue(help.contains("site-backup verify|check (--generation G | --from FILE)"))
            XCTAssertTrue(help.contains("site-backup restore --site S (--generation G | --resume | --rollback) --confirm-shared-files"))
            XCTAssertTrue(help.contains("db-admin db-status|db-start|db-stop [--target stack]"))
        }
        func syntax(_ help: String) -> [String] {
            help.split(separator: "\n")
                .filter { $0.hasPrefix("  ") && !$0.hasPrefix("    ") && !$0.hasPrefix("  --dry-run ") }
                .map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "<value>", options: .regularExpression) }
        }
        XCTAssertEqual(syntax(japanese), syntax(english))
        func options(_ help: String) throws -> [String] {
            let pattern = try NSRegularExpression(pattern: #"--[a-z][a-z-]*"#)
            return pattern.matches(in: help, range: NSRange(help.startIndex..., in: help)).compactMap {
                Range($0.range, in: help).map { String(help[$0]) }
            }
        }
        XCTAssertEqual(try options(japanese), try options(english))
    }

    @MainActor
    func testSavedErrorsFollowReaderLanguage() async throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }
        let stack = fixture.stack
        let state = stack.layout.state.appending(path: "demo.json")
        // A local state without a database in the current registration must be preserved.
        try encode(GenerationState(unsaved: true), to: state)
        let japanese = "未保存（作成 ID が一致しないか、ローカル DB・状態・保留中ダンプの由来を確認できません。ローカルデータを退避してください。旧版由来で共有世代がない場合は、確認のうえ明示的に引き継ぐこともできます）"
        let english = "Unsaved (The creation ID does not match, or the origin of the local database, state, or pending dump could not be verified. Archive the local data. If the data came from an older version and has no shared generation, you can review and explicitly adopt it)"
        for (writer, reader, expected) in [("en", "ja", japanese), ("ja", "en", english)] {
            try Localization.$languageOverride.withValue(writer) {
                XCTAssertThrowsError(try stack.save(site: "demo"))
            }
            let data = try Data(contentsOf: stack.publicationFile)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNotNil(record["errorMessages"])
            XCTAssertEqual((record["errors"] as? [String: String])?["demo"], japanese)
            let error = try Localization.$languageOverride.withValue(reader) {
                try stack.dashboard()?.sites.first?.saveFailure
            }
            XCTAssertEqual(error, expected)
            let status = try await Localization.$languageOverride.withValue(reader) { try await stack.status(detectedPHP: []) }
            XCTAssertEqual(status.sites.first?.error, expected)
            let json = try await Localization.$languageOverride.withValue(reader) {
                try await CLI.statusJSON(stack: stack, checkPages: false)
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            XCTAssertEqual(try decoder.decode(StackStatus.self, from: Data(json.utf8)).sites.first?.error, japanese)
        }
    }

    func testLegacySyncStatusBytesInBothLanguages() throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }
        let stack = fixture.stack
        let settings = try stack.settings()
        try encode([Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo",
                         php: "8.3", creationId: UUID())], to: settings.sites)
        try Data(#"{"sites":[],"errors":{"demo":"未保存（旧エラー）"}}"#.utf8).write(to: stack.publicationFile)
        // CLI prints one complete line per site, including the final LF.
        let expected = [
            "ja": "demo  ローカル世代: なし  共有先頭: なし  未保存の変更なし  未保存（旧エラー）\n",
            "en": "demo  Local generation: None  Shared heads: None  No unsaved changes  Unsaved (旧エラー)\n",
        ]
        for (language, output) in expected {
            let lines = try Localization.$languageOverride.withValue(language) { try stack.syncStatus() }
            XCTAssertEqual(Data(lines.map { $0 + "\n" }.joined().utf8), Data(output.utf8))
            XCTAssertNil(try stack.publicationState().saveFailed("demo"))
        }
    }

    func testLegacyAndUntranslatedErrorRecords() throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }
        let stack = fixture.stack
        try Data(#"{"sites":[],"errors":{"demo":"未保存（旧エラー）","other":"既存エラー"}}"#.utf8).write(to: stack.publicationFile)
        var state = try stack.publicationState()
        try Localization.$languageOverride.withValue("en") {
            XCTAssertNil(try stack.dashboard()?.sites.first?.saveFailure)
            XCTAssertNil(state.saveFailed("demo"))
            XCTAssertEqual(state.statusText("demo"), "Unsaved (旧エラー)")
            XCTAssertEqual(state.recordedError(for: "demo")?.display, "未保存（旧エラー）")
            XCTAssertEqual(state.recordedError(for: "other")?.display, "既存エラー")
        }
        state.setError(.text("external command output"), for: "demo")
        try encode(state, to: stack.publicationFile)
        let updated = try stack.publicationState()
        XCTAssertEqual(updated.recordedError(for: "demo")?.display, "external command output")
        XCTAssertEqual(updated.saveFailed("demo"), false)
    }

    @MainActor
    func testCoreStatusMessagesUseSelectedLanguage() async throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }

        for (language, expected) in [
            ("ja", "PHP 8.3 の FPM が見つかりません"),
            ("en", "PHP-FPM 8.3 was not found"),
        ] {
            let status = try await Localization.$languageOverride.withValue(language) {
                try await fixture.stack.status()
            }
            XCTAssertEqual(status.sites.first?.error, expected)
            XCTAssertEqual(status.services.first?.state.rawValue, "停止中")
        }
    }

    @MainActor
    func testCLIStatusJSONIsIndependentOfLanguage() async throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }

        func statusJSON(language: String) async throws -> [String: Any] {
            let json = try await Localization.$languageOverride.withValue(language) {
                try await CLI.statusJSON(stack: fixture.stack, checkPages: false)
            }
            let data = Data(json.utf8)
            var status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let services = try XCTUnwrap(status["services"] as? [[String: Any]])
            XCTAssertEqual(services.count, 3)
            status["services"] = try services.map { service in
                var stable = service
                let time = try XCTUnwrap(stable.removeValue(forKey: "checkedAt") as? String)
                XCTAssertNotNil(ISO8601DateFormatter().date(from: time))
                XCTAssertEqual(stable["state"] as? String, "停止中")
                return stable
            }
            return status
        }

        let japanese = try await statusJSON(language: "ja")
        let english = try await statusJSON(language: "en")
        XCTAssertEqual(japanese as NSDictionary, english as NSDictionary)
        let sites = try XCTUnwrap(english["sites"] as? [[String: Any]])
        XCTAssertEqual(sites.first?["id"] as? String, "demo")
        XCTAssertEqual(sites.first?["error"] as? String, "PHP 8.3 の FPM が見つかりません")
    }

    func testMAMPProgressUsesLocalizedLabelsAndStableRawValues() {
        XCTAssertEqual(MAMPSiteImportStage.dump.rawValue, "MAMP の DB をダンプ")
        XCTAssertEqual(Localization.$languageOverride.withValue("ja") { MAMPSiteImportStage.dump.progressLabel },
                       "MAMP の DB をダンプ…")
        XCTAssertEqual(Localization.$languageOverride.withValue("en") { MAMPSiteImportStage.dump.progressLabel },
                       "Dumping the MAMP database…")
    }

    @MainActor
    func testServiceErrorKeepsLocalizedArgumentsInItsRecord() async throws {
        let fixture = try makeStatusFixture()
        defer { try? removeIfPresent(fixture.root) }
        let error = LocalWebError(StoredMessage("stack.process-exited", "apache"))
        _ = Localization.$languageOverride.withValue("en") {
            fixture.stack.rollback([], failure: "apache", error: error)
        }
        for (language, expected) in [("ja", "apache のプロセスが終了しました"), ("en", "The apache process exited")] {
            let status = try await Localization.$languageOverride.withValue(language) {
                try await fixture.stack.status(detectedPHP: [])
            }
            XCTAssertEqual(status.services.first?.error, expected)
        }
    }

    private func makeStatusFixture() throws -> (root: URL, stack: LocalStack) {
        let root = fs.temporaryDirectory.appending(path: "lws-l10n-\(UUID().uuidString)")
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 18080, healthPort: 18079)
        do {
            let layout = stack.layout
            for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups] {
                try directory(folder)
            }
            try directory(settings.htdocs.appending(path: "demo"))
            try encode(settings, to: stack.layout.settings)
            try encode([Site(id: "demo", name: "日本語のサイト名", path: "demo", kind: .php, database: nil, php: "8.3")],
                       to: settings.sites)
            return (root, stack)
        } catch {
            try? removeIfPresent(root)
            throw error
        }
    }
}
