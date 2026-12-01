import AppKit
import LocalWebCore
import SwiftUI

struct DashboardView: View {
    @State private var confirmingLatest = false
    @ObservedObject var model: DashboardModel
    @State private var showsAllPHP: Bool
    @State private var softwareWindow: NSWindow?

    init(model: DashboardModel, showsAllPHP: Bool = false) {
        self.model = model
        _showsAllPHP = State(initialValue: showsAllPHP)
    }

    private var mode: StackMode { model.requestedMode ?? model.status?.mode ?? .site }
    private var php: String? { model.requestedPHP ?? model.status?.php ?? model.availablePHP.last?.series }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Local Web Stack").font(.title2.bold())
                Spacer()
                Button(appText("dashboardView.redetect-php"), action: model.reloadPHP).disabled(model.busy).fixedSize()
                Button(appText("dashboardView.check-required-software"), action: showSoftware).disabled(model.busy).fixedSize()
                Button(appText("application.help")) { model.showingHelp = true }.fixedSize()
                Button(appText("dashboardView.diagnostics")) {
                    model.panel = .diagnostics
                    model.readDiagnostics()
                }.disabled(model.busy)
                Button(appText("dashboardView.settings"), action: model.openSettings).disabled(model.busy)
            }
            .padding(16)
            Divider()
            if let warning = model.environmentWarning {
                Text(warning).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                Divider()
            }
            services
            Divider()
            if let configuration = model.configuration {
                ForEach(configuration.sites) { site in
                    if let failure = site.saveFailure {
                        Text("\(site.name) (\(site.id)) — \(failure)").foregroundStyle(.secondary)
                    }
                }
                ForEach(configuration.recoveryProblems, id: \.self) { Text($0).textSelection(.enabled) }
                ForEach(configuration.interruptedRestores, id: \.self) { id in
                    HStack {
                        Text(appText("dashboardView.interrupted-restore", String(describing: id)))
                        Button(appText("dashboardView.resume-restore")) { model.resumeRestore(id) }.disabled(model.busy)
                        Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(id) }.disabled(model.busy)
                    }
                }
                ForEach(configuration.interruptedDeletions, id: \.self) { id in
                    HStack {
                        Text(appText("dashboardView.interrupted-deletion", String(describing: id)))
                        Button(appText("dashboardView.finish-deletion")) { model.reviewResume(id) }.disabled(model.busy)
                    }
                }
                launchControls(configuration)
                Divider()
                HSplitView {
                    siteList(configuration.sites).frame(minWidth: 380, idealWidth: 465)
                    if let site = model.selectedSite {
                        detail(site).id(site.id).frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text(Localization.selectSite).foregroundStyle(.secondary)
                            .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Text(appText("dashboardView.set-data-folder-this-mac")).font(.headline)
                    Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
                    Button(appText("dashboardView.choose-data-folder"), action: chooseSharedRoot).disabled(model.busy)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                if let operation = model.operation {
                    ProgressView().controlSize(.small)
                    Text(operation)
                } else if let message = model.message {
                    Text(message).textSelection(.enabled)
                } else if model.configuration?.sites.contains(where: \.usesDatabase) == true {
                    Text(Localization.syncReminder)
                }
                Spacer()
            }.foregroundStyle(.secondary).font(.callout)
                .padding(.horizontal, 16).frame(minHeight: 36)
        }
        .frame(minWidth: 800, minHeight: 520)
        .sheet(item: branchSheet) { request in
            BranchGenerationPanel(model: model, id: request.id)
        }
        .sheet(isPresented: $model.showingHelp) {
            DashboardHelp { model.showingHelp = false }
        }
        .sheet(item: $model.panel) { item in
            switch item {
            case .settings:
                SettingsView(model: model, chooseSharedRoot: chooseSharedRoot)
            case .createSite:
                if let shared = model.configuration?.sharedRoot {
                    SiteCreationPanel(model: model, htdocs: shared.appending(path: "htdocs"), close: { model.panel = nil })
                }
            case .importMAMP:
                MAMPImportPanel(model: model, close: { model.panel = nil })
                    .interactiveDismissDisabled(model.mampImportStage != nil)
            case .diagnostics:
                DashboardPanel(title: appText("dashboardView.diagnostics-2"), close: { model.panel = nil }) {
                    if model.diagnostics.isEmpty, model.operation != nil { ProgressView(appText("dashboardView.running-diagnostics")) }
                    Text(model.diagnostics.joined(separator: "\n")).textSelection(.enabled)
                }
            }
        }
        .sheet(item: $model.adoptionReview) { plan in
            DashboardPanel(title: appText("dashboardView.adopt-local-data"), close: { model.adoptionReview = nil }) {
                Text(appText("dashboardView.this-will-adopt-database", String(describing: plan.id), String(describing: plan.database), String(describing: LocalAdoptionPlan.warning)))
                Button(appText("dashboardView.confirm-adopt")) { model.adopt(plan) }
            }
        }
        .sheet(item: $model.resumeReview) { plan in
            DashboardPanel(title: appText("dashboardView.interrupted-deletion-2"), close: { model.resumeReview = nil }) {
                if let blocked = plan.blocked {
                    Text(blocked)
                } else {
                    Text(appText("dashboardView.this-will-finish-deleting-creation-id", String(describing: plan.id), String(describing: plan.creationId)))
                    Button(appText("dashboardView.finish-deletion")) { model.resumeDeletion(plan) }
                }
                Text(appText("dashboardView.discard-deletion-record-detail"))
                Button(appText("dashboardView.discard-deletion-record")) { model.discardDeletionRecord(plan) }
            }
        }
        .sheet(item: $model.archiveReview) { plan in
            DashboardPanel(title: appText("dashboardView.archive-local-data-this-mac"), close: { model.archiveReview = nil }) {
                if !plan.preservesLocalData { Text(appText("dashboardView.local-state-connection-settings-pending-dumps-will", String(describing: plan.id))) }
                if let db = plan.database { Text(appText("dashboardView.database-will-be-dumped-verified-then-database", String(describing: db))) }
                if let reason = plan.retainedReason { Text(reason) }
                Button(appText("dashboardView.archive")) { model.archive(plan) }
            }
        }
        .sheet(item: $model.deleteReview) { review in
            SiteDeletionPanel(review: review, model: model)
        }
        .sheet(item: $model.connectionInfo) { info in
            SiteConnectionPanel(info: info, close: { model.connectionInfo = nil })
        }
        .sheet(item: $model.log) { log in
            DashboardPanel(title: appText("dashboardView.logs", String(describing: serviceName(log.id))), close: { model.log = nil }) {
                Text(log.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
        }
        .alert(appText("dashboardView.cannot-complete-operation"), isPresented: Binding(
            get: { model.alertText != nil }, set: { if !$0 { model.alertText = nil } }
        )) {
            Button(appText("dashboardPanels.close"), role: .cancel) { model.alertText = nil }
        } message: { Text(model.alertText ?? "") }
    }

    private var branchSheet: Binding<DashboardModel.BranchDialog?> {
        let id = model.branchDialog?.id
        return Binding(get: { model.branchDialog }, set: { request in
            if request == nil, let id { model.closeBranchDialog(id) }
        })
    }

    private func launchControls(_ configuration: DashboardConfiguration) -> some View {
        let selectedSite = model.selectedSite
        let running = model.status?.services.filter { $0.state == .running }.map { serviceName($0.service) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker(appText("dashboardView.startup-mode"), selection: Binding(get: { mode }, set: { model.requestedMode = $0 })) {
                    ForEach(StackMode.allCases, id: \.self) { mode in
                        Text(modeName(mode)).tag(mode)
                    }
                }.fixedSize()
                if mode == .apachePHP {
                    Picker(appText("dashboardView.php-series"), selection: Binding(get: { php }, set: { model.requestedPHP = $0 })) {
                        if let php, !model.availablePHP.contains(where: { $0.series == php }) {
                            Text(appText("dashboardView.unavailable", String(describing: php))).tag(Optional(php))
                        } else if php == nil {
                            Text(appText("dashboardView.no-php-fpm-available")).tag(nil as String?)
                        }
                        ForEach(model.availablePHP, id: \.series) { installation in
                            Text(installation.series).tag(Optional(installation.series))
                        }
                    }.fixedSize()
                }
                Button(mode == .site && selectedSite?.published == true && model.apache?.state == .running
                       ? appText("dashboardView.reapply-settings") : appText("dashboardView.start")) {
                    if mode == .site {
                        if let selectedSite { model.start(selectedSite.id) }
                    } else {
                        model.startHtdocs(php: mode == .apachePHP ? php : nil)
                    }
                }.disabled(mode == .site ? selectedSite.map { !model.canStart($0) } ?? true
                           : mode == .apachePHP && !model.availablePHP.contains { $0.series == php })
                Button(appText("dashboardView.stop"), action: model.stop)
                Spacer()
            }.disabled(model.busy)
            Text(running.map { $0.isEmpty ? appText("dashboardView.no-services-running") : appText("dashboardView.running", String(describing: $0.joined(separator: Localization.listSeparator))) }
                 ?? appText("dashboardView.checking-running-services"))
            if mode != .site {
                Text(verbatim: appText("dashboardView.example-url-http-localhost", String(describing: String(configuration.sitePort)))).textSelection(.enabled)
                Text(appText("dashboardView.open-folder-that-uses-database-choose-site"))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func modeName(_ mode: StackMode) -> String {
        switch mode {
        case .site: appText("dashboardView.site")
        case .apache: appText("dashboardView.apache-only")
        case .apachePHP: appText("dashboard.mode.apachePHP")
        }
    }

    private var services: some View {
        let core = ["apache", "mariadb"]
        let phpServices = Array(Set(expectedServices + (model.status?.services.map(\.service) ?? []))
            .subtracting(core)).sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        let crowded = phpServices.count > 3
        let running = phpServices.filter { service in
            (model.serviceTransitions[service] ?? model.status?.services.first { $0.service == service }?.state) == .running
        }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(appText("dashboardView.services")).font(.headline).accessibilityAddTraits(.isHeader)
                if let error = model.statusError {
                    Text(model.status == nil ? error : appText("dashboardView.showing-previous-result", String(describing: error)))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                WrappingRow(spacing: 12) {
                    ForEach(core + (crowded ? [] : phpServices), id: \.self) { service in
                        ServiceTile(service: service, model: model)
                    }
                }
                if crowded {
                    Button {
                        showsAllPHP.toggle()
                    } label: {
                        Label(appText("dashboardView.php-fpm-series-running", String(describing: phpServices.count), String(describing: running)),
                              systemImage: showsAllPHP ? "chevron.down" : "chevron.right")
                    }
                    .fixedSize()
                    .accessibilityValue(showsAllPHP ? appText("dashboardView.expanded") : appText("dashboardView.collapsed"))
                }
            }
            if crowded && showsAllPHP {
                ScrollView {
                    WrappingRow(spacing: 12) {
                        ForEach(phpServices, id: \.self) { service in
                            ServiceTile(service: service, model: model)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 120)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var expectedServices: [String] {
        let series = Set(model.configuration?.sites.compactMap(\.php) ?? []).union(model.availablePHP.map(\.series))
        return series.sorted().map { "php-fpm-\($0)" }
    }

    private func siteList(_ sites: [DashboardSite]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appText("dashboardView.sites")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("dashboardView.import-from-mamp")) {
                    model.resetMAMPImport()
                    model.panel = .importMAMP
                }.disabled(model.busy)
                Button(appText("dashboardView.add-site")) { model.panel = .createSite }.disabled(model.busy)
            }.padding(.horizontal, 16).padding(.top, 12)
            List(sites, selection: Binding(get: { model.selected }, set: { id in
                if id != model.selected { model.selectSite(id) }
            })) { site in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(site.name).font(.headline)
                        Spacer()
                        Text(SitePresentation.publication(published: site.published, apache: model.apache?.state,
                                                          error: model.siteError(site)))
                    }
                    Text(site.url.absoluteString).font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Text(site.php == nil ? appText("dashboardView.static-site") : appText("dashboardView.actual-php", model.siteStatus(site)?.version ?? appText("dashboardView.unverified")))
                        Spacer()
                        Text(model.generationLabels(site).joined(separator: " ／ "))
                    }.font(.callout).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .tag(site.id)
            }.listStyle(.inset)
        }
    }

    private func detail(_ site: DashboardSite) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(site.name).font(.title2.bold())
                        Spacer()
                        Text(site.usesDatabase ? appText("dashboardView.uses-database") : appText("dashboardView.no-database"))
                            .font(.callout).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(site.url.absoluteString).textSelection(.enabled).foregroundStyle(.secondary)
                }
                if let error = model.siteError(site) { Label(error, systemImage: "exclamationmark.triangle") }
                if let series = site.php {
                    phpPicker(site, series: series)
                        .disabled(mode != .site)
                }
                WrappingRow(spacing: 8) {
                    if mode == .site {
                        Button(site.published && model.apache?.state == .running ? appText("dashboardView.reapply-settings") : appText("dashboardView.start")) {
                            model.start(site.id)
                        }.disabled(!model.canStart(site))
                        Button(appText("dashboardView.stop-save")) { model.save(site.id) }
                            .disabled(model.busy || (!site.published && !site.usesDatabase))
                    }
                    Button(appText("dashboardView.open-site")) { NSWorkspace.shared.open(site.url) }
                        .disabled(!site.published || model.apache?.state != .running || model.busy)
                    Menu(appText("dashboardView.logs-2")) {
                        Button("Apache") { model.showLog("apache") }
                        if let series = site.php {
                            Button("PHP-FPM \(series)") { model.showLog("php-fpm-\(series)") }
                        }
                        if site.usesDatabase { Button("MariaDB") { model.showLog("mariadb") } }
                    }.disabled(model.busy)
                }
                branchDetails(site)
                if site.usesDatabase {
                    Button(appText("dashboardView.connection-details")) { model.showConnection(site.id) }.disabled(model.busy)
                }
                if let info = site.generations { generations(info, site: site) }
                Divider()
                if site.canAdoptLocalData {
                    Button(appText("dashboardView.adopt-local-data-2")) { model.reviewAdoption(site.id) }.disabled(model.busy)
                }
                if site.canArchiveLocalData {
                    Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(site.id) }.disabled(model.busy)
                }
                Button(appText("dashboardView.delete-site")) { model.reviewDeletion(site.id) }.disabled(model.busy)
            }.padding(.horizontal, 18).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(appText("dashboardView.restore-selected-generation"), isPresented: Binding(
            get: { model.restore != nil }, set: { if !$0 { model.restore = nil } }
        ), presenting: model.restore) { choice in
            Button(appText("dashboardView.restore"), role: .destructive) { model.restore(site.id, generation: choice.id) }
            Button(appText("application.cancel"), role: .cancel) {}
        } message: { _ in
            Text(appText("dashboardView.site-will-stop-selected-generation-will-replace"))
        }
    }

    @ViewBuilder
    private func branchDetails(_ site: DashboardSite) -> some View {
        if let reason = model.selectedBranchReason {
            Text(reason).foregroundStyle(.secondary)
        }
        if model.selectedCanChooseBranch {
            Button(appText("dashboardView.choose-branch")) { model.openBranchDialog(site.id) }
                .disabled(model.busy)
        }
        if let error = model.selectedBranchError {
            Label(error, systemImage: "exclamationmark.triangle")
            Text(appText("dashboardView.branch-retry")).foregroundStyle(.secondary)
            Button(appText("dashboardView.recheck-generations"), action: model.recheckGenerations)
                .disabled(model.busy)
        }
        if let adopted = model.selectedAdoptedBranch {
            Text(appText("dashboardView.branch-adopted",
                         AppLocalization.date(adopted.createdAt), adopted.host, adopted.id))
                .textSelection(.enabled)
            if let backup = model.selectedBranchBackup {
                Text(appText("dashboardModel.archive-location", backup.path)).textSelection(.enabled)
            }
        }
    }

    private func phpPicker(_ site: DashboardSite, series: String) -> some View {
        let missing = !model.availablePHP.contains { $0.series == series }
        return VStack(alignment: .leading, spacing: 5) {
            Picker(appText("dashboardView.php-series"), selection: Binding(get: { series }, set: { model.changePHP(site.id, to: $0) })) {
                if missing { Text(appText("dashboardView.php-was-not-found", String(describing: series))).tag(series) }
                ForEach(model.availablePHP, id: \.series) { php in
                    Text(appText("dashboard.php.seriesAndVersion", String(describing: php.series), String(describing: php.version))).tag(php.series)
                }
            }.disabled(model.busy)
            Text(appText("dashboardView.php-detected-through-apache", model.siteStatus(site)?.version ?? appText("dashboardView.unverified")))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func generations(_ info: SiteGenerations, site: DashboardSite) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text(appText("dashboardView.database-generations")).font(.headline)
                Button(appText("dashboardView.save-database")) { model.saveSnapshot(site.id) }.disabled(model.busy).fixedSize()
                Button(appText("dashboardView.recheck-generations"), action: model.recheckGenerations)
                    .disabled(model.busy).fixedSize()
            }
            Text(model.generationLabels(site).joined(separator: " ／ "))
            if let current = info.entries.first(where: { $0.id == info.local }) {
                Text(appText("dashboardView.saved-generation", String(describing: current.id)))
                    .font(.callout).textSelection(.enabled)
                let date = AppLocalization.date(current.createdAt)
                Text(model.isPublished(site) ? appText("dashboardView.saved-site-running", date) : appText("dashboardView.saved", date))
                    .foregroundStyle(.secondary)
            }
            if let reason = info.blocked, !info.branched, info.issues.isEmpty { Text(reason).foregroundStyle(.secondary) }
            if info.unsaved, info.newer, let latest = info.latest {
                if let local = info.entries.first(where: { $0.id == info.local }) {
                    Text(appText("dashboardView.local-generation-details", local.id, AppLocalization.date(local.createdAt), local.host))
                        .textSelection(.enabled)
                }
                Text(appText("dashboardView.latest-generation-details", latest.id, AppLocalization.date(latest.createdAt), latest.host))
                    .textSelection(.enabled)
                if info.canStartFromLatest, let local = info.local {
                    Button(appText("dashboardView.start-from-latest")) { confirmingLatest = true }
                        .disabled(model.busy)
                        .confirmationDialog(appText("dashboardView.start-from-latest"), isPresented: $confirmingLatest) {
                            Button(appText("dashboardView.start-from-latest"), role: .destructive) {
                                model.startFromLatest(site.id, local: local, latest: latest, reviewedHistory: info.fingerprint)
                            }
                            Button(appText("application.cancel"), role: .cancel) {}
                        } message: {
                            Text(appText("dashboardView.start-from-latest-confirmation"))
                        }
                }
            }
            ForEach(Array(((info.branched ? [] : info.issues) + info.uploadWarnings).enumerated()), id: \.offset) { item in
                Text(item.element).foregroundStyle(.secondary)
            }
            if !info.issues.isEmpty { Text(appText("dashboardView.wait-for-sync-and-recheck")) }
            if (info.branched && info.adoptedBranch == nil) || !info.issues.isEmpty || info.unsaved && info.newer {
                Button(appText("dashboardView.save-local-changes")) { model.save(site.id) }
                    .disabled(model.busy || (!info.unsaved && !info.pending))
            }
            ForEach(info.entries) { generation in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(generation.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Text(AppLocalization.date(generation.createdAt) + "  " + generation.host).foregroundStyle(.secondary)
                        Text(appText("dashboardView.parent-generation", generation.parent ?? appText("dashboardView.none"))).foregroundStyle(.secondary)
                    }.font(.callout)
                    Spacer()
                    if generation.pruned {
                        Text(appText("retention.pruned")).foregroundStyle(.secondary)
                    } else {
                        Button(appText("dashboardView.restore-2")) { model.restore = generation }
                            .disabled(!model.canRestore(generation, in: info))
                    }
                }.padding(.vertical, 4)
            }
        }
    }

    private func chooseSharedRoot() {
        let picker = NSOpenPanel()
        picker.title = appText("dashboardView.choose-data-folder-2")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = model.configuration?.sharedRoot
        model.choosingSharedRoot = true
        picker.begin { result in
            model.choosingSharedRoot = false
            if result == .OK, let url = picker.url { model.setSharedRoot(url) }
        }
    }

    private func showSoftware() {
        model.checkSoftware(htdocsPHP: model.requestedPHP ?? model.status?.php ?? (mode == .apachePHP ? php : nil))
        if let softwareWindow {
            softwareWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow()
        window.styleMask = [.titled, .closable]
        window.title = appText("dashboardPanels.required-software")
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SoftwareWindowContent(model: model) { [weak window] in
            window?.close()
        })
        window.setContentSize(NSSize(width: 660, height: 435))
        window.center()
        softwareWindow = window
        window.makeKeyAndOrderFront(nil)
    }
}

