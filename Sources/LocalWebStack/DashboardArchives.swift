import AppKit
import LocalWebCore

struct ArchiveWorkspace {
    var visible = false
    var entries: [LocalArchiveEntry] = []
    var all = false
    var details: LocalArchiveEntry?
    var confirmation: LocalArchiveEntry?
    var locationText: (URL) -> String = { $0.path }
    var error: LocalArchiveError?
    var result: [String] = []
    var exporting = false
    var bytes: (copied: UInt64, total: UInt64)?

    func rows(for site: String?) -> [LocalArchiveEntry] {
        guard let site else { return entries }
        let matching = entries.filter { $0.siteID == site }
        return all ? matching + entries.filter { $0.siteID != site } : matching
    }

    mutating func record(_ deletion: LocalArchiveDeletion) {
        switch deletion {
        case .deleted:
            result = [appText("archives.deleted")]
        case .stopped(let reason, let url, let removed, let remaining):
            error = reason
            func list(_ names: [String]) -> String {
                names.isEmpty ? appText("dashboardView.none") : names.joined(separator: Localization.listSeparator)
            }
            result = [url.path, appText("archives.removed", list(removed)),
                      appText("archives.remaining", remaining.map(list) ?? DataPresentation.unknown)]
        }
    }
}

extension LocalArchiveEntry {
    var archiveReason: String {
        switch kind {
        case .legacy: appText("archives.legacy")
        case .deletedSQL, .interruptedRemoval: kind.label
        case .detached: purpose?.label ?? DataPresentation.unknown
        }
    }

    var archiveStatus: String { integrity == .legacy ? appText("archives.legacy") : integrity.label }
    var relativeLocation: String { location.deletingLastPathComponent().lastPathComponent + "/" + id }
    var deletionBlock: LocalArchiveError? { protection ?? (integrity == .mismatch ? .invalid : nil) }
    var exportBlock: LocalArchiveError? {
        if integrity == .mismatch { return .invalid }
        return sqlBytes == nil ? .noSQL : nil
    }

    var sqlSize: String {
        guard let sqlBytes else { return DataPresentation.unknown }
        return BackupPresentation.size(Int64(clamping: sqlBytes))
    }

    var exactSQLSize: String { sqlBytes.map { appText("archives.bytes", String($0)) } ?? DataPresentation.unknown }
}

extension DashboardModel {
    func openArchives() {
        guard canOpenBackup else { return }
        backup = BackupWorkspace(entry: .vault(nil))
        panel = .backup
        selectArchives(true)
    }

    func selectArchives(_ show: Bool) {
        guard panel == .backup, !busy, backupPicker == nil, case .vault = backup.entry,
              backup.resolution == nil, backup.prompt == nil, backup.archives.confirmation == nil else { return }
        if show {
            backup.archives.visible = true
            refreshArchives()
        } else if configuration != nil {
            backup.archives.visible = false
            if backup.folder == nil { requestBackup(.destination(nil)) }
        }
    }

    func archiveName(_ entry: LocalArchiveEntry) -> String {
        // Never attach the replacement's display name to the earlier creation.
        guard let creation = entry.creationId, let site = configuration?.sites.first(where: {
            $0.id == entry.siteID && $0.backupReview?.creationId == creation
        }) else { return entry.siteID }
        return site.name
    }

    private var canManageArchives: Bool {
        panel == .backup && backup.archives.visible && !busy && backupPicker == nil && backup.archives.confirmation == nil
    }

    func refreshArchives() {
        guard canManageArchives else { return }
        backup.archives = ArchiveWorkspace(visible: true, all: backup.archives.all)
        startBackupWork(target: appText("archives.title"), phase: BackupPresentation.phase(.listing)) { model in
            await model.loadArchives()
        }
    }

    private func loadArchives() async {
        do {
            backup.archives.entries = try await Task.detached { [stack] in try stack.listLocalArchives() }.value
        } catch {
            backup.archives.entries = []
            if backup.archives.error == nil { backup.archives.error = error as? LocalArchiveError ?? .io }
        }
    }

    enum ArchiveAction { case details, reveal, delete }

