import LocalWebCore
import SwiftUI

struct StartBlockerBanner: View {
    @ObservedObject var model: DashboardModel
    let site: DashboardSite
    let reason: StartPresentation

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                Label(reason.title, systemImage: "exclamationmark.triangle").font(.headline)
                Text(reason.canReview ? appText("resolution.bannerGuide") : reason.guidance)
                if !reason.secondary.isEmpty && !reason.canReview { Text(appText("resolution.first")).font(.callout) }
                if reason.canReview {
                    DisclosureGroup(appText("backup.details")) {
                        Text(reason.guidance)
                        Text(appText("resolution.temporary"))
                    }.font(.callout)
                }
                WrappingRow(spacing: 6) {
                    if reason.canReview {
                        Button(appText("resolution.choose")) { model.openResolution(site) }
                            .disabled(model.blocksSite(site.id))
                    }
                    if reason.blocker == .interruptedResolution,
                       let record = model.resolutionRecords.first(where: { $0.record.siteID == site.id }) {
                        Button(DataPresentation.action(record.nextAction)) { model.openRecord(record) }
                            .frame(maxWidth: 280).fixedSize(horizontal: false, vertical: true)
                    }
                    if reason.blocker == .interruptedFullRestore {
                        Button(appText("backup.recovery")) { model.openBackup(.recovery) }
                    }
                    if reason.blocker == .interruptedRestore, !model.blocksSite(site.id),
                       model.configuration?.interruptedRestores.contains(site.id) == true {
                        Button(appText("dashboardView.resume-restore")) { model.resumeRestore(site.id) }
                    }
                    if reason.blocker == .interruptedDeletion, model.canReviewDeletion(site.id),
                       model.configuration?.interruptedDeletions.contains(site.id) == true {
                        Button(appText("dashboardView.finish-deletion")) { model.reviewResume(site.id) }
                    }
                    if !reason.canReview || !reason.secondary.isEmpty {
                        Button(appText("resolution.details")) { model.openResolution(site, details: true) }
                    }
                    Button(appText("dashboardView.recheck-generations"), action: model.reloadSites)
                }.controlSize(.small).disabled(!model.canOpenBackup)
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }
}

