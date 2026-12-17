import LocalWebCore
import SwiftUI

struct SiteImportPanel: View {
    @ObservedObject var model: DashboardModel
    private var draft: BackupImportDraft { model.backup.importing }
    private var restoring: Bool { model.backup.restoring != nil }
    private var copying: Bool { model.backup.entry != .file }

    var body: some View {
        if let created = model.backup.created {
            Text(appText("backup.created", created.id)).font(.headline)
            BackupValue("backup.url", created.url)
            BackupValue("backup.creation", created.creationId.uuidString)
            notes(created.notices)
            if model.backup.selectionFailed {
                Text(appText("backup.notSelected")).foregroundStyle(.orange)
                Button(appText("dashboardView.reload-sites")) { model.requestBackup(.reselect(created)) }
            } else {
                Text(appText("backup.next", appText("dashboardView.start"), appText("dashboardView.open-site")))
            }
        } else {
            if !copying {
                Text(appText(restoring ? "backup.vaultWarning" : "backup.trustWarning"))
                if !restoring {
                    Button(appText("backup.chooseFile"), action: model.chooseBackupFile)
                } else if draft.file == nil, let receipt = model.backup.restoring {
                    Button(appText("application.retry")) { model.restoreAsNew(receipt) }
                }
                if let file = draft.file {
                    if !restoring { BackupValue("backup.verified", file.file.path) }
                    Text(appText("backup.fileDate", BackupPresentation.date(file.createdAt), file.generation.uuidString))
                        .font(.callout).textSelection(.enabled)
                    if draft.requiresTrust {
                        Toggle(appText(restoring ? "backup.trustVault" : "backup.trust"), isOn: $model.backup.importing.trusted)
                    }
                }
            }
            if let source = draft.source {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(appText("backup.source")).font(.headline)
                        Text(source.name.isEmpty ? source.original.id : source.name).textSelection(.enabled)
                        BackupValue("backup.id", source.original.id)
                        BackupValue("backup.path", source.original.path)
                        LabeledContent(appText("backup.php"), value: source.php ?? appText("dashboardView.static-site"))
                        if let schema = source.original.schema {
                            BackupValue("backup.database", schema)
                        } else {
                            Text(appText("dashboardView.no-database")).foregroundStyle(.secondary)
                        }
                        if let version = source.databaseVersion { LabeledContent(appText("backup.version"), value: version) }
                        if let port = source.port { LabeledContent(appText("backup.port"), value: String(port)) }
                    }.frame(maxWidth: .infinity, alignment: .topLeading)
                    Divider()
                    if !copying || draft.preview?.target != nil {
                        fields(source).frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }.fixedSize(horizontal: false, vertical: true)
                if let network = source.network {
                    BackupValue("backup.network", network.url)
                    Text(appText("backup.whole", String(network.siteCount)))
                    if network.subdomain { Text(BackupImportNotice.subdomains.message) }
                }
                if source.singleFile { Text(appText("backup.single")) }
                switch source.kind {
                case .staticSite: Text(appText("backup.static"))
                case .php: Text(appText(source.hasDatabase ? "backup.managed" : "backup.external"))
                case .wordpress:
                    if !restoring || source.network == nil { Text(appText("backup.wp")) }
                }
                if let session = draft.session {
                    Text(appText("backup.snapshot", BackupPresentation.date(session.createdAt)))
                    BackupValue("backup.temporary", session.temporaryVault.path)
                } else if let preview = draft.preview {
                    notes(preview.notices)
                    if preview.target == nil || preview.target == draft.target { issues(preview.refusals) }
                }
                if !copying || draft.preview?.target != nil {
                    planning
                }
            } else if copying, let id = model.backup.entry.site {
                if let preview = draft.preview { issues(preview.refusals) }
                Button(appText("application.retry")) { model.requestBackup(.perform(.previewDuplicate(id))) }
            }
        }
    }

    private func fields(_ source: BackupSource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(appText("backup.target")).font(.headline)
            if restoring {
                input("resolution.name", $model.backup.importing.name)
                inline([.name])
            }
            input("backup.id", $model.backup.importing.target.id)
            inline([.id, .state, .connection, .history])
            input(source.singleFile ? "backup.filename" : "backup.path", $model.backup.importing.target.path)
            inline([.path, .destination, .multisiteURL])
            if source.hasDatabase {
                input("backup.database", Binding(get: { draft.target.schema ?? "" },
                    set: { model.backup.importing.target.schema = $0 }))
                inline([.schema])
            }
            if restoring && source.kind != .staticSite {
                Picker(appText("backup.php"), selection: Binding(
                    get: { draft.target.php ?? "" }, set: { model.backup.importing.target.php = $0.isEmpty ? nil : $0 })) {
                    if source.php == nil { Text(DataPresentation.unknown).tag("") }
                    ForEach(Array(Set(model.availablePHP.map(\.series) + [source.php].compactMap { $0 })).sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                inline([.php])
            }
            if let file = draft.file {
                Button(appText("backup.suggest")) { model.requestBackup(.perform(.importCandidate(file))) }
            }
        }
    }

    private func input(_ key: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(appText(key)).fixedSize()
            TextField(appText(key), text: value).labelsHidden().accessibilityLabel(appText(key))
        }
    }

    @ViewBuilder private func inline(_ fields: [BackupImportConflict.Field]) -> some View {
        if restoring, case .blocked(let conflicts) = draft.decision {
            issues(conflicts.filter { fields.contains($0.field) }).font(.callout)
        }
    }

    @ViewBuilder private var planning: some View {
        let preview = draft.preview
        let capturing = copying && draft.session == nil && preview?.target == draft.target && preview?.refusals.isEmpty == true
        let key = capturing ? "backup.capturePlan" : (copying && draft.session == nil ? "backup.checkCopy" : "backup.plan")
        if restoring {
            DisclosureGroup(appText("backup.aboutPlan")) {
                Text(appText("backup.planNote")).font(.callout).foregroundStyle(.secondary)
            }
        } else { Text(appText("backup.planNote")).font(.callout).foregroundStyle(.secondary) }
        Button(appText(key), action: model.planBackupImport)
            .disabled(!copying && !draft.sourceAccepted || model.blocksSite(model.backup.entry.site ?? draft.target.id))
        if case .blocked(let conflicts) = draft.decision {
            let remaining = restoring ? conflicts.filter { $0.field == .source } : conflicts
            if !remaining.isEmpty {
                Text(appText("backup.conflicts")).font(.headline).id("import-review")
                issues(remaining)
            }
        }
        if let plan = draft.ready {
            Divider()
            Text(appText("backup.review")).font(.headline).id("import-review")
            BackupValue("backup.registry", plan.registry.path)
            BackupValue("backup.id", plan.target.id)
            BackupValue("backup.destination", plan.destination.path)
            BackupValue("backup.url", plan.url)
            if restoring { BackupValue("resolution.name", plan.target.name ?? plan.source.name) }
            BackupValue("backup.php", plan.target.php ?? plan.source.php ?? appText("dashboardView.static-site"))
            BackupValue("backup.database", plan.target.schema ?? appText("dashboardView.no-database"))
            notes(plan.notices)
            Button(appText(restoring ? "backup.restoreTitle" : copying ? "backup.makeCopy" : "backup.makeSite"), action: model.confirmBackupImport)
                .disabled(model.blocksSite(plan.target.id))
        }
    }

    private func notes(_ notices: [BackupImportNotice]) -> some View {
        ForEach(notices, id: \.rawValue) { notice in
            Text(notice.message).foregroundStyle(notice == .phpConnection ? Color.orange : .primary)
        }
    }

    private func issues(_ conflicts: [BackupImportConflict]) -> some View {
        ForEach(conflicts.indices, id: \.self) { i in
            let issue = conflicts[i]
            Label(appText("backup.issue", field(issue.field), issue.message), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    private func field(_ field: BackupImportConflict.Field) -> String {
        switch field {
        case .name: appText("resolution.name")
        case .id: appText("backup.id")
        case .path: appText("backup.path")
        case .schema: appText("backup.database")
        case .destination: appText("backup.destination")
        case .state: appText("backup.local")
        case .history: appText("backup.history")
        case .connection: appText("backup.connection")
        case .php: appText("backup.php")
        case .multisiteURL: appText("backup.network")
        case .source: appText("backup.source")
        }
    }
}
