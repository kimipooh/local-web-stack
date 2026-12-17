import AppKit
import LocalWebCore
import SwiftUI

struct DashboardView: View {
    @State private var confirmingLatest = false
    @ObservedObject var model: DashboardModel
    @State private var showsAllPHP: Bool
    @State private var softwareWindow: NSWindow?
    @State private var upperContentHeight: CGFloat?

    init(model: DashboardModel, showsAllPHP: Bool = false) {
        self.model = model
        _showsAllPHP = State(initialValue: showsAllPHP)
    }

    private var mode: StackMode { model.launchMode }
    private var php: String? { model.requestedPHP ?? model.status?.php ?? model.availablePHP.last?.series }

    var body: some View {
        GeometryReader { geometry in
            dashboard(width: geometry.size.width, height: geometry.size.height)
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
            case .settings, .databaseAdminSettings:
                SettingsView(model: model, chooseSharedRoot: chooseSharedRoot, focusDatabaseAdmin: item == .databaseAdminSettings)
            case .createSite:
                if let shared = model.configuration?.sharedRoot {
                    SiteCreationPanel(model: model, htdocs: shared.appending(path: "htdocs"), close: { model.panel = nil })
                }
            case .importMAMP:
                MAMPImportPanel(model: model, close: { model.panel = nil })
                    .interactiveDismissDisabled(model.mampImportStage != nil)
            case .backup:
                SiteBackupPanel(model: model).interactiveDismissDisabled()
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
                if let saved = plan.fullBackup { SavedBackupView(saved: saved, pinned: plan.backupPinned) }
                if let blocked = plan.blocked {
                    Text(blocked)
                } else {
                    Text(appText("dashboardView.this-will-finish-deleting-creation-id", String(describing: plan.id), String(describing: plan.creationId)))
                    if plan.mayReviewAgain == true {
                        Button(appText("dashboardView.review-deletion-again")) { model.reviewDeletion(plan.id) }
                    }
                    Button(appText("dashboardView.finish-deletion"), role: .destructive) { model.resumeDeletion(plan) }
                }
                Text(appText("dashboardView.discard-deletion-record-detail"))
                Button(appText("dashboardView.discard-deletion-record"), role: .destructive) { model.discardDeletionRecord(plan) }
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
        .sheet(isPresented: Binding(get: { model.deletionPresented }, set: { if !$0 { model.closeDeletion() } }),
               onDismiss: model.deletionDidClose) {
            SiteDeletionPanel(model: model).interactiveDismissDisabled()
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

    private func dashboard(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
            Divider()
            quitProgress
            if model.recoveryBlocked {
                HStack {
                    Label(appText(model.recoveries.isEmpty ? "backup.checkPending" : "backup.interrupted"),
                          systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    Text(appText("backup.blocked")).font(.callout)
                    Spacer()
                    Button(appText("backup.recovery")) { model.openBackup(.recovery) }.disabled(!model.canOpenBackup)
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
            if let configuration = model.configuration {
                GeometryReader { middle in
                    let available = max(0, middle.size.height - 1)
                    let upperLimit = max(0, available - height / 2)
                    let upperHeight = min(upperContentHeight ?? upperLimit, upperLimit)
                    VStack(spacing: 0) {
                        upperScroll(compact: width <= 800).frame(height: upperHeight)
                        Divider().frame(height: 1)
                        HSplitView {
                            siteList(configuration.sites).frame(minWidth: 380, idealWidth: 465)
                            if let site = model.selectedSite {
                                detail(site).id(site.id).frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                Text(Localization.selectSite).foregroundStyle(.secondary)
                                    .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }.frame(height: available - upperHeight).clipped()
                            .accessibilityIdentifier("dashboard-sites")
                    }
                }
            } else {
                upperScroll(compact: width <= 800)
                Divider()
                VStack(spacing: 12) {
                    Text(appText("dashboardView.set-data-folder-this-mac")).font(.headline)
                    Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
                    Button(appText("dashboardView.choose-data-folder"), action: chooseSharedRoot)
                        .disabled(model.busy || model.recoveryBlocked)
                    if model.statusError == nil {
                        backupEntries.disabled(!model.canOpenBackup || model.recoveryBlocked)
                    } else {
                        Button(appText("dashboardView.reload-sites"), action: model.reloadSites).disabled(model.busy)
                    }
                    Button(appText("archives.manage"), action: model.openArchives).disabled(!model.canOpenBackup)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                if model.quitState == .idle, let operation = model.operation {
                    ProgressView().controlSize(.small)
                    Text(operation).lineLimit(1)
                } else if let message = model.message {
                    Label(message.components(separatedBy: .newlines).first ?? message,
                          systemImage: model.messageNeedsAttention ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .symbolRenderingMode(.multicolor).lineLimit(1)
                    Button(appText("databaseAdmin.details")) { model.log = .init(id: "result", text: message) }
                        .fixedSize()
                } else if model.selectedSite?.startBlocker == nil,
                          model.configuration?.sites.contains(where: { $0.usesDatabase }) == true {
                    Text(Localization.syncReminder).lineLimit(1)
                }
                Spacer()
            }.foregroundStyle(.secondary).font(.callout)
                .padding(.horizontal, 16).frame(minHeight: 36)
        }
    }

    private func upperScroll(compact: Bool) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                services(compact: compact)
                if let configuration = model.configuration {
                    Divider()
                    controls(configuration)
                }
                Divider()
                warnings
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { height in
                upperContentHeight = height
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Local Web Stack").font(.title2.bold())
            Spacer()
            Button(appText("dashboardView.redetect-php"), action: model.reloadPHP).disabled(model.busy).fixedSize()
            Button(appText("dashboardView.check-required-software"), action: showSoftware).disabled(model.busy).fixedSize()
            Button(appText("application.help")) { model.showingHelp = true }
                .disabled(model.quitState != .idle).fixedSize()
            Button(appText("dashboardView.diagnostics")) {
                model.panel = .diagnostics
                model.readDiagnostics()
            }.disabled(model.busy)
            Button(appText("dashboardView.settings"), action: model.openSettings).disabled(model.busy)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder
    private var quitProgress: some View {
        if let progress = model.quitProgressLabel {
            HStack {
                ProgressView().controlSize(.small)
                Text(progress)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background {
                if model.quitState == .preparing {
                    QuitPreparationFrame(drawn: model.recordQuitPreparationFrame)
                        .accessibilityHidden(true)
                }
            }
            Divider()
        }
    }

    @ViewBuilder
    private var warnings: some View {
        if let error = model.resolutionRecordError {
            HStack {
                Label(error, systemImage: "exclamationmark.triangle")
                Button(appText("dashboardView.recheck-generations"), action: model.reloadSites).disabled(model.busy)
            }.padding(.vertical, 4)
        }
        ForEach(model.resolutionRecords, id: \.record.operationID) { item in
            HStack {
                Label(appText("resolution.interrupted", item.record.siteID), systemImage: "exclamationmark.triangle")
                    .lineLimit(2).truncationMode(.middle).help(item.record.siteID)
                Button(DataPresentation.action(item.nextAction)) { model.openRecord(item) }
                    .disabled(!model.canOpenBackup)
            }.padding(.vertical, 4)
        }
        if let warning = model.environmentWarning {
            Text(warning).foregroundStyle(.orange).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            Divider()
        }
        if let configuration = model.configuration {
            ForEach(configuration.sites) { site in
                if let failure = site.saveFailure {
                    HStack {
                        ScrollView { DatabaseAdminText("\(site.name) (\(site.id)) — \(failure)") }
                            .frame(maxHeight: 72).foregroundStyle(.secondary)
                        Button(appText("dashboardView.save-error-log")) {
                            model.log = .init(id: "save", text: "\(site.name) (\(site.id))\n\(failure)")
                        }
                    }
                }
            }
            ForEach(configuration.recoveryProblems, id: \.self) { Text($0).textSelection(.enabled) }
            ForEach(configuration.interruptedRestores, id: \.self) { id in
                if !model.blocksSite(id) {
                    WrappingRow(spacing: 6) {
                        Text(appText("dashboardView.interrupted-restore", String(describing: id)))
                        Button(appText("dashboardView.resume-restore")) { model.resumeRestore(id) }.disabled(model.busy)
                        if model.canManageSite(id) {
                            Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(id) }.disabled(model.busy)
                        }
                    }
                }
            }
            ForEach(configuration.interruptedDeletions, id: \.self) { id in
                HStack {
                    Text(appText("dashboardView.interrupted-deletion", String(describing: id)))
                    Button(appText("dashboardView.finish-deletion")) { model.reviewResume(id) }
                        .disabled(model.busy || !model.canReviewDeletion(id))
                }
            }
        }
    }

    private func controls(_ configuration: DashboardConfiguration) -> some View {
        HStack(alignment: .top, spacing: 0) {
            launchControls(configuration).frame(maxWidth: .infinity)
            Divider()
            DatabaseAdminPanel(model: model).disabled(model.recoveryBlocked).frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func launchControls(_ configuration: DashboardConfiguration) -> some View {
        let selectedSite = model.regularLaunchSite
        return VStack(alignment: .leading, spacing: 4) {
            Text(appText("dashboardView.regular-stack-controls")).font(.subheadline.bold())
                .accessibilityAddTraits(.isHeader)
            WrappingRow(spacing: 6) {
                Picker(appText("dashboardView.startup-mode"), selection: Binding(get: { mode }, set: model.selectLaunchMethod)) {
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
            }.disabled(model.busy)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    if mode == .site {
                        if let selectedSite { model.start(selectedSite.id) }
                    } else {
                        model.startHtdocs(php: mode == .apachePHP ? php : nil)
                    }
                } label: {
                    if let selectedSite, StartPresentation(selectedSite)?.mismatch == true, mode == .site {
                        ViewThatFits(in: .horizontal) {
                            Text(model.regularStartLabel).fixedSize()
                            Text(appText("dashboardView.start") + " · " + selectedSite.id)
                        }
                    } else {
                        Text(model.regularStartLabel).lineLimit(1).truncationMode(.middle)
                    }
                }
                .help(model.regularStartLabel)
                .disabled(mode == .site ? selectedSite.map { !model.canStart($0) } ?? true
                           : model.recoveryBlocked || mode == .apachePHP && !model.availablePHP.contains { $0.series == php })
                if mode == .site, selectedSite.flatMap(StartPresentation.init)?.mismatch != true,
                   let text = model.startExplanation(selectedSite) {
                    Text(text).fixedSize(horizontal: false, vertical: true)
                }
                Button(model.regularStopLabel, action: model.stop)
                    .disabled(model.recoveryBlocked)
                    .help(model.regularStopLabel)
                    .fixedSize()
            }.disabled(model.busy)
            if mode != .site {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                    GridRow {
                        Text(appText("dashboardView.document-root"))
                        Text(verbatim: configuration.documentRoot.path)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .help(configuration.documentRoot.path)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(appText("dashboardView.open-folder")) { NSWorkspace.shared.open(configuration.documentRoot) }
                            .fixedSize()
                    }
                    GridRow {
                        Text(appText("dashboardView.access-url"))
                        Text(verbatim: configuration.accessURL.absoluteString).textSelection(.enabled)
                        Button(appText("dashboardView.open-browser")) { NSWorkspace.shared.open(configuration.accessURL) }
                            .fixedSize().disabled(!model.canOpenHtdocs)
                    }
                }
                Text(appText("dashboardView.open-folder-that-uses-database-choose-site"))
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func modeName(_ mode: StackMode) -> String {
        switch mode {
        case .site: appText("dashboardView.site")
        case .apache: appText("dashboardView.apache-only")
        case .apachePHP: appText("dashboard.mode.apachePHP")
        }
    }

    private func services(compact: Bool) -> some View {
        let groups = model.serviceGroups
        let crowded = groups.php.count > (compact ? 2 : 3)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                serviceGroup("dashboardView.services-web", tiles: groups.web)
                serviceGroup("dashboardView.services-database", tiles: groups.database)
                VStack(alignment: .leading, spacing: 3) {
                    serviceHeading("dashboardView.services-php")
                    if crowded {
                        Button {
                            showsAllPHP.toggle()
                        } label: {
                            Label(appText("dashboardView.php-fpm-series-running",
                                          String(groups.php.count), String(groups.php.filter(\.running).count)),
                                  systemImage: showsAllPHP ? "chevron.down" : "chevron.right")
                        }
                        .accessibilityValue(showsAllPHP ? appText("dashboardView.expanded") : appText("dashboardView.collapsed"))
                    }
                    if !crowded || showsAllPHP { serviceTiles(groups.php) }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            if let error = model.statusError {
                Text(model.status == nil ? error : appText("dashboardView.showing-previous-result", error))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).help(error)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(appText("dashboardView.services")))
    }

    private func serviceHeading(_ key: String) -> some View {
        Text(appText(key)).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
    }

    private func serviceGroup(_ key: String, tiles: [DashboardServiceGroups.Tile]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            serviceHeading(key)
            serviceTiles(tiles)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func serviceTiles(_ tiles: [DashboardServiceGroups.Tile]) -> some View {
        ForEach(tiles) { tile in
            ServiceTile(tile: tile, model: model)
        }
    }

    private var backupEntries: some View {
        Button(appText("backup.open")) { model.openBackup(.vault(nil)) }
    }

    private func siteList(_ sites: [DashboardSite]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appText("dashboardView.sites")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("dashboardView.reload-sites"), action: model.reloadSites).disabled(model.busy)
                Button(appText("dashboardView.import-from-mamp")) {
                    model.resetMAMPImport()
                    model.panel = .importMAMP
                }.disabled(model.busy)
                Button(appText("dashboardView.add-site")) { model.panel = .createSite }.disabled(model.busy)
            }.controlSize(.small).padding(.horizontal, 16).padding(.top, 12)
            if sites.isEmpty { Spacer() } else { registeredSites(sites) }
            backupEntries.controlSize(.small).disabled(!model.canOpenBackup)
                .padding(.horizontal, 16).padding(.vertical, 6)
        }
    }

    private func registeredSites(_ sites: [DashboardSite]) -> some View {
        List(sites, selection: Binding(get: { model.selected }, set: { id in
            if id != model.selected { model.selectSite(id) }
        })) { site in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(site.name.isEmpty ? site.id : site.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text(SitePresentation.publication(published: site.published, apache: model.apache?.state,
                                                      error: model.siteError(site)))
                }
                Text(site.url.absoluteString).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Text(site.php == nil ? appText("dashboardView.static-site") : appText("dashboardView.actual-php", model.siteStatus(site)?.version ?? appText("dashboardView.unverified")))
                    Spacer()
                    if let reason = StartPresentation(site) {
                        Label(reason.label, systemImage: "exclamationmark.triangle")
                    } else {
                        Text(model.generationLabels(site).joined(separator: " ／ "))
                    }
                }.font(.callout).foregroundStyle(.secondary)
                if let reason = StartPresentation(site), reason.blocker != .unsaved, !reason.mismatch,
                   site.generations?.unsaved == true || model.isPublished(site) || site.saveFailure != nil {
                    Text(model.generationLabels(site).joined(separator: " ／ ")).font(.callout)
                }
            }
            .padding(.vertical, 4)
            .tag(site.id)
        }.listStyle(.inset).disabled(model.backupRunning)
    }

    private func detail(_ site: DashboardSite) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(site.name.isEmpty ? site.id : site.name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Text(site.usesDatabase ? appText("dashboardView.uses-database") : appText("dashboardView.no-database"))
                            .font(.callout).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(site.url.absoluteString).textSelection(.enabled).foregroundStyle(.secondary)
                }
                if let reason = StartPresentation(site) {
                    StartBlockerBanner(model: model, site: site, reason: reason)
                } else if let error = model.siteError(site) { Label(error, systemImage: "exclamationmark.triangle") }
                if model.siteStatus(site)?.pageCheckPending == true {
                    Text(appText("dashboardView.checking-page")).foregroundStyle(.secondary)
                }
                WrappingRow(spacing: 8) {
                    Button(appText("backup.thisSite")) { model.openBackup(.vault(site.id)) }
                    if model.canManageSite(site.id) {
                        Button(appText("backup.duplicate")) { model.openBackup(.duplicate(site.id)) }
                    }
                }.disabled(!model.canOpenBackup)
                siteActions(site).disabled(model.blocksSite(site.id))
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
    private func siteActions(_ site: DashboardSite) -> some View {
        let reason = StartPresentation(site)
        if let series = site.php, reason == nil || reason?.blocker == .serviceUnavailable || site.secondaryBlockers.contains(.serviceUnavailable) {
            phpPicker(site, series: series)
                .disabled(mode != .site)
        }
        WrappingRow(spacing: 8) {
            if mode == .site {
                Button(site.published && model.apache?.state == .running ? appText("dashboardView.reapply-settings") : appText("dashboardView.start")) {
                    model.start(site.id)
                }.disabled(!model.canStart(site))
                if reason?.retryPending == true {
                    Button(appText("resolution.retrySave")) { model.saveSnapshot(site.id) }.disabled(model.busy)
                } else if reason?.allowsSave != false {
                    Button(model.stopLabel(for: site)) { model.save(site.id) }
                        .help(model.stopLabel(for: site))
                        .disabled(model.busy || (!site.published && !site.usesDatabase))
                }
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
        if mode == .site, reason?.mismatch != true, let text = model.startExplanation(site) { Text(text).font(.callout) }
        if reason?.allowsBranch != false { branchDetails(site) }
        if site.usesDatabase && reason == nil {
            Button(appText("dashboardView.connection-details")) { model.showConnection(site.id) }.disabled(model.busy)
        }
        if let info = site.generations, reason == nil || reason?.allowsRestore == true || reason?.allowsSave == true {
            generations(info, site: site)
        }
        if site.canAdoptLocalData && reason?.allowsAdoption != false {
            Button(appText("dashboardView.adopt-local-data-2")) { model.reviewAdoption(site.id) }.disabled(model.busy)
        }
        if site.canArchiveLocalData && reason == nil {
            Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(site.id) }.disabled(model.busy)
        }
        if reason == nil {
            Divider()
            Button(appText("dashboardView.delete-site")) { model.reviewDeletion(site.id) }.disabled(model.busy)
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
        let reason = StartPresentation(site)
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            WrappingRow(spacing: 6) {
                Text(appText("dashboardView.database-generations")).font(.headline)
                if reason?.allowsSave != false {
                    Button(appText("dashboardView.save-database")) { model.saveSnapshot(site.id) }.disabled(model.busy)
                }
                if reason == nil {
                    Button(appText("dashboardView.recheck-generations"), action: model.recheckGenerations).disabled(model.busy)
                }
            }
            if reason?.blocker != .unsaved { Text(model.generationLabels(site).joined(separator: " ／ ")) }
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
            if reason == nil && !info.issues.isEmpty { Text(appText("dashboardView.wait-for-sync-and-recheck")) }
            if reason?.allowsSave != false && ((info.branched && info.adoptedBranch == nil) || !info.issues.isEmpty || info.unsaved && info.newer) {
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
                    } else if reason?.allowsRestore != false {
                        Button(appText("dashboardView.restore-2")) { model.restore = generation }
                            .disabled(!model.canRestore(generation, in: info))
                    }
                }.padding(.vertical, 4)
            }
        }
    }

    private func chooseSharedRoot() { model.chooseDataFolder() }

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
        let selected = model.adminSoftware.map { status in
            (model.databaseAdminPHP, status.phpOptions.first { $0.series == model.databaseAdminPHP })
        }
        SoftwareCheckPanel(report: model.softwareReport, databaseAdminPHP: selected,
                           checking: model.checkingSoftware, close: close)
    }
}

struct WrappingRow: Layout {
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

private struct ServiceStateLabel: View {
    let tile: DashboardServiceGroups.Tile

    var body: some View {
        Label {
            Text(tile.state)
        } icon: {
            if tile.inProgress { ProgressView().controlSize(.small) }
            else { Image(systemName: tile.icon) }
        }
        .foregroundStyle(tile.running ? Color.green : Color.secondary)
    }
}

private struct ServiceTile: View {
    let tile: DashboardServiceGroups.Tile
    @ObservedObject var model: DashboardModel
    @State private var showDetails = false

    var body: some View {
        Button { showDetails = true } label: {
            ViewThatFits(in: .horizontal) {
                summaryLine.font(.caption2)
                summaryLine.font(.system(size: 9))
                VStack(alignment: .leading, spacing: 1) {
                    Text(tile.title)
                    ServiceStateLabel(tile: tile)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.caption2)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help([tile.title, tile.state, tile.error].compactMap { $0 }.joined(separator: " · "))
        .accessibilityLabel(Text(verbatim: tile.accessibilityLabel))
        .disabled(!tile.hasDetails)
        .popover(isPresented: $showDetails) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tile.title).font(.headline)
                    Text(tile.state)
                    if let version = tile.version { Text(appText("dashboardView.version", version)) }
                    if let checkedAt = tile.checkedAt {
                        Text(appText("dashboardView.last-checked", AppLocalization.date(checkedAt)))
                    }
                    Text(tile.error ?? appText("dashboardView.no-recent-errors")).textSelection(.enabled)
                    Button(appText("dashboardView.open-logs")) { showDetails = false; model.showLog(tile.id) }
                        .disabled(model.busy)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.frame(width: 330, height: 270)
        }
    }

    private var summaryLine: some View {
        HStack(spacing: 4) {
            Text(tile.title)
            ServiceStateLabel(tile: tile)
        }
        .fixedSize(horizontal: true, vertical: false)
    }


}

struct SettingsView: View {
    @ObservedObject var model: DashboardModel
    let chooseSharedRoot: () -> Void
    let focusDatabaseAdmin: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var site = ""
    @State private var health = ""

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                settingsContent
            }
            .onAppear {
                if focusDatabaseAdmin { proxy.scrollTo("db-admin", anchor: .top) }
            }
        }
        .frame(width: 560, height: 510)
        .onAppear {
            model.environmentError = nil
            site = model.configuration.map { String($0.sitePort) } ?? "18080"
            health = model.configuration.map { String($0.healthPort) } ?? "18079"
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(appText("dashboardView.settings")).font(.headline)
            if model.recoveryBlocked { Text(appText("backup.blocked")).foregroundStyle(.orange) }
            LabeledContent(appText("dashboardView.data-folder"), value: model.configuration?.sharedRoot.path ?? appText("dashboardView.unset")).textSelection(.enabled)
            Button(appText("dashboardView.choose-folder"), action: chooseSharedRoot).disabled(model.busy || model.recoveryBlocked)
            Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
            localEnvironment.disabled(model.recoveryBlocked)
            if model.configuration != nil {
                HStack {
                    LabeledContent(appText("dashboardView.site-port")) {
                        TextField(appText("dashboardView.site-port"), text: $site).labelsHidden().frame(width: 60)
                    }
                    LabeledContent(appText("dashboardView.health-check-port")) {
                        TextField(appText("dashboardView.health-check-port"), text: $health).labelsHidden().frame(width: 60)
                    }
                    Spacer()
                    Button(appText("dashboardView.apply-ports")) {
                        if let site = UInt16(site), let health = UInt16(health) { model.setPorts(site: site, health: health) }
                    }.disabled(model.busy || model.recoveryBlocked || UInt16(site) == nil || UInt16(health) == nil)
                }
                Divider()
                DatabaseAdminSettings(model: model).id(model.databaseAdminSelection).id("db-admin")
                    .disabled(model.recoveryBlocked)
                Divider()
                retentionSettings
            }
            if let operation = model.operation { ProgressView(operation) }
            if let error = model.alertText {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack { Spacer(); Button(appText("dashboardPanels.close")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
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
    case "save": return appText("dashboardView.save-error-log")
    case "result": return appText("dashboardView.result-log")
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

struct BranchGenerationPanel: View {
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


private struct QuitPreparationFrame: NSViewRepresentable {
    let drawn: () -> Void

    func makeNSView(context: Context) -> FrameView { FrameView() }

    func updateNSView(_ view: FrameView, context: Context) {
        view.drawn = drawn
        view.needsDisplay = true
    }

    final class FrameView: NSView {
        var drawn: (() -> Void)?

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard window?.isVisible == true, !bounds.isEmpty else { return }
            drawn?()
        }
    }
}
