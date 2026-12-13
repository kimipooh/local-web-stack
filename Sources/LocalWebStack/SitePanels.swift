import AppKit
import LocalWebCore
import SwiftUI

struct SiteCreationPanel: View {
    @ObservedObject var model: DashboardModel
    let htdocs: URL
    let close: () -> Void

    @State private var kind: SiteKind
    @State private var id = ""
    @State private var name = ""
    @State private var path = ""
    @State private var php = ""
    @State private var database = false
    @State private var existingFolder = false
    @State private var selectedPath = ""
    @State private var folderError: String?
    @State private var username = ""
    @State private var email = ""
    @State private var password = ""

    init(model: DashboardModel, htdocs: URL, kind: SiteKind = .wordpress, close: @escaping () -> Void) {
        self.model = model
        self.htdocs = htdocs
        _kind = State(initialValue: kind)
        self.close = close
    }

    var body: some View {
        DashboardPanel(title: appText("sitePanels.add-site"), close: close) {
            Form {
                Picker(appText("sitePanels.type"), selection: $kind) {
                    Text("WordPress").tag(SiteKind.wordpress)
                    Text(appText("sitePanels.empty-php-site")).tag(SiteKind.php)
                    Text(appText("dashboardView.static-site")).tag(SiteKind.staticSite)
                }
                TextField(appText("mampImportPanel.site-id"), text: $id)
                TextField(appText("mampImportPanel.display-name-optional"), text: $name)
                if kind != .staticSite {
                    Picker(appText("dashboardView.php-series"), selection: $php) {
                        Text(appText("mampImportPanel.automatic")).tag("")
                        ForEach(model.availablePHP, id: \.series) { Text($0.series).tag($0.series) }
                    }
                }
                if kind == .php { Toggle(appText("sitePanels.create-database"), isOn: $database) }
                Picker(appText("sitePanels.site-folder"), selection: $existingFolder) {
                    Text(appText("sitePanels.create-new")).tag(false)
                    Text(appText("sitePanels.existing-folder")).tag(true)
                }
                if existingFolder {
                    LabeledContent(appText("sitePanels.folder-htdocs")) {
                        Button(selectedPath.isEmpty ? appText("sitePanels.choose") : selectedPath, action: chooseFolder)
                    }
                    if let folderError { Text(folderError).foregroundStyle(.red) }
                } else {
                    TextField(appText("sitePanels.path-relative-htdocs-defaults-site-id"), text: $path)
                }
                if kind == .wordpress {
                    TextField(appText("sitePanels.admin-username"), text: $username)
                    TextField(appText("sitePanels.admin-email"), text: $email)
                    SecureField(appText("sitePanels.admin-password"), text: $password)
                }
            }
            creationButtons
        }
    }

    private var creationButtons: some View {
        HStack {
            Spacer()
            Button(appText("sitePanels.create")) {
                let setup = kind == .wordpress ? WordPressSetup(username: username, email: email, password: password) : nil
                model.createSite(id: id, name: name.isEmpty ? nil : name,
                                 path: existingFolder ? selectedPath : (path.isEmpty ? nil : path),
                                 kind: kind, php: kind == .staticSite || php.isEmpty ? nil : php,
                                 database: kind == .php && database, existingFolder: existingFolder, wordpress: setup)
                password = ""
                close()
            }.keyboardShortcut(.defaultAction)
                .disabled(model.busy || id.isEmpty || (existingFolder && selectedPath.isEmpty) ||
                          (kind == .wordpress && (username.isEmpty || email.isEmpty || password.isEmpty)))
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.title = appText("sitePanels.choose-site-folder-htdocs")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = htdocs
        picker.begin { result in
            guard result == .OK, let url = picker.url else { return }
            let prefix = htdocs.standardizedFileURL.path + "/"
            let chosen = url.standardizedFileURL.path
            if chosen.hasPrefix(prefix) {
                selectedPath = String(chosen.dropFirst(prefix.count))
                folderError = nil
            } else {
                selectedPath = ""
                folderError = appText("sitePanels.choose-folder-htdocs")
            }
        }
    }
}

struct SiteDeletionPanel: View {
    let review: DashboardModel.DeleteReview
    @ObservedObject var model: DashboardModel
    @State private var trashFolder = false

    var body: some View {
        let plan = (trashFolder ? review.trashFolder : nil) ?? review.keepFolder
        DashboardPanel(title: appText("sitePanels.delete-site"), close: { model.deleteReview = nil }) {
            if review.keepFolder.isWordPress {
                Toggle(appText("sitePanels.move-wordpress-folder-to-trash"), isOn: $trashFolder)
                    .disabled(review.trashFolder == nil || plan.blocked != nil)
            } else if review.trashFolder != nil {
                Toggle(appText("sitePanels.move-folder-trash-as-well"), isOn: $trashFolder)
            }
            Text(appText("sitePanels.items-delete")).font(.headline)
            ForEach(plan.removes, id: \.self) { Text($0) }
            if !plan.keeps.isEmpty {
                Text(appText("sitePanels.items-keep")).font(.headline)
                ForEach(plan.keeps, id: \.self) { Text($0) }
            }
            if let blocked = plan.blocked {
                Label(blocked, systemImage: "exclamationmark.triangle")
            }
            HStack {
                Spacer()
                Button(appText("sitePanels.delete"), role: .destructive) { model.deleteSite(review, trashFolder: trashFolder) }
                    .disabled(model.busy || plan.blocked != nil)
            }
        }
    }
}

struct SiteConnectionPanel: View {
    let info: DashboardModel.ConnectionInfo
    let close: () -> Void
    @State private var showPassword = false

    var body: some View {
        DashboardPanel(title: appText("dashboardView.connection-details"), close: close) {
            if let connection = info.connection {
                connectionRow(appText("sitePanels.database-name"), connection.database)
                connectionRow(appText("sitePanels.user"), connection.user)
                connectionRow(appText("sitePanels.password"), connection.password, display: showPassword ? nil : "••••••••")
                Toggle(appText("sitePanels.show-password"), isOn: $showPassword)
                connectionRow(appText("sitePanels.socket"), connection.socket)
                connectionRow(appText("sitePanels.host"), connection.host)
            } else {
                Text(appText("sitePanels.no-connection-settings-exist-this-mac-start"))
            }
        }
    }

    private func connectionRow(_ title: String, _ value: String, display: String? = nil) -> some View {
        LabeledContent(title) {
            Text(display ?? value).textSelection(.enabled)
            Button(appText("application.copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }.accessibilityLabel(appText("sitePanels.copy", String(describing: title)))
        }
    }
}