private struct SoftwareWindowContent: View {
    @ObservedObject var model: DashboardModel
    let close: () -> Void

    var body: some View {
        SoftwareCheckPanel(report: model.softwareReport, checking: model.checkingSoftware, close: close)
    }
}

private struct WrappingRow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x = frame.maxX + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}

private struct ServiceTile: View {
    let service: String
    @ObservedObject var model: DashboardModel
    @State private var showDetails = false
    private var status: ServiceStatus? { model.status?.services.first { $0.service == service } }
    private var transition: ServiceState? { model.serviceTransitions[service] }
    private var state: ServiceState? { transition ?? status?.state }
    private var stateLabel: String {
        ServicePresentation.label(state: status?.state, transition: transition, failed: model.statusError != nil)
    }
    private var version: String? {
        guard service == "apache" || service == "mariadb" else { return nil }
        return model.serviceVersions[service]?.label ?? appText("dashboardView.checking")
    }

    var body: some View {
        Button { showDetails = true } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(serviceName(service)).font(.headline)
                Label(stateLabel, systemImage: icon)
                    .foregroundStyle(state == .running ? Color.green : Color.secondary)
                if let version { Text(appText("dashboardView.version", String(describing: version))).font(.callout).foregroundStyle(.secondary) }
            }.fixedSize(horizontal: true, vertical: true)
                .padding(8).frame(minWidth: 125, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(status == nil && transition == nil)
        .popover(isPresented: $showDetails) {
            VStack(alignment: .leading, spacing: 10) {
                Text(serviceName(service)).font(.headline)
                Text(stateLabel)
                if let status { Text(appText("dashboardView.last-checked", AppLocalization.date(status.checkedAt))) }
                Text(status?.error ?? appText("dashboardView.no-recent-errors")).textSelection(.enabled)
                Button(appText("dashboardView.open-logs")) { showDetails = false; model.showLog(service) }.disabled(model.busy)
            }.padding(16).frame(width: 305, alignment: .leading)
        }
    }