struct ResolutionPanel: View {
    @ObservedObject var model: DashboardModel
    let screen: ResolutionScreen
    @State private var typedID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
            if case .review(let value) = screen {
                Divider()
                options(value).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let restored = model.backup.importedCopy {
                    Label(appText("resolution.return", restored.id), systemImage: "checkmark.circle").font(.headline)
                    BackupValue("backup.url", restored.url)
                    BackupValue("backup.creation", restored.creationId.uuidString)
                    ForEach(model.backup.result, id: \.self) { Text($0) }
                    if let failure = model.backup.failure { Text(failure.safeDetail) }
                }
                switch screen {
                case .details(let site): details(site)
                case .reviewing: ProgressView()
                case .review(let value): review(value)
                case .confirmDelete(let value): confirmDelete(value)
                case .record(let item): record(item)
                case .outcome(let result): outcome(result)
                case .refused(let reason):
                    Label(reason.label, systemImage: "exclamationmark.triangle").font(.headline)
                    Text(reason.guidance)
                    recheck
                }
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recheck: some View {
        Button(appText("dashboardView.recheck-generations"), action: model.recheckResolution)
    }

    @ViewBuilder private func details(_ site: DashboardSite) -> some View {
        if let reason = StartPresentation(site) {
            Label(reason.title, systemImage: "exclamationmark.triangle").font(.headline)
            Text(reason.guidance)
            if !reason.secondary.isEmpty {
                Text(appText("resolution.additional")).font(.headline)
                ForEach(reason.secondary, id: \.self) { blocker in
                    Text(blocker.label).bold()
                    Text(blocker.guidance)
                }
            }
            if let comparison = site.comparison { ComparisonTable(value: comparison) }
            if reason.allowsArchive && !model.blocksSite(site.id) {
                Divider()
                Text(appText("resolution.separateArchive"))
                Button(appText("dashboardView.archive-local-data")) {
                    model.closeBackup()
                    model.reviewArchive(site.id)
                }
            }
            recheck
        }
    }

    @ViewBuilder private func review(_ value: ReviewedRecreation) -> some View {
        Text(appText("resolution.title")).font(.headline)
        ForEach(ResolutionGuidance.warnings(archive: value.archiveReasons, delete: value.deleteReasons), id: \.self) {
            Label($0, systemImage: "exclamationmark.triangle")
        }
        if value.archiveReasons.isEmpty { Text(appText("resolution.recommend")) }
        if !model.backup.earlier.comparisonExpanded {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text(appText("resolution.saved"))
                    Text(appText("resolution.host"))
                }.foregroundStyle(.secondary)
                saved("resolution.earlier", value.comparison.applied)
                saved("resolution.replacement", value.comparison.head)
            }.font(.callout)
        }
        DisclosureGroup(appText("resolution.compare"), isExpanded: $model.backup.earlier.comparisonExpanded) {
            ComparisonTable(value: value.comparison)
        }
        earlierBackup
        DisclosureGroup(appText("resolution.effects")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(appText("resolution.scope"))
                Text(appText("resolution.keep"))
                Text(appText("resolution.loss"))
            }
        }
    }

    private func saved(_ key: String, _ generation: GenerationSummary?) -> some View {
        GridRow {
            Text(appText(key)).bold()
            Text(DataPresentation.date(generation?.createdAt))
            Text(verbatim: generation?.host ?? DataPresentation.unknown)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    @ViewBuilder private var earlierBackup: some View {
        let state = model.backup.earlier
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if let match = state.candidate {
                    if state.eligible.count > 1 {
                        Picker(appText("backup.generation"), selection: Binding(
                            get: { match.row.receipt.generation }, set: { model.backup.earlier.selected = $0 })) {
                            ForEach(state.eligible, id: \.row.receipt.generation) { item in
                                Text(BackupPresentation.summary(item.row) + " · " + DataPresentation.short(item.row.receipt.generation.uuidString))
                                    .tag(item.row.receipt.generation)
                            }
                        }
                    } else {
                        Text(BackupPresentation.summary(match.row)).bold()
                    }
                    Text(appText("resolution.independent"))
                    switch match.change {
                    case .unsaved: Text(appText("resolution.unsavedCopy")).bold()
                    case .savedLater: Text(appText("resolution.laterCopy")).bold()
                    case .unknown: Text(appText("resolution.unknownCopy"))
                    case .noLaterSave: EmptyView()
                    }
                } else {
                    Text(ResolutionGuidance.unavailableRestore(state))
                    if state.needsPermission {
                        Button(appText("backup.allow")) { model.checkEarlierVault(model.backup.folder, approved: true) }
                    } else if state.matches.isEmpty {
                        DisclosureGroup(appText("resolution.bring")) {
                            Text(appText("backup.otherMac")).foregroundStyle(.secondary)
                        }
                    }
                }
                let unavailable = state.matches.filter { !$0.eligible }
                if !unavailable.isEmpty && state.matches.count > 1 {
                    DisclosureGroup(appText("backup.details")) {
                        ForEach(unavailable, id: \.row.receipt.generation) { item in
                            Text(BackupPresentation.summary(item.row) + " · " + DataPresentation.short(item.row.receipt.generation.uuidString))
                            Text(ResolutionGuidance.restoreReason(item)).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    Button(appText("backup.chooseVault"), action: model.chooseVault)
                    if model.selectedVault != nil { Button(appText("backup.default")) { model.checkEarlierVault(nil) } }
                    if let folder = model.backup.folder {
                        DisclosureGroup(appText("backup.vault")) {
                            Text(verbatim: folder.path).textSelection(.enabled)
                        }.help(folder.path)
                    }
                }.controlSize(.small)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
        }
    }

    private func options(_ value: ReviewedRecreation) -> some View {
        let candidate = model.backup.earlier.candidate
        return VStack(alignment: .leading, spacing: 7) {
            Button("1. " + appText("resolution.archive")) { model.chooseResolution(.archiveAndUseNew) }
                .disabled(!value.archiveReasons.isEmpty)
            Button("2. " + appText("resolution.delete"), role: .destructive) { model.chooseResolution(.deleteAndUseNew) }
                .disabled(!value.archiveReasons.isEmpty || !value.deleteReasons.isEmpty)
            HStack {
                Button("3. " + appText("backup.restoreAsNew")) {
                    if let candidate { model.restoreAsNew(candidate.row.receipt) }
                }.disabled(candidate == nil)
                Spacer()
                if !value.archiveReasons.isEmpty || !value.deleteReasons.isEmpty { recheck }
                Button("4. " + appText("application.cancel"), role: .cancel, action: model.closeBackup)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    @ViewBuilder private func confirmDelete(_ value: ReviewedRecreation) -> some View {
        let site = value.comparison.siteID
        Label(appText("resolution.delete"), systemImage: "exclamationmark.triangle").font(.headline)
        Text(appText("resolution.loss"))
        Text(appText("archives.irreversible")).bold()
        Text(appText("resolution.type", site)).textSelection(.enabled)
        TextField(appText("resolution.siteID"), text: $typedID)
            .onSubmit { model.closeBackup() }
            .onExitCommand(perform: model.closeBackup)
        HStack {
            Spacer()
            Button(appText("resolution.delete"), role: .destructive) { model.confirmDeleteEarlier(typedID) }
                .disabled(!model.canDeleteEarlier(typedID))
        }
    }

    @ViewBuilder private func record(_ item: UnresolvedResolution) -> some View {
        let journal = item.record
        Label(appText("resolution.interrupted", journal.siteID), systemImage: "exclamationmark.triangle").font(.headline)
        if let failure = journal.failure { Text(failure.message) }
        facts(old: nil, sql: item.archiveSQL, verified: item.sqlVerified, restored: journal.newDBRestored, started: journal.started)
        Text(appText("resolution.currentUnknown"))
        if item.registrationChanged {
            Text(appText("resolution.registrationChanged")).bold()
        }
        BackupValue("backup.generation", journal.head.id)
        if item.nextAction == .confirmChangedHead, let head = item.currentHead {
            Text(appText("resolution.changed")).bold()
            BackupValue("resolution.newHead", head.id)
            BackupValue("resolution.previousHash", journal.head.manifestSHA256)
            BackupValue("resolution.currentHash", head.manifestSHA256)
        }
        DisclosureGroup(appText("backup.details")) {
            BackupValue("archives.operation", journal.operationID.uuidString)
            BackupValue("resolution.phase", (journal.failedPhase ?? journal.phase).rawValue)
            BackupValue("resolution.earlier", journal.oldCreationID.uuidString)
            BackupValue("resolution.replacement", journal.newCreationID.uuidString)
            BackupValue("archives.id", journal.archiveID.uuidString)
        }
        if item.nextAction == .inspect || model.resolutionRecordError != nil {
            if let reason = item.inspectionReason { Text(reason.message) }
            Text(model.resolutionRecordError ?? appText("resolution.inspect"))
            recheck
        } else {
            Text(appText("resolution.confirm." + item.nextAction.rawValue))
            if journal.choice == .deleteAndUseNew && item.archiveSQL != nil {
                Text(appText("resolution.keepCopy"))
            }
            HStack {
                Spacer()
                Button(item.registrationChanged ? appText("resolution.confirmRegistration", DataPresentation.action(item.nextAction))
                                               : DataPresentation.action(item.nextAction), action: model.confirmResolutionRecord)
            }
        }
    }

    @ViewBuilder private func facts(old: Bool?, sql: URL?, verified: Bool?, restored: Bool, started: Bool) -> some View {
        LabeledContent(appText("resolution.oldDB"), value: DataPresentation.flag(old))
        LabeledContent(appText("resolution.sql"), value: sql == nil ? appText("resolution.unconfirmed") : appText("resolution.yes"))
        LabeledContent(appText("resolution.sqlVerified"), value: DataPresentation.flag(verified))
        if let sql {
            BackupValue("archives.location", sql.path)
            if ResolutionOutcome.retiring(sql) {
                Label(appText("resolution.retiring"), systemImage: "exclamationmark.triangle").bold()
                Text(verbatim: sql.path).textSelection(.enabled)
            }
        }
        LabeledContent(appText("resolution.restored"), value: DataPresentation.flag(restored))
        LabeledContent(appText("resolution.startDone"), value: DataPresentation.flag(started))
    }

    @ViewBuilder private func outcome(_ value: ResolutionOutcome) -> some View {
        Label(value.title, systemImage: value.failure == nil ? "checkmark.circle" : "exclamationmark.triangle")
            .font(.headline).textSelection(.enabled)
        BackupValue("resolution.siteID", value.site)
        ForEach(model.backup.result, id: \.self) { Text($0) }
        if let failure = value.failure {
            if let blocker = failure.blocker { Text(blocker.guidance) }
            facts(old: value.oldDB, sql: value.sql, verified: value.sqlVerified, restored: value.restored, started: value.started)
            if let recovered = failure.peersRepublished {
                Text(appText(recovered ? "resolution.peersRecovered" : "resolution.peersFailed")).bold()
            }
            Text(value.usable)
            DisclosureGroup(appText("backup.details")) {
                BackupValue("resolution.failure", failure.kind.rawValue)
                BackupValue("resolution.phase", failure.phase.rawValue)
                if let sql = value.sql { Text(verbatim: sql.path).textSelection(.enabled) }
            }
            if failure.nextAction == .review || failure.nextAction == .retry {
                Text(appText("resolution.temporary")).font(.callout)
            }
            Button(DataPresentation.action(failure.nextAction), action: model.followResolutionFailure)
        } else {
            if value.removed { Text(appText("resolution.removed")) }
            if let sql = value.sql {
                Text(appText(value.sqlVerified == true ? "resolution.savedSQL" : "resolution.unverifiedSQL"))
                BackupValue("archives.location", sql.path)
                Text(verbatim: sql.path).textSelection(.enabled)
                if ResolutionOutcome.retiring(sql) {
                    Label(appText("resolution.retiring"), systemImage: "exclamationmark.triangle")
                } else {
                    Button(appText("archives.finder")) { model.revealResolutionArchive(sql) }
                    if let error = model.backup.archives.error { Text(error.localizedDescription) }
                }
            }
            if value.closed { Text(value.usable) }
        }
    }
}

private struct ComparisonTable: View {
    let value: RecreationComparison

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                Text(appText("resolution.earlier")).bold()
                Text(appText("resolution.replacement")).bold()
            }
            row("resolution.name", value.siteID, value.name.isEmpty ? value.siteID : value.name)
            row("resolution.siteID", value.siteID, value.siteID)
            row("sitePanels.database-name", value.localDatabase, value.sharedDatabase)
            row("resolution.saved", DataPresentation.date(value.applied?.createdAt), DataPresentation.date(value.head?.createdAt))
            row("resolution.host", value.applied?.host, value.head?.host)
            row("backup.creation", DataPresentation.short(value.localCreationID?.uuidString), DataPresentation.short(value.sharedCreationID?.uuidString))
            row("backup.generation", DataPresentation.short(value.appliedID), DataPresentation.short(value.head?.id))
            row("resolution.unsaved", DataPresentation.flag(value.unsaved), "—")
            row("resolution.pending", DataPresentation.flag(value.pending), "—")
        }.font(.callout)
        DisclosureGroup(appText("backup.details")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(appText("resolution.earlier")).bold()
                BackupValue("backup.creation", value.localCreationID?.uuidString ?? DataPresentation.unknown)
                BackupValue("backup.generation", value.appliedID ?? DataPresentation.unknown)
                Text(appText("resolution.replacement")).bold()
                Text(verbatim: value.name.isEmpty ? value.siteID : value.name).textSelection(.enabled)
                BackupValue("backup.creation", value.sharedCreationID?.uuidString ?? DataPresentation.unknown)
                BackupValue("backup.generation", value.head?.id ?? DataPresentation.unknown)
            }
        }
    }

    private func row(_ key: String, _ local: String?, _ shared: String?) -> some View {
        GridRow {
            Text(appText(key)).foregroundStyle(.secondary).fixedSize()
            cell(local ?? DataPresentation.unknown)
            cell(shared ?? DataPresentation.unknown)
        }
    }

    private func cell(_ text: String) -> some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true).help(text)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
}
