import Foundation
import LocalWebCore

struct StartPresentation {
    let blocker: StartBlocker
    let secondary: [StartBlocker]
    let canAdopt: Bool
    let canArchive: Bool
    let retryPending: Bool

    init?(_ site: DashboardSite) {
        guard let blocker = site.startBlocker else { return nil }
        self.blocker = blocker
        secondary = site.secondaryBlockers
        canAdopt = site.canAdoptLocalData
        canArchive = site.canArchiveLocalData
        retryPending = blocker == .pendingDump && secondary == [.missingManifest] && site.generations?.canRetryPending == true
    }

    var mismatch: Bool {
        if case .differentCreations = blocker { return true }
        return false
    }

    var label: String { blocker.label }
    var title: String { mismatch ? appText("resolution.banner") : label }
    var guidance: String { blocker.guidance }
    var startText: String {
        mismatch ? appText("resolution.cannotStart") : appText("resolution.blocked", blocker.label)
    }

    // Unsaved changes and a pending dump are risks for B. Only the active
    // review can prove that A may preserve them. Never offer B on this basis.
    var canReview: Bool {
        mismatch && secondary.allSatisfy { $0 == .unsaved || $0 == .pendingDump || $0 == .unknownSaveState }
    }

    var allowsAdoption: Bool { secondary.isEmpty && !mismatch && canAdopt }
    var allowsArchive: Bool { secondary.isEmpty && canArchive && blocker != .interruptedResolution }
    var allowsBranch: Bool { secondary.isEmpty && blocker == .multipleHeads }
    var allowsSave: Bool {
        secondary.isEmpty && [.unsaved, .pendingDump, .saveFailure, .pendingWhilePublished, .serviceUnavailable].contains(blocker)
    }
    var allowsRestore: Bool {
        guard secondary.isEmpty else { return false }
        switch blocker {
        case .unsaved, .missingApplied, .missingManifest, .invalidManifest, .incompleteGeneration,
             .missingDump, .syncIncomplete, .corruptDump, .invalidHistory: return true
        default: return false
        }
    }
}

enum ResolutionGuidance {
    static func warnings(archive: [StartBlocker], delete: [StartBlocker]) -> [String] {
        var seen = Set<String>()
        return [("resolution.bothBlocked", archive), ("resolution.deleteBlocked", delete)].compactMap { key, reasons in
            let lines = reasons.map(\.guidance).filter { seen.insert($0).inserted }
            return lines.isEmpty ? nil : appText(key, lines.joined(separator: "\n"))
        }
    }

    static func restoreReason(_ blocked: RecreationBackup) -> String {
        blocked.proposalFailure ?? blocked.limits.first?.message
            ?? appText("resolution.unusable", appText("backup." + blocked.row.verification.rawValue))
    }

    static func unavailableRestore(_ state: EarlierBackups) -> String {
        let reason: String
        if state.needsPermission {
            reason = appText("backup.sharedConfirm")
        } else if let blocked = state.matches.first {
            reason = restoreReason(blocked)
        } else {
            reason = state.error ?? appText("backup.noFull")
        }
        return appText("resolution.restoreBlocked", reason)
    }
}

enum DataPresentation {
    static var unknown: String { appText("backup.unknown") }

    static func flag(_ value: Bool?) -> String {
        value.map { appText($0 ? "resolution.yes" : "resolution.no") } ?? unknown
    }

    static func short(_ id: String?) -> String {
        id.map { String($0.prefix(8)) } ?? unknown
    }

    static func date(_ value: Date?) -> String {
        guard let value else { return unknown }
        return value.formatted(Date.FormatStyle(date: .numeric, time: .shortened).locale(AppLocalization.locale))
    }

    static func phase(_ phase: ResolutionProgress) -> String {
        appText("resolution.progress." + phase.rawValue)
    }

    static func action(_ action: ResolutionAction) -> String {
        switch action {
        case .closeRecord, .restoreAndStart, .start, .keepCopyAndClose:
            appText("resolution.action." + action.rawValue)
        default: action.label
        }
    }
}

struct ResolutionOutcome {
    let site: String
    let started: Bool
    let restored: Bool
    let oldDB: Bool?
    let sql: URL?
    let sqlVerified: Bool?
    let failure: ResolutionFailure?
    let closed: Bool
    let removed: Bool

    init(site: String, result: Result<ResolutionResult, ResolutionFailure>, choice: ResolutionChoice?,
         action: ResolutionAction? = nil) {
        self.site = site
        switch result {
        case .success(let value):
            started = value.started
            restored = value.newDBRestored
            sql = value.archiveSQL
            sqlVerified = value.sqlVerified
            failure = nil
            closed = !started || action == .closeRecord || action == .keepCopyAndClose
            oldDB = !started && !restored
            removed = action == nil && choice == .deleteAndUseNew && started && sql == nil
        case .failure(let error):
            started = error.started
            restored = error.newDBRestored
            sql = error.archiveSQL
            sqlVerified = error.sqlVerified
            oldDB = error.oldDBPresent
            failure = error
            closed = false
            removed = false
        }
    }

    var title: String {
        if let failure {
            if failure.kind == .removeCopy, let sql { return appText("resolution.copyFailed", sql.path) }
            return failure.kind.message
        }
        return appText(closed ? "resolution.closed" : "resolution.started")
    }

    var usable: String {
        if failure != nil || closed && started { return appText("resolution.currentUnknown") }
        if started { return appText("resolution.usable") }
        if restored { return appText("resolution.restoredOnly") }
        if oldDB == true { return appText("resolution.oldKept") }
        return appText("resolution.inspect")
    }

    static func retiring(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent.hasPrefix(".retiring-")
    }
}
