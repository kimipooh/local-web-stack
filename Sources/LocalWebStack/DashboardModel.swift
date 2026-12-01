import AppKit
import LocalWebCore
import SwiftUI

@MainActor
final class DashboardModel: ObservableObject {
    let stack: LocalStack
    private let environmentPreferences: LocalEnvironmentPreferences?
    let environmentOverride: Bool
    @Published private(set) var environmentWarning: String?
    @Published var environmentError: String?
    @Published private var pendingEnvironmentChoice: LocalEnvironment.Pending?
    var pendingEnvironment: URL? { pendingEnvironmentChoice?.folder }
    @Published private(set) var configuration: DashboardConfiguration?
    @Published private(set) var status: StackStatus?
    @Published private(set) var statusError: String?
    @Published private(set) var installations: [PHPInstallation] = []
    @Published private(set) var serviceVersions: [String: BinaryVersion] = [:]
    @Published private(set) var softwareReport: SoftwareCheck?
    @Published private(set) var checkingSoftware = false
    @Published var showingHelp = false
    @Published var panel: Panel?
    @Published var restore: GenerationSummary?
    var choosingSharedRoot = false
    @Published private(set) var operation: String?
    @Published private(set) var savingSite: String?
    @Published private(set) var failedSaves: Set<String> = []
    @Published private(set) var quitState = QuitState.idle
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var serviceTransitions: [String: ServiceState] = [:]
    @Published var selected: String? {
        didSet {
            if selected != oldValue {
                branchRequest = nil
                restore = nil
            }
        }
    }
    @Published private var branchRequest: BranchDialog?
    @Published private var branchErrors: [String: String] = [:]
    @Published private var branchReceipts: [String: BranchReceipt] = [:]
    @Published var alertText: String?
    @Published var log: LogContent?
    @Published var message: String?
    @Published var adoptionReview: LocalAdoptionPlan?
    @Published var resumeReview: ResumeDeletionPlan?
    @Published var archiveReview: LocalArchivePlan?
    @Published var deleteReview: DeleteReview?
    @Published var connectionInfo: ConnectionInfo?
    @Published private(set) var mampImportStage: MAMPSiteImportStage?
    @Published private(set) var mampImportResult: MAMPSiteImportResult?
    @Published private(set) var mampImportError: String?
    @Published var showsMAMPImportWarning = false
    @Published var requestedMode: StackMode?
    @Published var requestedPHP: String?
    private var task: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var statusTimeoutTask: Task<Void, Never>?
    private var statusRefreshRequested = false
    private var sitesAwaitingStatus: Set<String> = []
    private let statusTimeout: Duration
    private let readStatus: (@Sendable (LocalStack) async throws -> StackStatus)?

    enum Panel: String, Identifiable {
        case settings, diagnostics, createSite, importMAMP
        var id: Self { self }
    }

    struct BranchDialog: Identifiable {
        let id = UUID()
        let site: String
        let name: String
        let fingerprint: String
        let candidates: [GenerationSummary]
        let local: String?
        let startAfterAdoption: Bool
        var choice: GenerationSummary?
    }

    private struct BranchReceipt {
        let fingerprint: String
        let generation: String
        let backup: URL
    }

    struct DeleteReview: Identifiable {
        let keepFolder: SiteDeletionPlan
        let trashFolder: SiteDeletionPlan?
        var id: String { keepFolder.id }
    }

    struct ConnectionInfo: Identifiable {
        let id: String
        let connection: SiteDatabaseConnection?
    }

    struct LogContent: Identifiable {
        let id: String
        let text: String
    }

    init(stack: LocalStack, statusTimeout: Duration = .seconds(5),
         readStatus: (@Sendable (LocalStack) async throws -> StackStatus)? = nil,
         environmentPreferences: LocalEnvironmentPreferences? = nil, environment: LocalEnvironment? = nil) {
        self.stack = stack
        self.statusTimeout = statusTimeout
        self.readStatus = readStatus
        self.environmentPreferences = environmentPreferences
        environmentOverride = environment?.usesEnvironmentVariable ?? false
        environmentWarning = environment?.warning
        pendingEnvironmentChoice = environment?.pendingChoice
    }