    private var icon: String {
        switch state {
        case .running: return "checkmark.circle.fill"
        case .stopped: return "stop.circle"
        case .failed, .unresponsive: return "exclamationmark.triangle"
        case .starting, .stopping, nil: return "clock"
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var model: DashboardModel
    let chooseSharedRoot: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var site = ""
    @State private var health = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(appText("dashboardView.settings")).font(.headline)
                LabeledContent(appText("dashboardView.data-folder"), value: model.configuration?.sharedRoot.path ?? appText("dashboardView.unset")).textSelection(.enabled)
                Button(appText("dashboardView.choose-folder"), action: chooseSharedRoot).disabled(model.busy)
                Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
                localEnvironment
                if model.configuration != nil {
                    retentionSettings
                    TextField(appText("dashboardView.site-port"), text: $site)
                    TextField(appText("dashboardView.health-check-port"), text: $health)
                    Button(appText("dashboardView.apply-ports")) {
                        if let site = UInt16(site), let health = UInt16(health) { model.setPorts(site: site, health: health) }
                    }.disabled(model.busy || UInt16(site) == nil || UInt16(health) == nil)
                }
                if let operation = model.operation { ProgressView(operation) }
                if let error = model.alertText {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                HStack { Spacer(); Button(appText("dashboardPanels.close")) { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .padding(20)
        }
        .frame(width: 560, height: 510)
        .onAppear {
            model.environmentError = nil
            site = model.configuration.map { String($0.sitePort) } ?? "18080"
            health = model.configuration.map { String($0.healthPort) } ?? "18079"
        }
    }

    @State private var confirmPruning = false

    @ViewBuilder private var retentionSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(appText("retention.title")).font(.headline)
            Button(appText("dashboardView.recheck-generations"), action: model.refreshRetention)
                .disabled(model.busy)
            if let overview = model.retention {
                if let confirmation = overview.confirmation {
                    Text(appText("retention.confirmed", confirmation.host, AppLocalization.date(confirmation.date),
                                 confirmation.version, confirmation.build))
                    Button(appText("retention.disable")) { model.confirmPruning(false) }
                } else {
                    Text(appText("retention.disabled"))
                    Button(appText("retention.enable")) { confirmPruning = true }
                        .confirmationDialog(appText("retention.enable"), isPresented: $confirmPruning) {
                            Button(appText("retention.confirm")) { model.confirmPruning(true) }
                            Button(appText("application.cancel"), role: .cancel) {}
                        } message: { Text(appText("retention.warning")) }
                }
                Text(appText("retention.protection")).font(.callout)
                ForEach(overview.sites) { usage in RetentionSiteView(model: model, usage: usage) }
                Text(appText("retention.unknown", String(overview.unidentified.count), retentionBytes(overview.unidentifiedBytes)))
                if !overview.unidentified.isEmpty {
                    Text(overview.unidentified.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                }
            }
        }
        .disabled(model.busy)
        .onAppear { model.refreshRetention() }
        Divider()
    }

    private var localEnvironment: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(appText("environment.title")).font(.headline)
            LabeledContent(appText("environment.current"), value: model.stack.home.path).textSelection(.enabled)
            LabeledContent(appText("environment.default"), value: "~/Documents/LocalWeb")
            if model.environmentOverride {
                Text(appText("environment.override")).font(.callout)
            } else {
                if let pending = model.pendingEnvironment {
                    LabeledContent(appText("environment.pending"), value: pending.path).textSelection(.enabled)
                }
                HStack {
                    Button(appText("environment.choose"), action: chooseLocalEnvironment)
                    if model.pendingEnvironment != nil {
                        Button(appText("environment.cancel"), action: model.cancelEnvironmentSwitch)
                    }
                }
                .disabled(model.busy)
                if let error = model.environmentError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                Text(appText("environment.timing")).font(.callout)
                Text(appText("environment.behavior")).font(.callout)
            }
            Divider()
        }
    }

