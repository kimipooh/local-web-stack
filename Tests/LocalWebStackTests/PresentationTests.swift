import AppKit
import LocalWebCore
import XCTest
@testable import LocalWebStack

final class PresentationTests: XCTestCase {
    func testStopLabelsInBothLanguages() {
        for (language, stop, save) in [("ja", "停止", "停止してDBを保存"), ("en", "Stop", "Stop and Save Database")] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(LaunchPresentation.stop(savesDatabase: false), stop)
                XCTAssertEqual(LaunchPresentation.stop(savesDatabase: true), save)
            }
        }
    }

    @MainActor
    func testApplicationMenuSettingsInBothLanguages() {
        for (language, about, settings, quit) in [
            ("ja", "Local Web Stack について", "設定…", "Local Web Stack を終了"),
            ("en", "About Local Web Stack", "Settings…", "Quit Local Web Stack"),
        ] {
            Localization.$languageOverride.withValue(language) {
                let menu = ApplicationDelegate.makeApplicationMenu(target: nil)
                let items = menu.items.filter { !$0.isHidden }
                XCTAssertEqual(menu.title, "Local Web Stack")
                XCTAssertEqual(items.map { $0.isSeparatorItem ? "" : $0.title }, [about, "", settings, "", quit])
                let settingsItem = items.first { $0.title == settings }
                XCTAssertEqual(settingsItem?.keyEquivalent, ",")
                XCTAssertEqual(settingsItem?.keyEquivalentModifierMask, .command)
                XCTAssertEqual(settingsItem?.action, NSSelectorFromString("showSettings"))
                let hide = menu.items.first { $0.action == NSSelectorFromString("hide:") }
                XCTAssertEqual(hide?.keyEquivalent, "h")
                XCTAssertEqual(hide?.keyEquivalentModifierMask, .command)
                XCTAssertEqual(hide?.allowsKeyEquivalentWhenHidden, true)
            }
        }
    }

    @MainActor
    func testDevelopmentUsesSwiftPMTranslationsAndHelp() throws {
        XCTAssertEqual(AppLocalization.bundle.bundleURL.lastPathComponent, "LocalWebStack_LocalWebStack.bundle")
        for (language, helpLabel) in [("ja", "ヘルプ"), ("en", "Help"), ("fr", "Help")] {
            try Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(appText("application.help"), helpLabel)
                let help = try XCTUnwrap(DashboardHelp.documentURL)
                XCTAssertEqual(help.deletingLastPathComponent().lastPathComponent,
                               (language == "ja" ? "ja" : "en") + ".lproj")
            }
        }
    }

    func testPackagedResourcesComeFromAppBundle() throws {
        let app = FileManager.default.temporaryDirectory.appending(path: "lws-\(UUID()).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let contents = app.appending(path: "Contents")
        let resources = contents.appending(path: "Resources")
        for (language, label) in [("ja", "配布版ヘルプ"), ("en", "Packaged help")] {
            let localized = resources.appending(path: "\(language).lproj")
            try FileManager.default.createDirectory(at: localized, withIntermediateDirectories: true)
            try "\"application.help\" = \"\(label)\";".write(
                to: localized.appending(path: "Localizable.strings"), atomically: true, encoding: .utf8)
        }
        let help = resources.appending(path: "en.lproj/index.html")
        try "<html lang=\"en\">".write(to: help, atomically: true, encoding: .utf8)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en", "LWSReleaseTag": "0.9.1"],
            format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))

        let main = try XCTUnwrap(Bundle(url: app))
        let bundle = AppLocalization.resourceBundle(in: main)
        XCTAssertTrue(bundle === main)
        try Localization.$languageOverride.withValue("ja") {
            XCTAssertEqual(Localization.text("application.help", in: bundle, arguments: []), "配布版ヘルプ")
            let document = try XCTUnwrap(DashboardHelp.documentURL(in: bundle))
            XCTAssertEqual(document.standardizedFileURL, help.standardizedFileURL)
        }
        Localization.$languageOverride.withValue("en") {
            XCTAssertEqual(Localization.text("application.help", in: bundle, arguments: []), "Packaged help")
        }
    }

    func testQuitWaitsForSaveAndCanCancelRetryOrConfirmDiscard() {
        var state = QuitState.idle
        XCTAssertEqual(state.terminationRequest, .begin)
        XCTAssertTrue(state.request())
        XCTAssertEqual(state, .preparing)
        XCTAssertEqual(state.progressLabel, appText("dashboardModel.preparing-to-quit"))
        XCTAssertFalse(state.request())
        XCTAssertEqual(state.terminationRequest, .waitForReply)
        state.show(.saving("Demo PHP"))
        XCTAssertEqual(state.progressLabel, appText("dashboardModel.saving-before-quit"))
        state.fail()
        XCTAssertEqual(state, .failed)
        XCTAssertEqual(state.terminationRequest, .waitForReply)
        XCTAssertNil(state.progressLabel)
        state.retry()
        XCTAssertEqual(state, .preparing)
        state.show(.stopping)
        XCTAssertEqual(state.progressLabel, appText("dashboardModel.stopping-services"))
        state.fail()
        state.confirmDiscard()
        XCTAssertEqual(state, .confirmingDiscard)
        state.cancel()
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(state.terminationRequest, .begin)
        XCTAssertTrue(state.request())
        state.fail()
        state.confirmDiscard()
        state.discard()
        XCTAssertEqual(state, .stopping)
        state.showingSaveReport()
        XCTAssertEqual(state.terminationRequest, .waitForReply)
        XCTAssertNil(state.progressLabel)
        state.finish()
        XCTAssertEqual(state, .finished)
        XCTAssertEqual(state.terminationRequest, .terminate)
        XCTAssertFalse(state.request())
    }

    func testSiteErrorDoesNotChangeApacheState() {
        XCTAssertEqual(SitePresentation.publication(published: true, apache: .running, error: "HTTP 500"), "要確認")
        XCTAssertEqual(SitePresentation.publication(published: true, apache: .running, error: nil), "公開中")
        XCTAssertEqual(SitePresentation.publication(published: false, apache: .running, error: nil), "停止中")
    }

    func testServiceLabelsUseRecordedStateAndPreferLiveTransition() {
        XCTAssertEqual(ServicePresentation.label(state: .stopped), "停止中")
        XCTAssertEqual(ServicePresentation.label(state: .starting), "起動中")
        XCTAssertEqual(ServicePresentation.label(state: .running), "稼働中")
        XCTAssertEqual(ServicePresentation.label(state: .unresponsive), "応答なし")
        XCTAssertEqual(ServicePresentation.label(state: .failed), "起動失敗")
        XCTAssertEqual(ServicePresentation.label(state: .stopping), "停止処理中")
        XCTAssertEqual(ServicePresentation.label(state: .running, transition: .stopping), "停止処理中")
        XCTAssertEqual(ServicePresentation.label(state: nil), "確認中")
        XCTAssertEqual(ServicePresentation.label(state: nil, failed: true), "取得失敗")
    }

    func testDirtySiteCanHaveNewGenerationAndFailedPendingSave() {
        XCTAssertEqual(SitePresentation.generationLabels(
            usesDatabase: true, saving: false, failed: true, unsaved: true, saved: true,
            pending: true, newer: true, branched: false, hasIssues: true),
            ["保存失敗", "未保存", "未完了の世代・履歴を確認", "新しい世代あり"])
        XCTAssertEqual(SitePresentation.generationLabels(
            usesDatabase: true, saving: true, failed: true, unsaved: true, saved: true,
            pending: true, newer: true, branched: false, hasIssues: true), ["保存中"])
    }
}