    var busy: Bool { operation != nil || quitState != .idle }
    var apache: ServiceStatus? { status?.services.first { $0.service == "apache" } }
    var availablePHP: [PHPInstallation] { installations.filter { $0.fpm != nil } }

    func canRestore(_ generation: GenerationSummary, in info: SiteGenerations) -> Bool {
        !busy && !info.pending && !generation.pruned
    }

    func openSettings() {
        guard !busy, panel == nil, !showingHelp, !choosingSharedRoot, restore == nil, alertText == nil,
              adoptionReview == nil, resumeReview == nil, archiveReview == nil, deleteReview == nil,
              connectionInfo == nil, log == nil, branchRequest == nil else { return }
        retention = nil
        panel = .settings
    }

    func monitor() async {
        reloadPHP()
        var nextCheck = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
            if busy || !serviceTransitions.isEmpty {
                let transitions = await Task.detached { [stack] in stack.serviceTransitions() }.value
                if transitions != serviceTransitions { serviceTransitions = transitions }
            }
            if ContinuousClock.now >= nextCheck {
                if configuration != nil { checkStatus() }
                nextCheck = ContinuousClock.now + .seconds(10)
            }
        }
    }

    func reloadPHP() {
        update(appText("dashboardModel.detecting-php-again")) { stack, model in
            async let installations = Task.detached { stack.discoverPHP() }.value
            async let versions = Task.detached { stack.serviceVersions() }.value
            (model.installations, model.serviceVersions) = await (installations, versions)
        }
    }

    func setSharedRoot(_ url: URL) {
        update(appText("dashboardModel.setting-data-folder")) { stack, model in
            try await Self.background(stack) { try $0.initialize(sharedRoot: url) }
            model.serviceVersions = await Task.detached { stack.serviceVersions() }.value
        }
    }

    func scheduleEnvironment(_ folder: URL) {
        guard let environmentPreferences, !environmentOverride else { return }
        update(appText("environment.saving"), environmentSwitch: true) { stack, model in
            model.pendingEnvironmentChoice = try await Self.background(stack) {
                try environmentPreferences.schedule(folder, from: $0.home)
            }
            model.environmentWarning = nil
            model.environmentError = nil
        }
    }

    func cancelEnvironmentSwitch() {
        guard let environmentPreferences, let pendingEnvironmentChoice, !environmentOverride else { return }
        update(appText("environment.cancelling"), environmentSwitch: true) { stack, model in
            let result = try await Self.background(stack) {
                try environmentPreferences.cancel(pendingEnvironmentChoice, from: $0.home)
            }
            model.environmentWarning = nil
            switch result {
            case .cancelled:
                model.pendingEnvironmentChoice = nil
                model.environmentError = nil
            case .changed(let pending):
                model.pendingEnvironmentChoice = pending
                model.environmentError = appText("environment.pending-changed")
            }
        }
    }

    @Published private(set) var retention: RetentionOverview?

    func refreshRetention() {
        changeRetention { _ in }
    }

    func setRetention(site: String, shared: String, backups: String) {
        guard let shared = Int(shared), let backups = Int(backups) else {
            alertText = appText("retention.range")
            return
        }
        changeRetention { try $0.setRetentionLimits(site: site, shared: shared, backups: backups) }
    }

    func confirmPruning(_ enabled: Bool) {
        changeRetention { try $0.confirmSharedPruning(enabled) }
    }

    func prune(_ reviewed: RetentionUsage) {
        let sharedAllowed = retention?.confirmation != nil
        changeRetention { try $0.prune(site: reviewed.id, reviewed: reviewed, sharedAllowed: sharedAllowed) }
    }

    private func changeRetention(_ action: @escaping @Sendable (LocalStack) throws -> Void) {
        update(appText("retention.title")) { stack, model in
            model.retention = try await Self.background(stack) {
                try action($0)
                return try $0.retentionOverview()
            }
        }
    }

    func setPorts(site: UInt16, health: UInt16) {
        execute(appText("dashboardModel.setting-ports")) { try $0.setPorts(site: site, health: health) }
    }

    func createSite(id: String, name: String?, path: String?, kind: SiteKind, php: String?,
                    database: Bool, existingFolder: Bool, wordpress: WordPressSetup?) {
        update(appText("dashboardModel.creating-site")) { stack, model in
            try await Self.background(stack) {
                try $0.createSite(id: id, path: path, kind: kind, php: php, database: database,
                                  name: name, existingFolder: existingFolder, wordpress: wordpress)
            }
            model.selected = id
            model.message = appText("dashboardModel.created-site", String(describing: id))
        }
    }

    func resetMAMPImport() {
        mampImportStage = nil
        mampImportResult = nil
        mampImportError = nil
        showsMAMPImportWarning = false
    }

    func importMAMPSite(folder: URL, id: String, name: String?, php: String?) {
        guard !busy else { return }
        resetMAMPImport()
        mampImportStage = .preflight
        update(MAMPSiteImportStage.preflight.label) { stack, model in
            let (stages, continuation) = AsyncStream.makeStream(of: MAMPSiteImportStage.self)
            let worker = Task.detached {
                defer { continuation.finish() }
                return try stack.importMAMPSite(folder: folder, id: id, name: name, php: php) {
                    continuation.yield($0)
                }
            }
            for await stage in stages {
                model.mampImportStage = stage
                model.operation = stage.label
            }
            do {
                model.mampImportResult = try await worker.value
                model.selected = id
                model.requestedMode = .site
            } catch {
                let failure = MAMPImportFailure.wrapping(error, at: model.mampImportStage ?? .preflight)
                model.mampImportError = await model.safeError(failure)
                model.showsMAMPImportWarning = true
            }
            model.mampImportStage = nil
        }
    }

    func reviewDeletion(_ id: String) {
        update(appText("dashboardModel.reviewing-deletion-plan")) { stack, model in
            model.deleteReview = try await Self.background(stack) {
                let keep = try $0.siteDeletionPlan(id: id)
                let trash = keep.canTrashFolder ? try $0.siteDeletionPlan(id: id, deleteFolder: true) : nil
                return DeleteReview(keepFolder: keep, trashFolder: trash)
            }
        }
    }

    func deleteSite(_ review: DeleteReview, trashFolder: Bool) {
        guard !busy else { return }
        let plan = trashFolder ? review.trashFolder : review.keepFolder
        guard let plan, plan.blocked == nil else { return }
        deleteReview = nil
        update(appText("dashboardModel.deleting-site")) { stack, model in
            let notice = try await Self.background(stack) {
                try $0.deleteSite(id: plan.id, deleteFolder: trashFolder, confirmedPlan: plan)
            }
            model.failedSaves.remove(plan.id)
            model.message = appText("dashboardModel.deleted-site", String(describing: plan.id)) + (notice.map { appText("dashboard.deletion.notice", String(describing: $0)) } ?? "")
        }
    }

    func reviewArchive(_ id: String) {
        update(appText("dashboardModel.reviewing-data-archive")) { stack, model in
            model.archiveReview = try await Self.background(stack) { try $0.localArchivePlan(id: id) }
        }
    }

    func archive(_ plan: LocalArchivePlan) {
        archiveReview = nil
        update(appText("dashboardModel.archiving-local-data")) { stack, model in
            let backup = try await Self.background(stack) { try $0.archiveLocalData(id: plan.id, confirmedPlan: plan) }
            model.message = appText("dashboardModel.archive-location", String(describing: backup.path))
        }
    }

    func reviewAdoption(_ id: String) {
        update(appText("dashboardModel.reviewing-data-adopt")) { stack, model in
            model.adoptionReview = try await Self.background(stack) { try $0.localAdoptionPlan(id: id) }
        }
    }

    func adopt(_ plan: LocalAdoptionPlan) {
        adoptionReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.adopting-local-data")) { try $0.adoptLocalData(id: plan.id, planToken: token) }
    }

    func resumeRestore(_ id: String) {
        execute(appText("dashboardModel.resuming-interrupted-restore")) { try $0.resumeRestore(id: id) }
    }

    func reviewResume(_ id: String) {
        update(appText("dashboardModel.checking-deletion-record")) { stack, model in
            model.resumeReview = try await Self.background(stack) { try $0.resumeDeletionPlan(id: id) }
        }
    }

    func resumeDeletion(_ plan: ResumeDeletionPlan) {
        resumeReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.finishing-interrupted-deletion")) { try $0.resumeDeletion(id: plan.id, planToken: token) }
    }

    func discardDeletionRecord(_ plan: ResumeDeletionPlan) {
        resumeReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.discarding-deletion-record")) { try $0.discardDeletionRecord(id: plan.id, planToken: token) }
    }

    func showConnection(_ id: String) {
        update(appText("dashboardModel.loading-connection-details")) { stack, model in
            let connection = try await Self.background(stack) { try $0.siteDatabaseConnection(id: id) }
            model.connectionInfo = ConnectionInfo(id: id, connection: connection)
        }
    }

    func start(_ id: String) {
        let site = configuration?.sites.first { $0.id == id }
        if let site, needsBranchAdoption(site) {
            openBranchDialog(id, startAfterAdoption: true)
            return
        }
        if let info = site?.generations,
           info.canStartFromLatest, let local = info.local, let latest = info.latest {
            startFromLatest(id, local: local, latest: latest, reviewedHistory: info.fingerprint)
            return
        }
        update(appText("dashboardModel.starting-site")) { stack, model in
            try await Self.background(stack) { try $0.start(site: id) }
            model.requestedMode = .site
            model.branchErrors[id] = nil
        }
    }

    func startHtdocs(php: String?) {
        update(appText("dashboardModel.starting-htdocs")) { stack, model in
            try await Self.background(stack) { try $0.startHtdocs(php: php) }
            model.requestedMode = php == nil ? .apache : .apachePHP
            model.requestedPHP = php
        }
    }

    func stop() {
        update(appText("dashboardModel.stopping-and-saving")) { stack, model in
            model.message = nil
            let failedSites = model.failedSaves
            let report = try await Self.background(stack) { try $0.stopAndSave(retrying: failedSites) }
            model.message = report.text
            model.failedSaves.removeAll()
        }
    }

    func changePHP(_ id: String, to series: String) {
        execute(appText("dashboardModel.switching-php")) { try $0.setPHP(site: id, series: series) }
    }

    func save(_ id: String) {
        update(appText("dashboardModel.stopping-saving-site")) { _, model in
            try await model.saveSite(id, keepingServices: false)
        }
    }

    func saveSnapshot(_ id: String) {
        update(appText("dashboardModel.saving-database")) { _, model in
            try await model.saveSite(id, keepingServices: true)
        }
    }

    private func saveSite(_ id: String, keepingServices: Bool) async throws {
        savingSite = id
        message = nil
        defer { savingSite = nil }
        do {
            let report = try await Self.background(stack) { try $0.saveForDashboard(site: id, keepingServices: keepingServices) }
            message = report.text ?? appText("dashboardModel.there-are-no-new-local-changes-save")
            failedSaves.remove(id)
        } catch {
            failedSaves.insert(id)
            throw error
        }
    }

    func restore(_ id: String, generation: String) {
        update(appText("dashboardModel.verifying-restoring-generation")) { stack, model in
            try await Self.background(stack) { try $0.restore(site: id, generation: generation) }
            model.failedSaves.remove(id)
        }
    }

    func startFromLatest(_ id: String, local: String, latest: GenerationSummary, reviewedHistory: String?) {
        update(appText("dashboardModel.verifying-restoring-generation")) { stack, model in
            model.message = nil
            let backup = try await Self.background(stack) { try $0.startFromLatest(site: id, local: local, latest: latest.id, reviewedHistory: reviewedHistory) }
            model.requestedMode = .site
            model.failedSaves.remove(id)
            model.message = appText("dashboardModel.latest-recovery-completed", latest.id, AppLocalization.date(latest.createdAt), latest.host, backup.path)
        }
    }

    var selectedSite: DashboardSite? { configuration?.sites.first { $0.id == selected } }

    func selectSite(_ id: String?) {
        if selected != id { selected = id }
        if let id { openBranchDialog(id) }
    }

    private func needsBranchAdoption(_ site: DashboardSite) -> Bool {
        site.generations?.branched == true && site.generations?.adoptedBranch == nil
    }

    private func canChooseBranch(_ site: DashboardSite) -> Bool {
        guard needsBranchAdoption(site), let info = site.generations else { return false }
        return info.issues.isEmpty && !info.pending && info.fingerprint != nil &&
            configuration?.interruptedRestores.contains(site.id) != true &&
            configuration?.interruptedDeletions.contains(site.id) != true &&
            configuration?.recoveryProblems.isEmpty == true
    }

    var selectedBranchReason: String? {
        guard let site = selectedSite, needsBranchAdoption(site) else { return nil }
        return site.generations?.blocked
    }

    var selectedCanChooseBranch: Bool {
        selectedSite.map(canChooseBranch) == true
    }

    var selectedAdoptedBranch: GenerationSummary? { selectedSite?.generations?.adoptedBranch }

    var selectedBranchError: String? { selected.flatMap { branchErrors[$0] } }

    var selectedBranchBackup: URL? {
        guard let site = selectedSite, let receipt = branchReceipts[site.id],
              site.generations?.fingerprint == receipt.fingerprint,
              selectedAdoptedBranch?.id == receipt.generation else { return nil }
        return receipt.backup
    }

    var branchDialog: BranchDialog? {
        guard let request = branchRequest, let site = selectedSite, site.id == request.site,
              canChooseBranch(site), site.generations?.fingerprint == request.fingerprint else { return nil }
        return request
    }

    func openBranchDialog(_ id: String, startAfterAdoption: Bool = false) {
        guard !busy, branchRequest == nil, panel == nil, !showingHelp, !choosingSharedRoot,
              restore == nil, alertText == nil, adoptionReview == nil, resumeReview == nil,
              archiveReview == nil, deleteReview == nil, connectionInfo == nil, log == nil,
              let site = selectedSite, site.id == id, canChooseBranch(site),
              let info = site.generations, let fingerprint = info.fingerprint else { return }
        branchErrors[id] = nil
        branchRequest = BranchDialog(site: id, name: site.name, fingerprint: fingerprint,
                                     candidates: info.entries.filter { info.heads.contains($0.id) && !$0.pruned },
                                     local: info.local, startAfterAdoption: startAfterAdoption)
    }

    func closeBranchDialog(_ dialog: UUID) {
        if branchRequest?.id == dialog { branchRequest = nil }
    }

    func chooseBranchCandidate(_ generation: String, in dialog: UUID) {
        guard !busy, let request = branchDialog, request.id == dialog, request.choice == nil,
              let head = request.candidates.first(where: { $0.id == generation }) else { return }
        branchRequest?.choice = head
    }

    func adoptBranch(_ dialog: UUID) {
        guard !busy, let request = branchDialog, request.id == dialog, let head = request.choice else { return }
        branchRequest = nil
        branchErrors[request.site] = nil
        branchReceipts[request.site] = nil
        update(appText("dashboardModel.verifying-restoring-generation")) { stack, model in
            do {
                let backup = try await Self.background(stack) {
                    try $0.restoreReviewedBranchForDashboard(site: request.site, generation: head.id,
                                                             fingerprint: request.fingerprint)
                }
                model.failedSaves.remove(request.site)
                // Runtime status may still carry the publication error that the restore cleared.
                model.sitesAwaitingStatus.insert(request.site)
                guard await model.refreshConfiguration(),
                      let site = model.configuration?.sites.first(where: { $0.id == request.site }),
                      site.generations?.adoptedBranch?.id == head.id,
                      site.generations?.fingerprint == request.fingerprint else {
                    model.branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
                    return
                }
                model.branchReceipts[request.site] = BranchReceipt(fingerprint: request.fingerprint,
                                                                   generation: head.id, backup: backup)
                guard request.startAfterAdoption else { return }
                guard model.startIsAllowed(site) else {
                    model.branchErrors[request.site] = appText("dashboardView.branch-start-unavailable")
                    return
                }
                try await Self.background(stack) {
                    try $0.startReviewedBranchForDashboard(site: request.site, generation: head.id,
                                                           fingerprint: request.fingerprint)
                }
                model.requestedMode = .site
            } catch {
                model.branchErrors[request.site] = await model.safeError(error)
            }
        }
    }

    func recheckGenerations() {
        let site = selected
        update(appText("dashboardView.recheck-generations")) { _, model in
            if let site { model.branchErrors[site] = nil }
        }
    }

    func readDiagnostics() {
        update(appText("dashboardModel.running-diagnostics")) { stack, model in
            model.diagnostics = await Task.detached { stack.diagnosticReport() }.value
        }
    }

    func checkSoftware(htdocsPHP: String?) {
        guard !checkingSoftware else { return }
        checkingSoftware = true
        let sites = configuration?.sites ?? []
        let php = installations
        Task {
            let result = await Task.detached { [stack] in stack.checkSoftware(sites: sites, htdocsPHP: htdocsPHP, php: php) }.value
            softwareReport = result.report
            serviceVersions = result.services
            checkingSoftware = false
        }
    }

    func isPublished(_ site: DashboardSite) -> Bool {
        site.published && (apache?.alive ?? true)
    }

    func showLog(_ service: String) {
        update(appText("dashboardModel.loading-logs")) { stack, model in
            let text = try await Self.background(stack) { try $0.logs(service) }
            model.log = LogContent(id: service, text: text)
        }
    }

    func siteStatus(_ site: DashboardSite) -> SiteStatus? {
        guard !sitesAwaitingStatus.contains(site.id) else { return nil }
        return status?.sites.first { $0.id == site.id }
    }

    func canStart(_ site: DashboardSite) -> Bool {
        !busy && (canChooseBranch(site) || startIsAllowed(site))
    }

    private func startIsAllowed(_ site: DashboardSite) -> Bool {
        siteStatus(site)?.requiresReview != true &&
            (site.generations?.blocked == nil || site.generations?.canStartFromLatest == true) &&
            site.generations?.pending != true && configuration?.interruptedRestores.contains(site.id) != true &&
            configuration?.interruptedDeletions.contains(site.id) != true &&
            (site.php.map { series in availablePHP.contains { $0.series == series } } ?? true)
    }

    func siteError(_ site: DashboardSite) -> String? {
        siteStatus(site)?.error ?? site.saveFailure ?? site.lastError
    }

    func generationLabels(_ site: DashboardSite) -> [String] {
        let info = site.generations
        return SitePresentation.generationLabels(
            usesDatabase: site.usesDatabase, saving: savingSite == site.id || (quitState == .saving && info?.unsaved == true),
            failed: failedSaves.contains(site.id) || site.saveFailure != nil,
            unsaved: info?.unsaved == true || isPublished(site), saved: info?.local != nil, pending: info?.pending == true,
            newer: info?.newer == true, branched: needsBranchAdoption(site), hasIssues: info?.issues.isEmpty == false,
            adoptedBranch: info?.adoptedBranch != nil
        )
    }

    func requestQuit(completion: @escaping (Bool) -> Void, showSaveReport: @escaping (String) -> Void = { _ in },
                     choose: @escaping (String) -> QuitChoice) {
        guard quitState.request() else { return }
        branchRequest = nil
        invalidateStatusCheck()
        let pending = task
        Task {
            await pending?.value
            var save = true
            var retrying = failedSaves
            while true {
                operation = save ? appText("dashboardModel.saving-sites-stopping-services-before-quitting") : appText("dashboardModel.stopping-services")
                do {
                    let saveChanges = save
                    let sites = retrying
                    let report = try await Self.background(stack) { try $0.shutDown(saveChanges: saveChanges, retrying: sites) }
                    if let text = report.text { showSaveReport(text) }
                    operation = nil
                    quitState.finish()
                    completion(true)
                    return
                } catch {
                    if let failure = error as? ShutdownSaveFailure { retrying = failure.attemptedSites }
                    await refreshConfiguration()
                    quitState.fail()
                    operation = nil
                    switch choose(await safeError(error)) {
                    case .retry:
                        if save { quitState.retry() }
                        else { quitState.discard() }
                    case .discard:
                        quitState.confirmDiscard()
                        save = false
                        quitState.discard()
                    case .cancel:
                        quitState.cancel()
                        if configuration != nil { checkStatus() }
                        completion(false)
                        return
                    }
                }
            }
        }
    }

    enum QuitChoice { case retry, discard, cancel }

    private func execute(_ label: String, _ action: @escaping @Sendable (LocalStack) throws -> Void) {
        update(label) { stack, _ in try await Self.background(stack, action) }
    }

    private func update(_ label: String, environmentSwitch: Bool = false,
                        _ action: @escaping (LocalStack, DashboardModel) async throws -> Void) {
        guard !busy else { return }
        if environmentSwitch { environmentError = nil }
        invalidateStatusCheck()
        operation = label
        task = Task {
            do { try await action(stack, self) }
            catch {
                let message = await safeError(error)
                if environmentSwitch { environmentError = message }
                else { alertText = message }
            }
            await refreshConfiguration()
            operation = nil
            task = nil
            if configuration != nil { checkStatus() }
        }
    }

    @discardableResult
    private func refreshConfiguration() async -> Bool {
        do {
            configuration = try await Self.background(stack) { try $0.dashboard() }
            if configuration == nil {
                status = nil
                statusError = nil
            }
            if let request = branchRequest, branchDialog == nil {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            if configuration?.sites.contains(where: { $0.id == selected }) != true {
                selected = configuration?.sites.first?.id
            }
            return true
        } catch {
            if let request = branchRequest {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            message = await safeError(error)
            statusError = appText("dashboardModel.cannot-load-dashboard-settings")
            return false
        }
    }

    func checkStatus() {
        // dashboard() scans DB generations under the operation lock. Poll only runtime status.
        guard !busy else { return }
        if let statusTask {
            if statusTask.isCancelled { statusRefreshRequested = true }
            return
        }
        statusTask = Task.detached { [weak self, stack, readStatus, installations] in
            do {
                let result: StackStatus
                if let readStatus { result = try await readStatus(stack) }
                else { result = try await stack.status(checkPages: true, detectedPHP: installations) }
                await self?.finishStatusCheck(status: result, error: nil)
            } catch {
                await self?.finishStatusCheck(status: nil, error: appText("dashboardModel.cannot-check-service-status"))
            }
        }
        statusTimeoutTask = Task { [weak self, statusTimeout] in
            do { try await Task.sleep(for: statusTimeout) }
            catch { return }
            self?.statusError = appText("dashboardModel.service-status-check-timed-out")
            self?.invalidateStatusCheck()
        }
    }

    private func invalidateStatusCheck() {
        statusRefreshRequested = false
        statusTask?.cancel()
        statusTimeoutTask?.cancel()
        statusTimeoutTask = nil
    }

    private func finishStatusCheck(status: StackStatus?, error: String?) {
        // Keep the worker registered until it exits, even if a filesystem read ignores cancellation.
        let invalidated = statusTask?.isCancelled == true
        let retry = statusRefreshRequested
        invalidateStatusCheck()
        statusTask = nil
        if invalidated {
            if retry { checkStatus() }
            return
        }
        if let status {
            sitesAwaitingStatus.removeAll()
            self.status = status
        }
        statusError = error
    }

    private func safeError(_ error: Error) async -> String {
        let mampFailure = error as? MAMPImportFailure
        var message = mampFailure?.body ?? error.localizedDescription
        if error is MariaDBRestartRequired || (error as? ShutdownSaveFailure)?.requiresDatabaseRestart == true
            || mampFailure?.requiresDatabaseRestart == true {
            message += appText("dashboardModel.click-stop-when-you-can-take-sites")
        }
        return await Task.detached { [stack, message] in stack.redacted(message) }.value
    }

    private static func background<T: Sendable>(_ stack: LocalStack,
                                                 _ action: @escaping @Sendable (LocalStack) throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try action(stack) }.value
    }
}