    private func chooseLocalEnvironment() {
        model.environmentError = nil
        let picker = NSOpenPanel()
        picker.title = appText("environment.title")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.directoryURL = (model.pendingEnvironment ?? model.stack.home).deletingLastPathComponent()
        picker.begin { result in
            if result == .OK, let url = picker.url { model.scheduleEnvironment(url) }
        }
    }
}

private func serviceName(_ service: String) -> String {
    switch service {
    case "apache": return "Apache"
    case "mariadb": return "MariaDB"
    default: return "PHP-FPM " + service.replacingOccurrences(of: "php-fpm-", with: "")
    }
}

private func retentionBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

private struct RetentionSiteView: View {
    @ObservedObject var model: DashboardModel
    let usage: RetentionUsage
    @State private var shared = ""
    @State private var backups = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(appText("retention.shared-limit")) { TextField("", text: $shared).frame(width: 55) }
                LabeledContent(appText("retention.local-limit")) { TextField("", text: $backups).frame(width: 55) }
                Button(appText("retention.apply")) { model.setRetention(site: usage.id, shared: shared, backups: backups) }
                Text(appText("retention.archive-usage", String(usage.archives), retentionBytes(usage.archiveBytes), String(usage.pruned)))
                Text(appText("retention.backup-usage", String(usage.backups), retentionBytes(usage.backupBytes)))
                Text(appText("retention.excess", String(max(0, usage.archives - usage.sharedLimit)),
                             String(max(0, usage.backups - usage.protectedBackups.count - usage.backupLimit))))
                if let last = usage.lastCleanup { Text(appText("retention.last", last)) }
                if !usage.protectedBackups.isEmpty {
                    Text(appText("retention.protected-backups"))
                    Text(usage.protectedBackups.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                }
                if let reason = usage.deferred {
                    Text(appText("retention.deferred", reason))
                } else {
                    Text(appText("retention.preview", String(usage.candidates.count), retentionBytes(usage.reclaimableBytes),
                                 String(usage.backupCandidates.count), retentionBytes(usage.reclaimableBackupBytes)))
                    if !usage.candidates.isEmpty || !usage.backupCandidates.isEmpty {
                        Text((usage.candidates + usage.backupCandidates).joined(separator: "\n")).font(.caption).textSelection(.enabled)
                    }
                    Button(appText("retention.run")) { model.prune(usage) }
                        .disabled(usage.backupCandidates.isEmpty && (usage.candidates.isEmpty || model.retention?.confirmation == nil))
                }
            }
        } label: { Text("\(usage.name) (\(usage.id))") }
        .onAppear {
            shared = String(usage.sharedLimit)
            backups = String(usage.backupLimit)
        }
        .onChange(of: usage.sharedLimit) { shared = String($0) }
        .onChange(of: usage.backupLimit) { backups = String($0) }
    }
}

private struct BranchGenerationPanel: View {
    @ObservedObject var model: DashboardModel
    let id: UUID

    var body: some View {
        if let request = model.branchDialog, request.id == id {
            DashboardPanel(title: appText("dashboardView.branch-dialog-title", request.name, request.site),
                           close: { model.closeBranchDialog(id) }) {
                if let head = request.choice {
                    Text(appText("dashboardView.adopt-branch-confirmation",
                                 AppLocalization.date(head.createdAt), head.host, head.id))
                    Button(appText("dashboardView.adopt-branch"), role: .destructive) { model.adoptBranch(id) }
                    Button(appText("application.cancel")) { model.closeBranchDialog(id) }
                } else {
                    ForEach(request.candidates) { head in
                        let label = appText("dashboardView.branch-candidate",
                                            AppLocalization.date(head.createdAt), head.host, head.id)
                        Button(head.id == request.local ? appText("dashboardView.local-candidate", label) : label) {
                            model.chooseBranchCandidate(head.id, in: id)
                        }
                    }
                }
            }
        }
    }
}
