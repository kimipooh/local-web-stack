import Foundation
import LocalWebCore

enum BackupEntry: Equatable {
    case vault(String?), file, duplicate(String), recovery

    var title: String {
        switch self {
        case .vault(nil): appText("backup.all")
        case .vault: appText("backup.title")
        case .file: appText("backup.importTitle")
        case .duplicate: appText("backup.copyTitle")
        case .recovery: appText("backup.recovery")
        }
    }

    var site: String? {
        switch self {
        case .vault(let id): id
        case .duplicate(let id): id
        default: nil
        }
    }
}

enum BackupPresentation {
    static func date(_ value: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: value) else { return appText("backup.unknown") }
        return DataPresentation.date(date)
    }

    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return appText("backup.unknown") }
        return bytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
    }

    static func filename(_ site: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "\(site)-\(formatter.string(from: now)).lws"
    }

    static func phase(_ phase: BackupPhase) -> String { appText("backup.phase." + phase.rawValue) }

    static func journal(_ value: String?) -> String {
        switch value {
        case "switching-files": phase(.switchingFiles)
        case "switching-database": phase(.switchingDatabase)
        case "rolling-back": phase(.rollingBack)
        default: value.flatMap(BackupPhase.init(rawValue:)).map(phase) ?? appText("backup.unknown")
        }
    }

    static func action(_ action: BackupRecoveryAction) -> String {
        switch action {
        case .resume: appText("backup.resume")
        case .rollback: appText("backup.rollback")
        case .continueRollback: appText("backup.continue")
        case .finishChecked: appText("backup.finishChecked")
        case .finishUnchanged: appText("backup.finish")
        }
    }

    static func effect(_ effect: BackupEffect) -> String {
        switch effect {
        case .restored: appText("backup.restored")
        case .rolledBack: appText("backup.rolledBack")
        case .unchanged: appText("backup.unchanged")
        }
    }

    static func summary(_ row: BackupRow) -> String {
        appText("backup.summary", row.receipt.site, date(row.createdAt), size(row.size))
    }

    static func states(_ row: BackupRow) -> String {
        let purpose: String
        switch row.purpose {
        case "pre-delete": purpose = appText("backup.preDelete")
        case "manual": purpose = appText("backup.manual")
        case "pre-restore": purpose = appText("backup.before")
        default: purpose = appText("backup.unknown")
        }
        let pin = row.pinned.map { appText($0 ? "backup.pinned" : "backup.unpinned") }
        let frozen: String
        switch row.freeze {
        case .frozen: frozen = appText("backup.frozen")
        case .unfrozen: frozen = appText("backup.unfrozen")
        case .unknown: frozen = appText("backup.freezeUnknown")
        }
        return [purpose, appText("backup." + row.verification.rawValue),
                pin ?? appText("backup.pinUnknown"), frozen].joined(separator: " · ")
    }

    static func cleanup(_ result: BackupCleanup, reported: String? = nil) -> [String] {
        var lines: [String] = []
        func problem(_ status: BackupCleanup.Status) -> Bool { status == .pending || status == .failed }
        if problem(result.admission) || problem(result.sourceAdmission) { lines.append(appText("backup.admissionFailed")) }
        if problem(result.database) || problem(result.sourceDatabase) { lines.append(appText("backup.dbFailed")) }
        if problem(result.temporaryFile) { lines.append(appText("backup.tempFailed")) }
        if let url = result.retained, !result.leftovers.contains(where: { $0.path == url }) {
            lines.append(appText("backup.retained", url.path))
        }
        lines += result.retainedNames
        var shown = Set([reported].compactMap { $0 })
        for item in result.leftovers {
            let reason = shown.insert(item.message).inserted ? "\n" + item.message : ""
            lines.append(appText("backup.retained", item.path.path) + reason)
        }
        return lines
    }
}

extension BackupProgress {
    var fraction: Double? {
        if let bytes, let totalBytes, totalBytes > 0 { return Double(bytes) / Double(totalBytes) }
        if let count, let totalCount, totalCount > 0 { return Double(count) / Double(totalCount) }
        return nil
    }
}
