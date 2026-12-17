import AppKit
import LocalWebCore
import SwiftUI

struct BackupValue: View {
    let title: String
    let value: String
    init(_ title: String, _ value: String) { self.title = appText(title); self.value = value }

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .help(value).frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }.buttonStyle(.borderless).accessibilityLabel(appText("sitePanels.copy", title))
        }
    }
}

struct SiteBackupPanel: View {
    @ObservedObject var model: DashboardModel
    private var state: BackupWorkspace { model.backup }

    private var formInsets: EdgeInsets {
        switch state.entry {
        case .file, .duplicate:
            // Leave room inside the scroll view for the field borders and focus rings.
            return EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8)
        default: return EdgeInsets()
        }
    }

    private var hasReviewFooter: Bool {
        if case .review = state.resolution { return true }
        return false
    }

    private var cancelByDefault: Bool {
        if state.archives.confirmation != nil { return true }
        switch state.resolution {
        case .confirmDelete, .record: return true
        default: return false
        }
    }

    private var title: String {
        if case .review(let value) = state.resolution {
            return appText("resolution.heading") + " · " + value.comparison.siteID
        }
        if state.resolution != nil { return appText("resolution.heading") }
        if state.restoring != nil { return appText("backup.restoreTitle") }
        if case .vault = state.entry { return appText("backup.title") }
        return state.entry.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if !hasReviewFooter, let site = model.backupSite { Text(site.id).help(site.name) }
                Spacer()
                if state.prompt == nil && !model.backupRunning && !hasReviewFooter {
                    if cancelByDefault {
                        Button(appText("application.cancel"), role: .cancel, action: model.closeBackup)
                            .keyboardShortcut(.defaultAction)
                            .background {
                                // A button has one key equivalent. Register Escape separately
                                // so it also works when the sheet itself has first responder.
                                Button("", action: model.closeBackup)
                                    .keyboardShortcut(.cancelAction)
                                    .buttonStyle(.plain).focusable(false)
                                    .frame(width: 0, height: 0).clipped()
                                    .accessibilityHidden(true)
                            }
                    } else {
                        Button(appText(state.returningToConflict == nil ? "dashboardPanels.close" : "resolution.back"), action: model.closeBackup)
                            .keyboardShortcut(.cancelAction).disabled(model.busy || model.backupPicker != nil)
                    }
                }
            }
            if case .vault = state.entry, !model.backupRunning, state.resolution == nil, state.prompt == nil, state.archives.confirmation == nil {
                Picker(appText("backup.title"), selection: Binding(get: { state.archives.visible }, set: model.selectArchives)) {
                    Text(appText("archives.full")).tag(false)
                    Text(appText("archives.title")).tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                    .disabled(model.busy || model.backupPicker != nil || model.configuration == nil)
            }
            Divider()
            if model.backupRunning {
                BackupProgressView(model: model).frame(maxHeight: .infinity, alignment: .center)
            } else if let screen = state.resolution {
                ResolutionPanel(model: model, screen: screen).disabled(model.backupPicker != nil)
            } else if state.archives.visible {
                ArchivePanel(model: model).disabled(model.backupPicker != nil)
            } else if let prompt = state.prompt {
                confirmation(prompt)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: state.restoring == nil ? 8 : 6) {
                            outcome
                            switch state.entry {
                            case .vault:
                                vault
                                generations
                            case .file, .duplicate:
                                SiteImportPanel(model: model)
                            case .recovery:
                                vault
                                recovery
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(formInsets)
                    }.onAppear {
                        if state.importing.ready != nil || (state.restoring == nil && state.importing.decision != nil) {
                            proxy.scrollTo("import-review", anchor: .top)
                        }
                    }
                }.disabled(model.backupPicker != nil)
            }
        }
        .padding(18).frame(width: 710, height: 480, alignment: .topLeading)
    }

    @ViewBuilder private var outcome: some View {
        if !state.result.isEmpty {
            ForEach(state.result.indices, id: \.self) { i in
                Text(verbatim: state.result[i]).textSelection(.enabled)
            }
        }
        if let failure = state.failure {
            VStack(alignment: .leading, spacing: 6) {
                Label(failure.safeDetail, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor).font(.headline)
                if failure.kind == .busy {
                    Text(appText("backup.busy"))
                } else if failure.kind == .vault {
                    Text(appText("backup.vaultHint"))
                } else if state.entry == .file && failure.kind == .input {
                    Text(appText("backup.replan"))
                }
                if failure.kind == .reviewChanged { Text(appText("backup.replan")) }
                let detail = appText("backup.failedAt", state.target, BackupPresentation.phase(failure.phase), failure.safeDetail)
                DisclosureGroup(appText("backup.details")) {
                    Text(verbatim: detail).textSelection(.enabled)
                    Button(appText("application.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(detail, forType: .string)
                    }
                }
            }
        }
        if let receipt = state.retryExport {
            Button(appText("backup.retryExport")) {
                model.chooseOutput(site: receipt.site) { .export(receipt, output: $0) }
            }
        }
        if model.recoveryBlocked && state.entry != .recovery {
            Text(appText("backup.blocked")).foregroundStyle(.orange)
            if state.importing.session == nil {
                Button(appText("backup.recovery")) {
                    let folder = state.folder
                    model.backup = BackupWorkspace(entry: .recovery)
                    model.requestBackup(.destination(folder))
                }
            }
        }
    }

    @ViewBuilder private var vault: some View {
        if let folder = state.folder { BackupValue("backup.vault", folder.path) }
        WrappingRow(spacing: 8) {
            Button(appText("backup.default")) { model.requestBackup(.destination(nil)) }
            Button(appText("backup.chooseVault"), action: model.chooseVault)
            if state.entry == .recovery {
                Button(appText("backup.inspectAgain")) { model.requestBackup(.inspect) }
            } else {
                Button(appText("backup.newVault"), action: model.chooseNewVault)
                Button(appText("backup.import")) { model.backup = BackupWorkspace(entry: .file) }
            }
            if state.entry != .recovery && state.folder != nil {
                Button(appText("backup.reload")) { model.requestBackup(.perform(.list())) }
                if state.marker == nil && state.failure?.kind != .busy {
                    Button(appText("backup.createVault")) { model.requestBackup(.perform(.createVault)) }
                }
            }
        }.controlSize(.small)
        if state.shared { Text(appText("backup.shared")).foregroundStyle(.orange) }
        Divider()
    }

    @ViewBuilder private var generations: some View {
        DisclosureGroup(appText("backup.aboutFull")) { Text(appText("backup.explain")) }
        if let site = model.backupSite, let review = site.backupReview {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text(appText("backup.pause", site.id))
                    Toggle(appText("backup.alsoExport"), isOn: $model.backup.alsoExport)
                    Button(appText("backup.capture")) {
                        if state.alsoExport {
                            model.chooseOutput(site: site.id) { .create(review, output: $0) }
                        } else {
                            model.requestBackup(.perform(.create(review)))
                        }
                    }.disabled(state.marker == nil || !model.canManageSite(site.id))
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            Toggle(appText("backup.all"), isOn: $model.backup.all)
                .onChange(of: state.all) { _ in model.backup.generation = state.visibleRows.first?.receipt.generation }
        }
        if state.visibleRows.isEmpty && state.failure == nil && (state.marker != nil || !state.shared) {
            Text(appText("backup.noFull"))
            Text(appText("backup.otherMac")).foregroundStyle(.secondary)
        } else if state.marker != nil && state.failure?.kind != .busy && !state.visibleRows.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(state.visibleRows, id: \.receipt.generation) { row in
                            generationButton(row)
                        }
                    }
                }.frame(height: min(180, CGFloat(state.visibleRows.count) * 88))
                    .onAppear { if let id = state.generation { proxy.scrollTo(id, anchor: .center) } }
            }
            if let row = state.row {
                DisclosureGroup(appText("backup.details")) { details(row) }
            }
        }
    }

    private func generationButton(_ row: BackupRow) -> some View {
        let selected = state.generation == row.receipt.generation
        let id = row.receipt.creationId?.uuidString
        let name = row.name.flatMap { $0.isEmpty ? nil : $0 } ?? row.receipt.site
        return HStack {
            Button {
                model.backup.generation = row.receipt.generation
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name).fontWeight(.semibold)
                    Text(BackupPresentation.summary(row))
                    Text(BackupPresentation.states(row)).font(.callout)
                    Text(appText("backup.shortCreation", DataPresentation.short(id))).font(.caption)
                        .help(id ?? DataPresentation.unknown)
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            restoreButton(row)
        }.padding(6).background(selected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func restoreButton(_ row: BackupRow) -> some View {
        Button(appText("backup.restoreAsNew")) { model.restoreAsNew(row.receipt) }
            .disabled(row.verification == .unsupported || row.verification == .suspect)
            .help(appText("backup.restoreAsNew") + " · " + BackupPresentation.summary(row))
            .accessibilityLabel(appText("backup.restoreAsNew") + " " + BackupPresentation.summary(row))
    }

    @ViewBuilder func details(_ row: BackupRow) -> some View {
        let receipt = row.receipt
        let blocked = !model.canManageSite(receipt.site)
        Divider()
        BackupValue("backup.generation", receipt.generation.uuidString)
        BackupValue("backup.creation", receipt.creationId?.uuidString ?? appText("backup.unknown"))
        LabeledContent(appText("backup.verification"), value: appText("backup." + row.verification.rawValue))
        WrappingRow(spacing: 8) {
            if row.purpose == "pre-delete" { restoreButton(row) }
            Button(appText("backup.verify")) { model.requestBackup(.perform(.verifyGeneration(receipt))) }
                .disabled(row.verification == .unsupported)
            Button(appText("backup.export")) {
                model.chooseOutput(site: receipt.site) { .export(receipt, output: $0) }
            }.disabled(row.verification == .unsupported)
            if let review = model.backupSite?.backupReview {
                Button(appText("backup.restore")) {
                    model.requestBackup(.perform(.restore(review, receipt, confirmSharedFiles: true)))
                }.disabled(!model.canRestoreBackup(row))
            }
        }
        if model.backupSite != nil && !model.canRestoreBackup(row) {
            Text(model.backupSite?.restoreRefusal ?? appText(model.backupSite?.backupReview?.canOverwrite == false ? "backup.otherFolder" : "backup.sameOnly"))
                .font(.callout).foregroundStyle(.secondary)
        }
        WrappingRow(spacing: 8) {
            if let pinned = row.pinned { changeButton(receipt, pinned ? .unpin : .pin) }
            switch row.freeze {
            case .unfrozen: changeButton(receipt, .freeze)
            case .frozen(let owner): changeButton(receipt, .unfreeze, representative: owner)
            case .unknown: EmptyView()
            }
            changeButton(receipt, .delete).disabled(row.pinned != false || row.freeze != .unfrozen)
        }.disabled(blocked)
        if let guidance = row.freezeGuidance {
            Text(guidance).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
        Text(appText("backup.scope")).font(.callout).foregroundStyle(.secondary)
    }

    private func changeButton(_ receipt: BackupReceipt, _ change: BackupChange, representative: UUID? = nil) -> some View {
        Button(appText("backup." + change.rawValue), role: change == .delete ? .destructive : nil) {
            model.requestBackup(.perform(.change(receipt, change, representative: representative)))
        }
    }

    @ViewBuilder private var recovery: some View {
        if let error = model.recoveryError { Text(error.safeDetail).foregroundStyle(.orange) }
        if model.recoveries.isEmpty && model.recoveryError == nil { Text(appText("backup.clear")) }
        ForEach(model.recoveries, id: \.file) { record in
            Text(record.site ?? appText("backup.unknown")).font(.headline)
            Text(BackupPresentation.journal(record.phase))
            if let id = record.candidate { BackupValue("backup.generation", id.uuidString) }
            if record.beforeExists == true, let id = record.before { BackupValue("backup.before", id.uuidString) }
            if let notice = record.notice { Text(notice).foregroundStyle(.orange) }
            if let problem = record.notPossible {
                Text(record.guidance ?? problem.reason).foregroundStyle(.orange)
                Text(appText("backup.preserve"))
            } else if let review = record.review, model.recoveryError == nil,
                      review.vault.folder.path == state.folder?.path, review.vault.marker == state.marker {
                WrappingRow(spacing: 8) {
                    ForEach(record.actions, id: \.self) { action in
                        Button(BackupPresentation.action(action)) {
                            model.requestBackup(.perform(.recover(review, action.choice, confirmSharedFiles: true)))
                        }
                    }
                }
            }
            Divider()
        }
    }

    private func confirmation(_ job: BackupJob) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let folder = state.folder { BackupValue("backup.vault", folder.path) }
                    if state.shared {
                        Text(appText("backup.sharedConfirm")).foregroundStyle(.orange)
                        Text(appText("backup.sharedOnce"))
                    }
                    switch job {
                    case .perform(.createVault): Text(appText("backup.vaultHint"))
                    case .perform(.change(let receipt, let change, let representative)):
                        if let representative { BackupValue("backup.representative", representative.uuidString) }
                        if let row = state.row { Text(BackupPresentation.summary(row)).font(.headline) }
                        BackupValue("backup.generation", receipt.generation.uuidString)
                        BackupValue("backup.creation", receipt.creationId?.uuidString ?? appText("backup.unknown"))
                        Text(appText(change == .delete ? "backup.irreversible" : "backup.scope"))
                    case .perform(.restore(let review, let receipt, _)):
                        if let row = state.row { Text(BackupPresentation.summary(row)).font(.headline) }
                        BackupValue("backup.generation", receipt.generation.uuidString)
                        restoreTarget(review)
                        Text(appText("backup.restoreURLs", state.row?.originalURL ?? appText("backup.unknown"), review.currentURL))
                        Text(appText("backup.evacuate"))
                    case .perform(.recover(let review, let choice, _)):
                        if let record = model.recoveries.first(where: { $0.review == review }),
                           let action = record.actions.first(where: { $0.choice == choice }) {
                            Text(BackupPresentation.action(action)).font(.headline)
                        }
                        restoreTarget(review.target)
                    case .perform(.export(let receipt, let output)):
                        Text(appText("backup.export"))
                        BackupValue("backup.generation", receipt.generation.uuidString)
                        BackupValue("backup.destination", output.path)
                    case .perform(.create(let review, let output)):
                        Text(appText("backup.capture"))
                        BackupValue("backup.id", review.id)
                        if let output { BackupValue("backup.destination", output.path) }
                    case .perform(.importCandidate), .perform(.planImport), .perform(.confirmImport):
                        if let receipt = state.restoring {
                            Text(appText("backup.restoreTitle"))
                            BackupValue("backup.generation", receipt.generation.uuidString)
                            BackupValue("backup.id", state.importing.target.id)
                        }
                    case .restoreCopy(let receipt):
                        Text(appText("backup.restoreAsNew"))
                        BackupValue("backup.generation", receipt.generation.uuidString)
                    case .perform(.verifyGeneration(let receipt)):
                        Text(appText("backup.verify"))
                        BackupValue("backup.generation", receipt.generation.uuidString)
                    case .inspect: Text(appText("backup.inspectAgain"))
                    case .perform(.list): Text(appText("backup.reload"))
                    default: EmptyView()
                    }
                    if job.requiresSync {
                        if case .perform(.recover(let review, let choice, _)) = job,
                           model.recoveries.first(where: { $0.review == review })?.actions.contains(where: {
                               ($0 == .finishUnchanged || $0 == .finishChecked) && $0.choice == choice
                           }) == true {
                            Text(appText("backup.finishNote"))
                        } else {
                            Text(appText("backup.replace")).foregroundStyle(.orange)
                        }
                        Toggle(appText("backup.sync"), isOn: $model.backup.synchronized)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(appText("application.cancel"), action: model.closeBackup).keyboardShortcut(.defaultAction)
                Button(job.confirmation ?? appText("backup.allow"), role: .destructive, action: model.confirmBackupPrompt)
                    .disabled(job.requiresSync && !state.synchronized)
            }
        }.onExitCommand(perform: model.closeBackup)
    }

    @ViewBuilder private func restoreTarget(_ review: BackupSiteReview) -> some View {
        Text(review.name)
        BackupValue("backup.creation", review.creationId?.uuidString ?? appText("backup.unknown"))
        BackupValue("backup.files", review.location.path)
        BackupValue("backup.database", review.database ?? appText("dashboardView.no-database"))
    }
}

