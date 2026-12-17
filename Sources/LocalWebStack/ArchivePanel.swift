import LocalWebCore
import SwiftUI

struct ArchivePanel: View {
    @ObservedObject var model: DashboardModel
    @State private var help = false
    private var state: ArchiveWorkspace { model.backup.archives }

    var body: some View {
        if help, let document = archiveHelp {
            Button(appText("archives.back")) { help = false }
            HelpWebView(document: document)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let entry = state.confirmation {
                        confirmation(entry)
                    } else if let entry = state.details {
                        Button(appText("archives.back")) { model.backup.archives.details = nil }
                        details(entry)
                    } else {
                        list
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var archiveHelp: URL? {
        guard let file = DashboardHelp.documentURL,
              var components = URLComponents(url: file, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = "archives"
        return components.url
    }

    @ViewBuilder private var list: some View {
        Text(appText("archives.local"))
        Text(appText("archives.note")).foregroundStyle(.secondary)
        WrappingRow(spacing: 8) {
            Button(appText("archives.help")) { help = true }.disabled(archiveHelp == nil)
            Button(appText("dashboardView.recheck-generations"), action: model.refreshArchives)
            if model.backup.entry.site != nil {
                Toggle(appText("archives.all"), isOn: $model.backup.archives.all)
            }
        }
        if let error = state.error {
            Label(error.localizedDescription, systemImage: error == .cancelled ? "info.circle" : "exclamationmark.triangle")
                .textSelection(.enabled)
        }
        ForEach(state.result.indices, id: \.self) { index in
            Text(verbatim: state.result[index]).textSelection(.enabled)
        }
        let rows = state.rows(for: model.backup.entry.site)
        if rows.isEmpty && state.error == nil {
            Text(appText(state.entries.isEmpty ? "archives.empty" : "archives.filtered")).font(.headline)
            Text(appText("archives.otherMac")).foregroundStyle(.secondary)
        }
        ForEach(rows) { entry in
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                        GridRow {
                            let name = model.archiveName(entry)
                            field("archives.name", name == entry.siteID ? name : name + " (" + entry.siteID + ")")
                            field("backup.creation", DataPresentation.short(entry.creationId?.uuidString))
                            if entry.legacySQL != nil { Text(appText("archives.unknownDate")) }
                            else { field("archives.date", DataPresentation.date(entry.createdAt)) }
                        }
                        GridRow {
                            field("sitePanels.database-name", entry.schema ?? DataPresentation.unknown)
                            field("archives.size", entry.sqlSize)
                            field("archives.purpose", entry.archiveReason)
                        }
                    }
                    legacy(entry)
                    field("archives.location", entry.relativeLocation)
                    field("archives.status", entry.archiveStatus)
                    WrappingRow(spacing: 8) {
                        Button(appText("archives.details")) { model.inspectArchive(entry, action: .details) }
                        Button(appText("archives.finder")) { model.inspectArchive(entry, action: .reveal) }
                        Button(appText("archives.export")) { model.chooseArchiveOutput(entry) }
                            .disabled(entry.exportBlock != nil)
                        Button(appText("archives.delete"), role: .destructive) { model.inspectArchive(entry, action: .delete) }
                            .disabled(entry.deletionBlock != nil)
                    }.controlSize(.small)
                    if let block = entry.deletionBlock {
                        Label(block.localizedDescription, systemImage: "lock").font(.callout)
                    }
                    if let block = entry.exportBlock, block != entry.deletionBlock {
                        Text(block.localizedDescription).font(.callout)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }
    }

    @ViewBuilder private func legacy(_ entry: LocalArchiveEntry) -> some View {
        if let facts = entry.legacySQL {
            if let date = facts.fileCreatedAt { Text(appText("archives.fileDate", DataPresentation.date(date))) }
            if facts.schemaSource == facts.creationSource {
                Text(facts.schemaSource.label).font(.callout)
            } else {
                Text(appText("backup.issue", appText("sitePanels.database-name"), facts.schemaSource.label))
                Text(appText("backup.issue", appText("backup.creation"), facts.creationSource.label))
            }
        }
    }

    private func field(_ key: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(appText(key)).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .fixedSize(horizontal: false, vertical: true).help(value).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func target(_ entry: LocalArchiveEntry) -> some View {
        Text(verbatim: model.archiveName(entry)).font(.headline).textSelection(.enabled)
        BackupValue("resolution.siteID", entry.siteID)
        BackupValue("archives.id", entry.archiveID.uuidString)
        Text(verbatim: state.locationText(entry.location)).textSelection(.enabled)
        if entry.legacySQL != nil {
            Text(appText("archives.unknownDate"))
            legacy(entry)
        } else {
            LabeledContent(appText("archives.date"), value: DataPresentation.date(entry.createdAt))
        }
        LabeledContent(appText("archives.size"), value: entry.exactSQLSize)
        LabeledContent(appText("archives.total"), value: appText("archives.bytes", String(entry.totalBytes)))
        LabeledContent(appText("archives.purpose"), value: entry.archiveReason)
        LabeledContent(appText("archives.status"), value: entry.archiveStatus)
    }

    @ViewBuilder private func confirmation(_ entry: LocalArchiveEntry) -> some View {
        Label(appText("archives.irreversible"), systemImage: "exclamationmark.triangle").font(.headline)
        target(entry)
        HStack {
            Spacer()
            Button(appText("archives.confirm"), role: .destructive, action: model.deleteArchive)
        }
    }

    @ViewBuilder private func details(_ entry: LocalArchiveEntry) -> some View {
        target(entry)
        let unknown = DataPresentation.unknown
        LabeledContent(appText("archives.kind"), value: entry.kind.label)
        LabeledContent(appText("archives.format"), value: entry.formatVersion.map(String.init) ?? unknown)
        LabeledContent(appText("archives.sealed"), value: DataPresentation.flag(entry.sealed))
        BackupValue("archives.operation", entry.operationID?.uuidString ?? unknown)
        BackupValue("backup.creation", entry.creationId?.uuidString ?? unknown)
        BackupValue("sitePanels.database-name", entry.schema ?? unknown)
        BackupValue("backup.generation", entry.appliedGeneration ?? unknown)
        LabeledContent(appText("resolution.unsaved"), value: DataPresentation.flag(entry.unsaved))
        LabeledContent(appText("resolution.pending"), value: DataPresentation.flag(entry.pending))
        if let reason = entry.deletionBlock { Text(reason.localizedDescription) }
        Text(appText("archives.members")).font(.headline)
        ForEach(entry.members, id: \.name) { member in
            Divider()
            Text(verbatim: member.name).textSelection(.enabled)
            Text(appText("archives.bytes", String(member.bytes)))
            if let role = member.role { BackupValue("archives.role", appText("archives.role." + role)) }
            BackupValue("archives.hash", member.sha256 ?? unknown)
        }
    }
}