    func inspectArchive(_ entry: LocalArchiveEntry, action: ArchiveAction) {
        guard canManageArchives, action != .delete || entry.deletionBlock == nil else { return }
        backup.archives.error = nil
        backup.archives.result = []
        startBackupWork(target: entry.siteID, phase: BackupPresentation.phase(.reading)) { model in
            do {
                let checked = try await Task.detached { [stack = model.stack] in
                    try stack.inspectLocalArchive(entry)
                }.value
                guard model.quitState == .idle else { return }
                if let index = model.backup.archives.entries.firstIndex(where: { $0.id == checked.id }) {
                    model.backup.archives.entries[index] = checked
                }
                switch action {
                case .details: model.backup.archives.details = checked
                case .reveal: NSWorkspace.shared.activateFileViewerSelecting([checked.location])
                case .delete:
                    if let reason = checked.deletionBlock { model.backup.archives.error = reason }
                    else { model.backup.archives.confirmation = checked }
                }
            } catch { model.backup.archives.error = error as? LocalArchiveError ?? .io }
        }
    }

    func revealResolutionArchive(_ sql: URL) {
        guard !busy, panel == .backup, case .outcome(let outcome) = backup.resolution, outcome.sql == sql else { return }
        backup.archives.error = nil
        startBackupWork(target: outcome.site, phase: BackupPresentation.phase(.reading)) { model in
            do {
                let checked = try await Task.detached { [stack = model.stack] in
                    guard let entry = try stack.listLocalArchives().first(where: {
                        $0.location.appending(path: "database.sql").path == sql.path && $0.siteID == outcome.site
                            && $0.kind == .detached && $0.integrity == .verified && $0.sqlBytes != nil
                    }) else { throw LocalArchiveError.changed }
                    return try stack.inspectLocalArchive(entry)
                }.value
                guard model.quitState == .idle else { return }
                NSWorkspace.shared.activateFileViewerSelecting([checked.location])
            } catch { model.backup.archives.error = error as? LocalArchiveError ?? .io }
        }
    }

    func deleteArchive() {
        guard !busy, panel == .backup, backupPicker == nil, backup.archives.visible,
              let entry = backup.archives.confirmation, entry.deletionBlock == nil else { return }
        backup.archives.confirmation = nil
        backup.archives.details = nil
        startBackupWork(target: entry.siteID, phase: BackupPresentation.phase(.deleting)) { model in
            let result = await Task.detached { [stack = model.stack] in
                stack.deleteLocalArchive(entry, confirmed: true)
            }.value
            model.backup.archives.record(result)
            if case .stopped = result { model.backup.needsAttention = true }
            if model.backup.archives.error != .busy { await model.loadArchives() }
        }
    }

    func chooseArchiveOutput(_ entry: LocalArchiveEntry) {
        guard canManageArchives, entry.exportBlock == nil else { return }
        let picker = NSSavePanel()
        picker.nameFieldStringValue = "\(entry.siteID)-\(entry.archiveID).sql"
        picker.message = appText("archives.newFile")
        pick(picker) { self.exportArchive(entry, to: $0) }
    }

    func exportArchive(_ entry: LocalArchiveEntry, to url: URL) {
        guard canManageArchives, entry.exportBlock == nil else { return }
        backup.archives.result = []
        backup.archives.error = nil
        backup.archives.details = nil
        let destination: LocalArchiveDestination
        do { destination = try LocalArchiveDestination(url) }
        catch { backup.archives.error = error as? LocalArchiveError ?? .destination; return }
        backup.archives.exporting = true
        backup.archives.bytes = nil
        startBackupWork(target: entry.siteID, phase: BackupPresentation.phase(.copying)) { model in
            let operation = model.backup.operationID
            let cancellation = model.backup.cancellation
            let (events, sink) = AsyncStream.makeStream(of: (UInt64, UInt64).self, bufferingPolicy: .bufferingNewest(1))
            let worker = Task.detached(priority: .userInitiated) { [stack = model.stack] in
                defer { sink.finish() }
                try stack.exportArchiveSQL(entry, to: destination, progress: { sink.yield(($0, $1)) },
                                           cancel: { cancellation.cancelled })
            }
            for await event in events where model.backup.operationID == operation {
                model.backup.archives.bytes = event
            }
            do {
                try await worker.value
                model.backup.archives.result = [appText("backup.written", url.path)]
            } catch {
                let failure = error as? LocalArchiveError ?? .io
                model.backup.archives.error = failure
                model.backup.needsAttention = failure != .cancelled
            }
            model.backup.archives.exporting = false
        }
    }
}