struct BackupProgressView: View {
    @ObservedObject var model: DashboardModel
    private var state: BackupWorkspace { model.backup }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.operation ?? state.target).font(.headline).fixedSize(horizontal: false, vertical: true).help(state.target).textSelection(.enabled)
            if let bytes = state.archives.bytes, state.archives.exporting, bytes.total > 0 {
                ProgressView(value: Double(bytes.copied), total: Double(bytes.total))
                Text(appText("archives.progress", String(bytes.copied), String(bytes.total))).monospacedDigit()
            } else if let fraction = state.progress?.fraction {
                ProgressView(value: fraction)
                if let event = state.progress {
                    WrappingRow(spacing: 12) {
                        if let count = event.count, let total = event.totalCount, total > 0 {
                            Text(appText("backup.count", String(count), String(total)))
                        }
                        if let bytes = event.bytes, let total = event.totalBytes, total > 0 {
                            Text(appText("archives.progress", String(bytes), String(total)))
                        }
                    }.monospacedDigit()
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if state.cancellation.accepting && (state.progress?.cancellable == true || state.archives.exporting) {
                Button(appText("application.cancel")) { state.cancellation.request() }
                    .keyboardShortcut(.cancelAction)
            } else {
                Text(appText("backup.noCancel")).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 12)
    }
}
