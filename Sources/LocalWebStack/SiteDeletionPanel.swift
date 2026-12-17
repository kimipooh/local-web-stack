import AppKit
import LocalWebCore
import SwiftUI

struct SavedBackupView: View {
    let saved: PreDeleteBackup
    let pinned: Bool?
    var restore: (() -> Void)?
    var body: some View {
        Text(appText("delete.backupTitle")).font(.headline)
        if pinned == true { Label(appText("delete.protected"), systemImage: "pin.fill") }
        else { Text(appText(pinned == false ? "backup.unpinned" : "backup.pinUnknown")) }
        BackupValue("backup.generation", saved.receipt.generation.uuidString)
        BackupValue("archives.location", saved.location.path)
        Text(BackupPresentation.size(saved.bytes))
        HStack {
            Button(appText("archives.finder")) { revealBackup(saved.location) }
            if let restore { Button(appText("backup.restoreAsNew"), action: restore) }
        }
    }
}

private func revealBackup(_ url: URL) {
    // The default vault may not exist until the first successful capture.
    let target = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
    NSWorkspace.shared.activateFileViewerSelecting([target])
}

struct SiteDeletionPanel: View {
    @ObservedObject var model: DashboardModel
    private var state: DeletionDraft { model.deletion }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.busy {
                BackupProgressView(model: model)
            } else if let saved = state.saved {
                DashboardPanel(title: appText("dashboardModel.deleted-site", saved.receipt.site),
                               close: { model.closeDeletion() }) {
                    SavedBackupView(saved: saved, pinned: true, restore: { model.closeDeletion(restore: true) })
                    if let output = state.result?.output { BackupValue("delete.output", output.path) }
                    if let notice = state.result?.notice { Text(notice) }
                }
            } else if let review = model.deleteReview {
                let plan = (state.trash ? review.trashFolder : nil) ?? review.keepFolder
                Text(appText("sitePanels.delete-site") + " · " + plan.id)
                    .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        options(review, plan).disabled(state.targetChanged)
                        Divider()
                        items(plan)
                    }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack {
                    Button(appText("application.cancel"), role: .cancel) { model.closeDeletion() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(appText("sitePanels.delete"), role: .destructive) {
                        model.deleteSite(review, trashFolder: state.trash)
                    }.disabled(!state.permits(plan) || model.blocksSite(plan.id))
                }
            }
        }.padding(state.saved == nil ? 18 : 0)
            .frame(width: state.saved == nil ? 720 : nil, height: state.saved == nil ? 480 : nil)
            .disabled(model.backupPicker != nil)
    }

    private func option(_ key: WritableKeyPath<DeletionDraft, Bool>) -> Binding<Bool> {
        Binding(get: { state[keyPath: key] }, set: { value in model.changeDeletion { $0[keyPath: key] = value } })
    }

    @ViewBuilder private func options(_ review: DashboardModel.DeleteReview, _ plan: SiteDeletionPlan) -> some View {
        if let error = state.error {
            Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
            if !state.targetChanged { Button(appText("application.retry")) { model.changeDeletion { _ in } } }
        }
        if state.requiresStop || plan.blocked != nil {
            Label(appText("delete.running"), systemImage: "pause.circle").font(.headline)
            Text(appText("delete.stopAll"))
            Button(appText("delete.stop"), action: model.stopForDeletion).disabled(model.recoveryBlocked)
        }
        if let failure = state.failure, !state.requiresStop {
            if state.attempted {
                Label(appText(failure.backup == nil ? "delete.failed" : "delete.incomplete"),
                      systemImage: "exclamationmark.triangle").font(.headline)
            }
            Text(failure.nextStep).textSelection(.enabled)
            if !state.interrupted {
                Button(appText("dashboardView.recheck-generations")) { model.changeDeletion { _ in } }
            }
        }
        if let receipt = state.retained {
            BackupValue("delete.retained", receipt.archive.path)
            Button(appText("archives.finder")) { revealBackup(receipt.archive) }
        }
        if let written = state.written {
            BackupValue("delete.output", written.path)
            if let notice = state.failure?.exportNotice { Text(notice) }
        }
        if review.keepFolder.isWordPress || review.trashFolder != nil {
            Toggle(appText(review.keepFolder.isWordPress ? "sitePanels.move-wordpress-folder-to-trash" :
                            "sitePanels.move-folder-trash-as-well"), isOn: option(\.trash))
                .disabled(review.trashFolder == nil || plan.blocked != nil || state.interrupted)
        }
        Toggle(appText("delete.full"), isOn: option(\.enabled)).font(.headline).disabled(state.interrupted)
        if state.enabled {
            if !state.interrupted { destination(plan) }
        } else {
            Label(appText(plan.registrationOnly ? "delete.keep" : "delete.warning"),
                  systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        }
    }

    @ViewBuilder private func destination(_ plan: SiteDeletionPlan) -> some View {
        if let output = state.output {
            BackupValue("delete.output", output.path)
            if let warning = state.reviewed?.exportNotice {
                Label(warning, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            }
            Button(appText("delete.noExport")) { model.changeDeletion { $0.output = nil } }
        }
        Text(appText(plan.databaseImpact == nil ? "delete.filesOnly" : "delete.contents"))
        if let checked = state.reviewed {
            if plan.isWordPress { Text(appText("delete.wordpress")) }
            else if checked.singleFile { Text(appText("backup.single")) }
            else if model.configuration?.sites.first(where: { $0.id == plan.id })?.kind == .php {
                Text(appText(checked.database == nil ? "delete.php" : "delete.phpDB"))
            }
            WrappingRow(spacing: 14) {
                Text(appText("delete.count", String(checked.fileCount), BackupPresentation.size(Int64(clamping: checked.fileBytes))))
                if let needed = checked.neededBytes {
                    Text(appText("delete.needed", BackupPresentation.size(Int64(clamping: needed))))
                } else {
                    Text(appText("delete.neededAtLeast", BackupPresentation.size(Int64(clamping: checked.fileBytes))))
                }
                if let free = checked.freeBytes {
                    Text(appText("delete.free", BackupPresentation.size(Int64(clamping: free))))
                }
            }.font(.callout).foregroundStyle(.secondary)
        }
        if let folder = state.folder ?? state.location {
            Text(appText(state.shared ? "delete.shared" : state.location == nil ? "delete.local" : "delete.custom"))
            BackupValue("backup.vault", folder.path)
            if state.shared {
                Text(appText("backup.sharedConfirm"))
                Toggle(appText("backup.sharedOnce"), isOn: option(\.approved))
            }
        }
        WrappingRow(spacing: 8) {
            Button(appText("backup.chooseVault"), action: model.chooseDeletionVault)
            if state.location != nil { Button(appText("backup.default")) { model.changeDeletion { $0.location = nil } } }
            if let folder = state.folder { Button(appText("archives.finder")) { revealBackup(folder) } }
            Button(appText("delete.export"), action: model.chooseDeletionOutput)
        }.controlSize(.small)
    }

    @ViewBuilder private func items(_ plan: SiteDeletionPlan) -> some View {
        Text(appText("sitePanels.items-delete")).font(.headline)
        ForEach(plan.removes, id: \.self) { Text($0) }
        if !plan.keeps.isEmpty {
            Text(appText("sitePanels.items-keep")).font(.headline)
            ForEach(plan.keeps, id: \.self) { Text($0) }
        }
        if let impact = plan.databaseImpact {
            Divider()
            Label(appText("sitePanels.otherMacs"), systemImage: "exclamationmark.triangle").font(.headline)
            Text(appText("sitePanels.sameName"))
            Text(appText(impact.shared ? "sitePanels.sharedDB" : "sitePanels.localDB"))
            Text(appText(impact.trash ? "sitePanels.removeFolder" : "sitePanels.keepFolder"))
            if impact.generations { Text(appText("sitePanels.moveGenerations")) }
            if !impact.shared { Text(appText("sitePanels.keepSQL")) }
        }
    }
}
