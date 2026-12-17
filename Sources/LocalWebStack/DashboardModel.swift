import AppKit
import LocalWebCore
import OSLog
import SwiftUI

let quitLog = Logger(subsystem: "org.localwebstack.app", category: "quit")

@MainActor
final class DashboardModel: ObservableObject {
    let stack: LocalStack
    var reviewRecreation: @Sendable (LocalStack, String, Bool) throws -> ReviewedRecreation = {
        try ReviewedRecreation(stack: $0, review: $0.reviewRecreation(id: $1, retryingSave: $2))
    }
    @Published var resolutionRecords: [UnresolvedResolution] = []
    @Published var resolutionRecordError: String?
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
    let databaseAdminSelection = DatabaseAdminTargetIdentity.stack
    @Published private var adminWebBlockKey: String?
    var legacyDatabaseAdminNotice: String? {
        adminWebBlockKey.map { Localization.text($0, arguments: []) }
    }
    @Published private var adminStatuses: [DatabaseAdminTargetIdentity: DatabaseAdminStatus] = [:]
    @Published private var adminMessages: [DatabaseAdminTargetIdentity: DatabaseAdminNotice] = [:]
    @Published private var adminObservationErrors: [DatabaseAdminTargetIdentity: String] = [:]
    @Published private var adminConnections: [DatabaseAdminTargetIdentity: DatabaseAdminConnection] = [:]
    @Published private(set) var adminSoftware: DatabaseAdminStatus?
    @Published private(set) var databaseAdminInstance: DatabaseAdminTargetIdentity?
    private var accountRecords: Set<DatabaseAdminTargetIdentity>?
    private var adminCheckedAt: [DatabaseAdminTargetIdentity: Date] = [:]
    @Published private var adminObservations: [DatabaseAdminTargetIdentity: DatabaseObservation] = [:]

    private struct DatabaseObservation {
        let state: ServiceState?
        let date: Date
    }

    var databaseAdminTarget: String { databaseAdminSelection.id }
    var databaseAdminStatus: DatabaseAdminStatus? { adminStatuses[databaseAdminSelection] }
    private enum DatabaseAdminNotice {
        case message(String)
        case blocked(DatabaseAdminBlock)

        init(error: String, retry: String? = nil) {
            // Core exposes block errors as localized descriptions. Match only its complete
            // messages so an error with additional diagnostic detail is always preserved.
            if let block = DatabaseAdminBlock.allCases.first(where: { error == $0.reason || error == $0.reason + " " + $0.nextAction }) {
                self = .blocked(block)
            } else {
                self = .message([error, retry].compactMap { $0 }.joined(separator: " "))
            }
        }
    }

    var databaseAdminMessage: String? {
        switch adminMessages[databaseAdminSelection] {
        case .message(let text):
            if let reason = databaseAdminStatus?.permissions?.reason,
               text == reason || text == reason + " " + appText("databaseAdmin.setup-retry") { return nil }
            return text
        case .blocked(let block):
            guard databaseAdminStatus?.blocked != block else { return nil }
            let guidance = DatabaseAdminPresentation.guidance(block: block, hasPHP: databaseAdminStatus.map { !$0.phpOptions.isEmpty })
            return guidance.reason + " " + guidance.next
        case nil: return nil
        }
    }
    var databaseAdminConnection: DatabaseAdminConnection? {
        adminConnections[databaseAdminSelection]
    }
    var databaseAdminConfigured: Bool? {
        switch databaseAdminAccountState {
        case .verified: true
        case .unconfigured, .unavailable: false
        default: nil
        }
    }
    var databaseAdminAccountState: DatabaseAdminAccountState? {
        if let state = databaseAdminConnection?.accountState { return state }
        if let status = databaseAdminStatus {
            return status.connection.accountState ?? (status.connection.configured && status.databaseRunning ? .verified : .unconfigured)
        }
        if accountRecords?.contains(databaseAdminSelection) == true { return .recorded }
        if adminObservationErrors[databaseAdminSelection] != nil || databaseAdminLastChecked != nil { return .unverified }
        return accountRecords == nil ? nil : .unconfigured
    }
    @Published private(set) var databaseAdminPHP: String?
    private var dashboardObservesDatabase = false
    private var automaticDatabaseCheck = false
    private var databaseObservationShowsChecking = false
    private var databaseObservationRetryPending = false
    private var databaseObservationOnActivation = false
    private var databaseObservationAfterOperation = false
    private var adminWebObservation: (target: DatabaseAdminTargetIdentity?, date: Date)?
    var manualDatabaseOperation: Bool {
        databaseAdminWorking || (databaseAdminChecking && !automaticDatabaseCheck)
    }

    var databaseAdminInteractionLocked: Bool {
        busy || recoveryBlocked || panel == .backup || manualDatabaseOperation
    }
    var databaseAdminUnavailable: Bool {
        recoveryBlocked || databaseAdminWorking || (databaseAdminChecking && databasePanelChecking) || quitState != .idle
    }

    var databaseAdminState: ServiceState? {
        if let verified = databaseAdminStatus?.permissions?.state {
            switch verified {
            case .running: return .running
            case .stopped: return .stopped
            case .unverified: return .unresponsive
            }
        }
        return adminObservations[databaseAdminSelection]?.state
    }
    var databaseAdminLastChecked: Date? {
        return adminCheckedAt[databaseAdminSelection]
    }
    var databasePanelChecking: Bool {
        return (databaseAdminChecking && databaseObservationShowsChecking)
            || (databaseAdminStatus == nil && databaseAdminLastChecked == nil)
    }

    var databaseVerificationLabel: String {
        if databasePanelChecking { return appText("dashboardView.checking") }
        switch databaseAdminStatus?.permissions?.state {
        case .running: return appText("databaseAdmin.verified-running")
        case .stopped: return appText("presentation.stopped")
        case .unverified, nil: return appText("dashboardView.unverified")
        }
    }

    private var databaseStatusNeeded: String {
        return appText(databasePanelChecking ? "dashboardView.checking" : "databaseAdmin.check-first")
    }

    var databaseAdminPasswordBlock: String? {
        if let permissions = databaseAdminStatus?.permissions { return permissions.connectionBlock }
        return databaseStatusNeeded
    }
    var databaseAdminOpenBlock: String? {
        if let legacyDatabaseAdminNotice { return legacyDatabaseAdminNotice }
        if let status = databaseAdminStatus, status.permissions != nil { return status.phpMyAdminBlock }
        return databaseStatusNeeded
    }

    var databaseStartBlock: String? {
        guard let permission = databaseAdminStatus?.permissions else {
            return databaseStatusNeeded
        }
        return permission.startBlock
    }

    var databaseStopBlock: String? {
        guard let permission = databaseAdminStatus?.permissions else {
            return databaseStatusNeeded
        }
        return permission.stopBlock
    }

    var databaseCloseBlock: String? {
        if let legacyDatabaseAdminNotice { return legacyDatabaseAdminNotice }
        guard let status = databaseAdminStatus else { return databaseStatusNeeded }
        return status.closePHPMyAdminBlock
    }

    func databaseActionExplanation(_ reason: String) -> String {
        if let guidance = databaseAdminGuidance, reason == guidance.reason, !guidance.next.isEmpty {
            return reason + " " + guidance.next
        }
        if reason == DatabaseAdminBlock.unset.reason {
            return reason + " " + appText("databaseAdmin.setup-guidance")
        }
        return reason
    }

    var databaseActionReasons: [String] {
        if databasePanelChecking { return [appText("dashboardView.checking")] }
        if databaseAdminWorking { return [appText("databaseAdmin.working")] }
        var explanations = databaseAdminStatus == nil ? [adminObservationErrors[databaseAdminSelection] ?? databaseAdminMessage].compactMap { $0 } : []
        for reason in [databaseStartBlock, databaseStopBlock, databaseAdminOpenBlock, databaseCloseBlock].compactMap({ $0 }) {
            let explanation = databaseActionExplanation(reason)
            if !explanations.contains(explanation) { explanations.append(explanation) }
        }
        return explanations
    }

    @Published private(set) var databaseAdminWorking = false
    @Published private(set) var databaseAdminChecking = false
    private var databaseAdminAction: Task<Void, Never>?
    private var databaseAdminRefresh: Task<Void, Never>?
    private let readDatabaseObservation: @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus
    private let readDatabaseAdminStatus: @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus
    @Published private(set) var checkingSoftware = false
    @Published var showingHelp = false
    @Published var panel: Panel?
    @Published var backup = BackupWorkspace()
    @Published var recoveries: [FullRestoreRecovery] = []
    @Published var recoveryError: BackupFailure?
    @Published var backupPicker: UUID?
    private var quitReviewShown = false
    private var recoveryObservation: Task<Void, Never>?
    @Published var restore: GenerationSummary?
    @Published var choosingSharedRoot = false
    @Published private(set) var operation: String?
    @Published private(set) var savingSite: String?
    @Published private(set) var failedSaves: Set<String> = []
    @Published private(set) var quitState = QuitState.idle
    @Published private var quitSaveName: String?
    private(set) var quitPreparationDrawn = false
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var serviceProgress: [String: DashboardServiceProgress] = [:]
    private var progressRevision = 0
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
    @Published var message: String? { didSet { messageNeedsAttention = false } }
    @Published private(set) var messageNeedsAttention = false
    @Published private(set) var configurationRevision = UUID()
    @Published var adoptionReview: LocalAdoptionPlan?
    @Published var resumeReview: ResumeDeletionPlan?
    @Published var archiveReview: LocalArchivePlan?
    @Published var deleteReview: DeleteReview?
    @Published var deletion = DeletionDraft()
    var selectedVault: URL?
    @Published var connectionInfo: ConnectionInfo?
    @Published private(set) var mampImportStage: MAMPSiteImportStage?
    @Published private(set) var mampImportResult: MAMPSiteImportResult?
    @Published private(set) var mampImportError: String?
    @Published var showsMAMPImportWarning = false
    @Published var requestedMode: StackMode?
    private struct LaunchChoice: Codable {
        var mode: StackMode?
    }

    private var launchChoice = LaunchChoice()
    private var launchChoiceFile: URL { stack.home.appending(path: "dashboard-launch.json") }
    var launchMode: StackMode { requestedMode ?? status?.mode ?? .site }

    var canOpenHtdocs: Bool {
        guard !busy, statusError == nil, let status, status.mode != .site,
              serviceProgress["apache"] == nil else { return false }
        return apache?.state == .running && apache?.responding == true
    }

    var regularLaunchSite: DashboardSite? { launchMode == .site ? selectedSite : nil }

    @Published private var stopSavesDatabase = false

    var regularStopLabel: String {
        LaunchPresentation.stop(savesDatabase: stopSavesDatabase)
    }

    func stopLabel(for site: DashboardSite) -> String {
        LaunchPresentation.stop(savesDatabase: site.usesDatabase)
    }

    var regularStartLabel: String {
        LaunchPresentation.regularStart(mode: launchMode, site: regularLaunchSite?.name,
            reapplying: regularLaunchSite?.published == true && apache?.state == .running)
    }

    func selectLaunchMethod(_ mode: StackMode) {
        guard !backupRunning, requestedMode != mode else { return }
        requestedMode = mode
        launchChoice.mode = mode
        saveLaunchChoice()
    }

    private func saveLaunchChoice() {
        do { try JSONEncoder().encode(launchChoice).write(to: launchChoiceFile, options: .atomic) }
        catch { alertText = error.localizedDescription }
    }

    @Published var requestedPHP: String?
    private var task: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var statusTimeoutTask: Task<Void, Never>?
    private var statusRefreshRequested = false
    private var sitesAwaitingStatus: Set<String> = []
    private let statusTimeout: Duration
    private let readStatus: (@Sendable (LocalStack) async throws -> StackStatus)?

    enum Panel: String, Identifiable {
        case settings, databaseAdminSettings, diagnostics, createSite, importMAMP, backup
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

    struct DeleteReview: Identifiable, Sendable {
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
         environmentPreferences: LocalEnvironmentPreferences? = nil, environment: LocalEnvironment? = nil,
         readDatabaseObservation: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus = {
             try $0.observeDatabaseAdmin(target: $1.id, expectedIdentity: $1)
         },
         readDatabaseAdminStatus: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus = {
             try $0.databaseAdminStatus(target: $1.id, expectedIdentity: $1)
         }) {
        self.stack = stack
        let displayPreferences = try? stack.databaseAdminDisplayPreferences()
        accountRecords = displayPreferences?.identities
        databaseAdminPHP = displayPreferences?.php
        adminWebBlockKey = stack.adminWebBlockKey
        self.statusTimeout = statusTimeout
        self.readStatus = readStatus
        self.readDatabaseObservation = readDatabaseObservation
        self.readDatabaseAdminStatus = readDatabaseAdminStatus
        self.environmentPreferences = environmentPreferences
        environmentOverride = environment?.usesEnvironmentVariable ?? false
        environmentWarning = environment?.warning
        pendingEnvironmentChoice = environment?.pendingChoice
        if FileManager.default.fileExists(atPath: launchChoiceFile.path) {
            do {
                launchChoice = try JSONDecoder().decode(LaunchChoice.self, from: Data(contentsOf: launchChoiceFile))
                requestedMode = launchChoice.mode
            } catch { alertText = error.localizedDescription }
        }
    }

    var busy: Bool { operation != nil || quitState != .idle }
    var apache: ServiceStatus? { status?.services.first { $0.service == "apache" } }
    var availablePHP: [PHPInstallation] { installations.filter { $0.fpm != nil } }

    var serviceGroups: DashboardServiceGroups {
        let sites = configuration?.sites ?? []
        var phpVersions: [String: String] = [:]
        for installation in availablePHP {
            phpVersions[installation.series] = installation.version
        }
        for site in sites {
            if let series = site.php, let version = siteStatus(site)?.version, version.hasPrefix(series + ".") {
                phpVersions[series] = version
            }
        }
        return DashboardServiceGroups(statuses: status?.services ?? [], progress: serviceProgress,
            statusFailed: statusError != nil, versions: serviceVersions, phpVersions: phpVersions,
            expectedPHP: sites.compactMap(\.php) + availablePHP.map(\.series))
    }

    func canRestore(_ generation: GenerationSummary, in info: SiteGenerations) -> Bool {
        !busy && !info.pending && !generation.pruned
    }

    func openSettings() { openSettings(panel: .settings) }

    func openDatabaseAdminSettings() { openSettings(panel: .databaseAdminSettings) }

    private func openSettings(panel destination: Panel) {
        guard !busy, panel == nil, !showingHelp, !choosingSharedRoot, restore == nil, alertText == nil,
              adoptionReview == nil, resumeReview == nil, archiveReview == nil, !deletionPresented,
              connectionInfo == nil, log == nil, branchRequest == nil else { return }
        retention = nil
        panel = destination
    }

    private func refreshServiceProgress() async {
        guard configuration != nil else { return }
        progressRevision += 1
        let revision = progressRevision
        let tracked = Set(serviceProgress.keys)
        let databaseOnly = databaseAdminWorking && !busy
        let progress = await Task.detached { [stack, status] in
            stack.serviceProgress(previous: status?.services ?? [], tracked: tracked)
        }.value
        guard revision == progressRevision else { return }
        if databaseOnly {
            if progress["mariadb"] != serviceProgress["mariadb"] { serviceProgress["mariadb"] = progress["mariadb"] }
        } else if progress != serviceProgress {
            serviceProgress = progress
        }
    }

    func monitor() async {
        dashboardObservesDatabase = true
        databaseObservationOnActivation = true
        reloadPHP()
        var nextCheck = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
            if (busy || databaseAdminWorking) && !backupRunning { await refreshServiceProgress() }
            if ContinuousClock.now >= nextCheck {
                observeRestoreChanges()
                if configuration != nil { checkStatus() }
                nextCheck = ContinuousClock.now + .seconds(10)
            }
        }
    }

    func reloadSites() {
        update(appText("dashboardModel.reloading-sites"), immediateRefresh: true, recheckHtaccess: true) { _, _ in }
    }

    func reloadPHP() {
        update(appText("dashboardModel.detecting-php-again")) { stack, model in
            async let installations = Task.detached { stack.discoverPHP() }.value
            async let versions = Task.detached { stack.serviceVersions() }.value
            (model.installations, model.serviceVersions) = await (installations, versions)
        }
    }

    func setSharedRoot(_ url: URL, continuing entry: BackupEntry? = nil) {
        guard !recoveryBlocked else { return }
        update(appText("dashboardModel.setting-data-folder"), continuing: entry) { stack, model in
            try await Self.background(stack) { try $0.initialize(sharedRoot: url, fromDashboard: true) }
            model.serviceVersions = await Task.detached { stack.serviceVersions() }.value
        }
    }

    func scheduleEnvironment(_ folder: URL) {
        guard !recoveryBlocked else { return }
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
        guard !recoveryBlocked else { return }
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
        guard !recoveryBlocked else { return }
        execute(appText("dashboardModel.setting-ports")) { try $0.setPorts(site: site, health: health, fromDashboard: true) }
    }

    func createSite(id: String, name: String?, path: String?, kind: SiteKind, php: String?,
                    database: Bool, existingFolder: Bool, wordpress: WordPressSetup?) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.creating-site"), selectOnSuccess: { _ in id }) { stack, model in
            try await Self.background(stack) {
                try $0.createSite(id: id, path: path, kind: kind, php: php, database: database,
                                  name: name, existingFolder: existingFolder, wordpress: wordpress)
            }
            model.message = appText("dashboardModel.created-site", String(describing: id))
        }
    }

    func resetMAMPImport() {
        mampImportStage = nil
        mampImportResult = nil
        mampImportError = nil
        showsMAMPImportWarning = false
    }

    func importMAMPSite(folder: URL, id: String, name: String?, php: String?,
                        perform: (@Sendable (LocalStack, (MAMPSiteImportStage) -> Void) throws -> MAMPSiteImportResult)? = nil) {
        guard !busy, !blocksSite(id) else { return }
        resetMAMPImport()
        mampImportStage = .preflight
        update(MAMPSiteImportStage.preflight.label,
               selectOnSuccess: { $0.mampImportResult == nil ? nil : id }) { stack, model in
            let (stages, continuation) = AsyncStream.makeStream(of: MAMPSiteImportStage.self)
            let worker = Task.detached {
                defer { continuation.finish() }
                if let perform { return try perform(stack) { continuation.yield($0) } }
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
            } catch {
                let failure = MAMPImportFailure.wrapping(error, at: model.mampImportStage ?? .preflight)
                model.mampImportError = await model.safeError(failure)
                model.showsMAMPImportWarning = true
            }
            model.mampImportStage = nil
        }
    }

    func reviewDeletion(_ id: String) {
        let retry = resumeReview?.id == id && resumeReview?.mayReviewAgain == true
        if retry {
            guard !busy, !blocksSite(id) else { return }
            resumeReview = nil
        }
        guard canOpenBackup, retry || canManageSite(id) else { return }
        deletion = DeletionDraft(enabled: !retry, location: selectedVault)
        refreshDeletion(id)
    }

    func changeDeletion(_ change: (inout DeletionDraft) -> Void) {
        guard !busy, backupPicker == nil, let review = deleteReview, !deletion.interrupted, !deletion.targetChanged else { return }
        let previous = deletion.location
        change(&deletion)
        if previous != deletion.location {
            deletion.approved = false
            deletion.folder = nil
            deletion.shared = false
        }
        refreshDeletion(review.id)
    }

    func stopForDeletion() {
        guard !busy, !recoveryBlocked, !deletion.targetChanged, let review = deleteReview,
              review.keepFolder.blocked != nil || deletion.requiresStop else { return }
        refreshDeletion(review.id, stopping: true)
    }

    private func refreshDeletion(_ id: String, stopping: Bool = false) {
        deletion.invalidate()
        let label = stopping ? "dashboardModel.stopping-and-saving" : "dashboardModel.reviewing-deletion-plan"
        update(appText(label), observeDatabaseAfter: stopping, immediateRefresh: true) { stack, model in
            do {
                let opened = model.deleteReview?.keepFolder
                if stopping {
                    let current = try await Self.background(stack) { try $0.siteDeletionPlan(id: id) }
                    guard let opened, current.sameDeletionTarget(as: opened, afterStop: false) else {
                        model.deletion.rejectTarget()
                        return
                    }
                    try await model.stopAndSave()
                    if model.messageNeedsAttention { model.deletion.error = model.message }
                }
                let keep = try await Self.background(stack) { try $0.siteDeletionPlan(id: id) }
                guard model.quitState == .idle else { return }
                if let opened, !keep.sameDeletionTarget(as: opened, afterStop: stopping) {
                    model.deletion.rejectTarget()
                    return
                }
                let review = DeleteReview(keepFolder: keep, trashFolder: keep.selectingFolderForTrash())
                model.deleteReview = review
                if review.trashFolder == nil { model.deletion.trash = false }
                let plan = (model.deletion.trash ? review.trashFolder : nil) ?? keep
                guard model.deletion.enabled else { return }
                let location = model.deletion.location
                let output = model.deletion.output
                let destination = try await Self.background(stack) { try $0.backupVaultDestination(location) }
                model.deletion.folder = destination.folder
                model.deletion.shared = destination.shared
                model.selectedVault = location
                guard !destination.shared || model.deletion.approved else { return }
                let selection = BackupVaultSelection(location: destination.folder, allowShared: destination.shared)
                model.deletion.reviewed = try await Self.background(stack) {
                    try $0.reviewPreDelete(plan, vault: selection, output: output)
                }
            } catch let failure as PreDeleteFailure {
                model.deletion.failed(failure)
            } catch {
                guard let original = model.deleteReview?.keepFolder else { throw error }
                let changed: Bool
                do {
                    let current = try await Self.background(stack) { try $0.siteDeletionPlan(id: id) }
                    changed = current != original
                } catch {
                    changed = original.registrationMissing(error)
                }
                if changed {
                    model.deletion.rejectTarget()
                } else {
                    model.deletion.error = await model.safeError(error)
                }
            }
        }
    }

    func deleteSite(_ review: DeleteReview, trashFolder: Bool) {
        guard !busy, backupPicker == nil, deletion.trash == trashFolder,
              let plan = trashFolder ? review.trashFolder : review.keepFolder,
              deleteReview?.keepFolder == review.keepFolder,
              !blocksSite(plan.id), deletion.permits(plan) else { return }
        let protected = deletion.enabled
        let checked = deletion.reviewed
        update(appText("dashboardModel.deleting-site"), immediateRefresh: true) { stack, model in
            let notice: String?
            if protected {
                guard let checked else { return }
                model.backup = BackupWorkspace()
                model.backup.operationID = UUID()
                model.backup.target = plan.id
                model.deletion.attempted = true
                model.deletion.approved = false
                model.deletion.reviewed = nil
                defer { model.backup.operationID = nil; model.backup.progress = nil }
                let result = await model.backupWorker { stack, context in
                    Result { () throws(PreDeleteFailure) in try stack.deleteSiteWithBackup(checked, context: context) }
                }
                switch result {
                case .success(let value):
                    if model.quitState == .idle { model.deletion.result = value }
                    notice = value.notice
                case .failure(let failure):
                    model.deletion.failed(failure)
                    return
                }
            } else {
                do {
                    notice = try await Self.background(stack) {
                        try $0.deleteSite(id: plan.id, deleteFolder: trashFolder, confirmedPlan: plan)
                    }
                } catch {
                    model.deletion.error = await model.safeError(error)
                    return
                }
            }
            model.deleteReview = nil
            model.failedSaves.remove(plan.id)
            model.message = appText("dashboardModel.deleted-site", plan.id) + (notice.map { appText("dashboard.deletion.notice", $0) } ?? "")
        }
    }

    func reviewArchive(_ id: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.reviewing-data-archive")) { stack, model in
            model.archiveReview = try await Self.background(stack) { try $0.localArchivePlan(id: id) }
        }
    }

    func archive(_ plan: LocalArchivePlan) {
        guard !blocksSite(plan.id) else { return }
        archiveReview = nil
        update(appText("dashboardModel.archiving-local-data")) { stack, model in
            let backup = try await Self.background(stack) { try $0.archiveLocalData(id: plan.id, confirmedPlan: plan) }
            model.message = appText("dashboardModel.archive-location", String(describing: backup.path))
        }
    }

    func reviewAdoption(_ id: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.reviewing-data-adopt")) { stack, model in
            model.adoptionReview = try await Self.background(stack) { try $0.localAdoptionPlan(id: id) }
        }
    }

    func adopt(_ plan: LocalAdoptionPlan) {
        guard !blocksSite(plan.id) else { return }
        adoptionReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.adopting-local-data")) { try $0.adoptLocalData(id: plan.id, planToken: token) }
    }

    func resumeRestore(_ id: String) {
        guard !blocksSite(id) else { return }
        execute(appText("dashboardModel.resuming-interrupted-restore")) { try $0.resumeRestore(id: id) }
    }

    func reviewResume(_ id: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.checking-deletion-record")) { stack, model in
            model.resumeReview = try await Self.background(stack) { try $0.resumeDeletionPlan(id: id) }
        }
    }

    func resumeDeletion(_ plan: ResumeDeletionPlan) {
        guard !blocksSite(plan.id) else { return }
        resumeReview = nil
        guard let token = plan.token else { return }
        update(appText("dashboardModel.finishing-interrupted-deletion")) { stack, model in
            let notice = try await Self.background(stack) { try $0.resumeDeletionWithNotice(id: plan.id, planToken: token) }
            if let notice { model.message = notice }
            if let backup = plan.fullBackup, model.quitState == .idle {
                model.deletion = DeletionDraft(resumed: backup)
            }
        }
    }

    func discardDeletionRecord(_ plan: ResumeDeletionPlan) {
        guard !blocksSite(plan.id) else { return }
        resumeReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.discarding-deletion-record")) { try $0.discardDeletionRecord(id: plan.id, planToken: token) }
    }

    func showConnection(_ id: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.loading-connection-details")) { stack, model in
            let connection = try await Self.background(stack) { try $0.siteDatabaseConnection(id: id) }
            model.connectionInfo = ConnectionInfo(id: id, connection: connection)
        }
    }

    func start(_ id: String) {
        guard !busy, !blocksSite(id) else { return }
        let site = configuration?.sites.first { $0.id == id }
        if let site, !canStart(site) { return }
        if let site, needsBranchAdoption(site) {
            openBranchDialog(id, startAfterAdoption: true)
            return
        }
        if let info = site?.generations,
           info.canStartFromLatest, let local = info.local, let latest = info.latest {
            startFromLatest(id, local: local, latest: latest, reviewedHistory: info.fingerprint)
            return
        }
        update(appText("dashboardModel.starting-site"), observeDatabaseAfter: true) { stack, model in
            try await Self.background(stack) { try $0.start(site: id) }
            model.requestedMode = .site
            model.branchErrors[id] = nil
        }
    }

    func startHtdocs(php: String?) {
        guard !recoveryBlocked else { return }
        update(appText("dashboardModel.starting-htdocs"), observeDatabaseAfter: true) { stack, model in
            model.message = try await Self.background(stack) { try $0.startHtdocs(php: php) }
            model.requestedMode = php == nil ? .apache : .apachePHP
            model.requestedPHP = php
        }
    }

    func stop() {
        guard !recoveryBlocked else { return }
        let progress = stopSavesDatabase ? "dashboardModel.stopping-and-saving" : "dashboardModel.stopping-services"
        update(appText(progress), observeDatabaseAfter: true) { stack, model in
            try await model.stopAndSave()
        }
    }

    private func stopAndSave() async throws {
        message = nil
        let failedSites = failedSaves
        let report = try await Self.background(stack) { try $0.stopAndSave(retrying: failedSites) }
        message = report.text
        messageNeedsAttention = report.requiresAttention
        failedSaves.removeAll()
    }

    func changePHP(_ id: String, to series: String) {
        guard !blocksSite(id) else { return }
        execute(appText("dashboardModel.switching-php")) { try $0.setPHP(site: id, series: series) }
    }

    func save(_ id: String) {
        guard !blocksSite(id) else { return }
        let savesDatabase = configuration?.sites.first { $0.id == id }?.usesDatabase ?? true
        update(appText(savesDatabase ? "dashboardModel.stopping-saving-site" : "dashboardModel.stopping-site")) { _, model in
            try await model.saveSite(id, keepingServices: false, savesDatabase: savesDatabase)
        }
    }

    func saveSnapshot(_ id: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.saving-database")) { _, model in
            try await model.saveSite(id, keepingServices: true)
        }
    }

    private func saveSite(_ id: String, keepingServices: Bool, savesDatabase: Bool = true) async throws {
        savingSite = id
        message = nil
        defer { savingSite = nil }
        do {
            let report = try await Self.background(stack) { try $0.saveForDashboard(site: id, keepingServices: keepingServices) }
            message = report.text ?? (savesDatabase ? appText("dashboardModel.there-are-no-new-local-changes-save") : nil)
            messageNeedsAttention = report.requiresAttention
            failedSaves.remove(id)
        } catch {
            failedSaves.insert(id)
            throw error
        }
    }

    func restore(_ id: String, generation: String) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.verifying-restoring-generation")) { stack, model in
            try await Self.background(stack) { try $0.restore(site: id, generation: generation) }
            model.failedSaves.remove(id)
        }
    }

    func startFromLatest(_ id: String, local: String, latest: GenerationSummary, reviewedHistory: String?) {
        guard !blocksSite(id) else { return }
        update(appText("dashboardModel.verifying-restoring-generation"), observeDatabaseAfter: true) { stack, model in
            model.message = nil
            let backup = try await Self.background(stack) { try $0.startFromLatest(site: id, local: local, latest: latest.id, reviewedHistory: reviewedHistory) }
            model.requestedMode = .site
            model.failedSaves.remove(id)
            model.message = appText("dashboardModel.latest-recovery-completed", latest.id, AppLocalization.date(latest.createdAt), latest.host, backup.path)
        }
    }

    var selectedSite: DashboardSite? { configuration?.sites.first { $0.id == selected } }

    func selectSite(_ id: String?) {
        guard !backupRunning, panel != .backup, quitState == .idle else { return }
        if selected != id { selected = id }
        if selectedSite != nil { selectLaunchMethod(.site) }
        if let id { openBranchDialog(id) }
    }

    private func needsBranchAdoption(_ site: DashboardSite) -> Bool {
        site.generations?.branched == true && site.generations?.adoptedBranch == nil
    }

    private func canChooseBranch(_ site: DashboardSite) -> Bool {
        guard !blocksSite(site.id), StartPresentation(site)?.allowsBranch != false,
              needsBranchAdoption(site), let info = site.generations else { return false }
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
              archiveReview == nil, !deletionPresented, connectionInfo == nil, log == nil,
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
        update(appText("dashboardModel.verifying-restoring-generation"), observeDatabaseAfter: request.startAfterAdoption) { stack, model in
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
                guard site.startBlocker == nil, site.secondaryBlockers.isEmpty, !model.blocksSite(site.id),
                      model.startIsAllowed(site) else {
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
        update(appText("dashboardView.recheck-generations"), recheckHtaccess: true) { _, model in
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
        guard !busy, !blocksSite(site.id), site.secondaryBlockers.isEmpty else { return false }
        guard let blocker = site.startBlocker else { return canChooseBranch(site) || startIsAllowed(site) }
        guard let comparison = site.comparison, let local = comparison.localCreationID,
              local == comparison.sharedCreationID, let info = site.generations else { return false }
        switch blocker {
        case .multipleHeads: return canChooseBranch(site)
        case .unsaved: return info.canStartFromLatest && info.local != nil && info.latest != nil && startIsAllowed(site)
        default: return false
        }
    }

    func startExplanation(_ site: DashboardSite?) -> String? {
        guard let site else { return Localization.selectSite }
        if let display = StartPresentation(site) {
            if canStart(site) { return appText(display.allowsBranch ? "resolution.startBranch" : "resolution.startLatest") }
            return display.startText
        }
        guard !canStart(site) else { return nil }
        if busy { return StartBlocker.busy.label }
        if resolutionRecords.contains(where: { $0.record.siteID == site.id }) { return StartBlocker.interruptedResolution.guidance }
        if blocksSite(site.id) { return appText("backup.blocked") }
        if let reason = site.generations?.blocked { return reason }
        if let series = site.php, !availablePHP.contains(where: { $0.series == series }) {
            return appText("dashboardView.php-was-not-found", series)
        }
        return siteError(site) ?? appText("presentation.needs-review")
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
        let generic = site.startBlocker == nil
        return SitePresentation.generationLabels(
            usesDatabase: site.usesDatabase, saving: savingSite == site.id || (quitState == .saving && info?.unsaved == true),
            failed: failedSaves.contains(site.id) || site.saveFailure != nil,
            unsaved: info?.unsaved == true || isPublished(site), saved: info?.local != nil, pending: generic && info?.pending == true,
            newer: info?.newer == true, branched: needsBranchAdoption(site), hasIssues: generic && info?.issues.isEmpty == false,
            adoptedBranch: info?.adoptedBranch != nil
        )
    }

    var quitProgressLabel: String? {
        if quitState == .preparing, backupRunning, let operation {
            return appText("backup.wait", operation)
        }
        if quitState == .preparing, stopSavesDatabase {
            return appText("dashboardModel.preparing-database-save")
        }
        if quitState == .saving, let quitSaveName {
            return appText("dashboardModel.saving-site-before-quit", quitSaveName)
        }
        return quitState.progressLabel
    }

    func requestQuit(completion: @escaping (Bool) -> Void, showSaveReport: @escaping (String) -> Void = { _ in },
                     displayProgress: @escaping () -> Void = {},
                     waitForPreparationFrame: @escaping () async -> Void = {},
                     confirmKeepingBackup: @escaping () -> Bool = { false },
                     choose: @escaping (String) -> QuitChoice) {
        guard quitState.request() else { return }
        backupPicker = nil
        deleteReview = nil
        deletion.restoreAfterDismissal = nil
        deletion.result = nil
        deletion.resumed = nil
        choosingSharedRoot = false
        backup.prompt = nil
        backup.resolution?.discard()
        backup.archives.confirmation = nil
        backup.importing.invalidate()
        if panel == .backup { panel = nil }
        recoveryObservation?.cancel()
        quitPreparationDrawn = false
        quitLog.info("DB save preparation state published")
        branchRequest = nil
        invalidateStatusCheck()
        databaseAdminRefresh?.cancel()
        databaseAdminRefresh = nil
        databaseAdminChecking = false
        automaticDatabaseCheck = false
        databaseObservationRetryPending = false
        databaseObservationAfterOperation = false
        databaseObservationOnActivation = false
        let pending = task
        let admin = databaseAdminAction
        stack.beginDatabaseAdminTermination()
        Task {
            displayProgress()
            await admin?.value
            await waitForPreparationFrame()
            if let pending {
                quitLog.info("Waiting for the dashboard operation")
                await pending.value
                quitLog.info("Dashboard operation completed")
            }
            // A plan can finish while AppKit is dismissing the sheet. Retire its
            // private generation before deciding whether termination can proceed.
            if let session = backup.importing.session {
                backup.operationID = UUID()
                backup.target = session.summary.original.id
                showBackupPhase(BackupPresentation.phase(.deleting))
                await retireDuplicate(session)
                backup.operationID = nil
                operation = nil
            }
            await inspectRecoveries()
            if recoveryBlocked || backup.needsAttention || !resolutionRecords.isEmpty {
                if !quitReviewShown || !confirmKeepingBackup() {
                    quitReviewShown = true
                    stack.cancelDatabaseAdminTermination()
                    quitState.cancel()
                    completion(false)
                    if !backup.needsAttention, let record = resolutionRecords.first {
                        backup = BackupWorkspace(entry: .vault(record.record.siteID))
                        backup.resolution = .record(record)
                    } else if !backup.needsAttention {
                        backup = BackupWorkspace(entry: .recovery)
                        if let vault = recoveries.compactMap(\.review).first?.vault {
                            backup.selectVault(vault.folder, shared: vault.shared)
                            backup.marker = vault.marker
                        }
                    }
                    panel = .backup
                    if configuration != nil { checkStatus() }
                    return
                }
            }
            var save = true
            var retrying = failedSaves
            while true {
                do {
                    let report = try await performShutdown(save: save, retrying: retrying, display: displayProgress)
                    quitSaveName = nil
                    if let text = report.text {
                        quitState.showingSaveReport()
                        showSaveReport(text)
                    }
                    quitState.finish()
                    completion(true)
                    return
                } catch {
                    if let failure = error as? ShutdownSaveFailure { retrying = failure.attemptedSites }
                    quitSaveName = nil
                    quitState.fail()
                    await refreshConfiguration()
                    switch choose(await safeError(error)) {
                    case .retry:
                        if save {
                            quitState.retry()
                            displayProgress()
                        } else { quitState.discard() }
                    case .discard:
                        quitState.confirmDiscard()
                        save = false
                        quitState.discard()
                    case .cancel:
                        stack.cancelDatabaseAdminTermination()
                        quitState.cancel()
                        if configuration != nil { checkStatus() }
                        completion(false)
                        return
                    }
                }
            }
        }
    }

    func recordQuitPreparationFrame() {
        guard quitState == .preparing, !quitPreparationDrawn else { return }
        quitPreparationDrawn = true
        quitLog.info("DB save preparation frame drawn")
    }

    private func performShutdown(save: Bool, retrying: Set<String>, display: () -> Void) async throws -> DatabaseSaveReport {
        let (events, continuation) = AsyncStream<(LocalStack.ShutdownProgress, DispatchSemaphore)>.makeStream()
        let worker = Task.detached(priority: .userInitiated) { [stack] in
            defer { continuation.finish() }
            return try stack.shutDown(saveChanges: save, retrying: retrying) { phase in
                let rendered = DispatchSemaphore(value: 0)
                continuation.yield((phase, rendered))
                rendered.wait()
            }
        }
        for await (phase, rendered) in events {
            await showQuitProgress(phase, display: display)
            rendered.signal()
        }
        return try await worker.value
    }

    private func showQuitProgress(_ phase: LocalStack.ShutdownProgress, display: () -> Void) async {
        let previous = quitProgressLabel
        quitState.show(phase)
        if case .saving(let name) = phase { quitSaveName = name }
        else { quitSaveName = nil }
        if quitProgressLabel != previous {
            // Allow SwiftUI to commit the updated footer before the worker continues.
            try? await Task.sleep(for: .milliseconds(50))
            display()
        }
    }

    enum QuitChoice { case retry, discard, cancel }

    private func execute(_ label: String, _ action: @escaping @Sendable (LocalStack) throws -> Void) {
        update(label) { stack, _ in try await Self.background(stack, action) }
    }

    private func update(_ label: String, environmentSwitch: Bool = false, observeDatabaseAfter: Bool = false,
                        continuing entry: BackupEntry? = nil, immediateRefresh: Bool = false, recheckHtaccess: Bool = false,
                        selectOnSuccess: ((DashboardModel) -> String?)? = nil,
                        _ action: @escaping (LocalStack, DashboardModel) async throws -> Void) {
        guard !busy, panel != .backup, backupPicker == nil else { return }
        recoveryObservation?.cancel()
        if environmentSwitch { environmentError = nil }
        if observeDatabaseAfter || !databaseObservationRetryPending { cancelDatabaseObservation() }
        invalidateStatusCheck()
        operation = label
        task = Task {
            var siteToSelect: String?
            do {
                try await action(stack, self)
                siteToSelect = selectOnSuccess?(self)
            }
            catch {
                let message = await safeError(error)
                if environmentSwitch { environmentError = message }
                else {
                    alertText = message
                    self.message = message
                    messageNeedsAttention = true
                }
            }
            // Capture even short operations and keep the result until status() returns.
            await refreshServiceProgress()
            let refreshed = await refreshConfiguration(selecting: siteToSelect, immediate: entry != nil || configuration == nil || immediateRefresh,
                                                       recheckHtaccess: recheckHtaccess)
            await inspectRecoveries()
            operation = nil
            task = nil
            if let entry, refreshed, configuration != nil, alertText == nil, quitState == .idle {
                openBackup(entry)
            }
            if observeDatabaseAfter && dashboardObservesDatabase { databaseObservationAfterOperation = true }
            resumeRequestedDatabaseObservation()
            if configuration != nil { checkStatus(retryDatabaseObservation: false) }
        }
    }

    @discardableResult
    func refreshConfiguration(selecting id: String? = nil, imported: BackupCreatedSite? = nil,
                              immediate: Bool = false, recheckHtaccess: Bool = false) async -> Bool {
        do {
            let hadConfiguration = configuration != nil
            let (dashboard, savesDatabase) = try await Self.background(stack) { [failedSaves, configuration] stack in
                (try stack.dashboard(deadline: immediate ? .now : nil, recheckHtaccess: recheckHtaccess, previous: configuration),
                 stack.stopSavesDatabase(retrying: failedSaves))
            }
            stopSavesDatabase = savesDatabase
            configuration = dashboard
            configurationRevision = UUID()
            if configuration == nil {
                status = nil
                progressRevision += 1
                serviceProgress = [:]
                statusError = nil
            }
            if let request = branchRequest, branchDialog == nil {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            if let imported {
                guard dashboard?.sites.contains(where: {
                    $0.id == imported.id && $0.backupReview?.creationId == imported.creationId
                }) == true else {
                    if selected == imported.id { selected = nil }
                    return false
                }
                selected = imported.id
                requestedMode = .site
                launchChoice.mode = .site
                saveLaunchChoice()
            } else if let id, dashboard?.sites.contains(where: { $0.id == id }) == true {
                selected = id
                if selectedSite != nil { selectLaunchMethod(.site) }
            } else if (!hadConfiguration || selected != nil), configuration?.sites.contains(where: { $0.id == selected }) != true {
                selected = configuration?.sites.first?.id
            }
            return true
        } catch is LocalLockTimeout {
            message = appText("backup.busy")
            messageNeedsAttention = true
            return false
        } catch {
            if let request = branchRequest {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            let reason = await safeError(error)
            message = reason
            messageNeedsAttention = true
            configurationRevision = UUID()
            statusError = appText("dashboardModel.cannot-load-dashboard-settings")
            return false
        }
    }

    var backupRunning: Bool { backup.operationID != nil }

    // Polling is paused while the backup panel is open. Refresh both the
    // published IDs and Apache status even if the subsequent vault list fails.
    func refreshBackupPublication() async -> Bool {
        guard await refreshConfiguration(immediate: true) else { return false }
        do {
            status = try await stack.status(checkPages: false, detectedPHP: installations, dashboard: configuration)
            sitesAwaitingStatus.removeAll()
            statusError = nil
            return true
        } catch {
            statusError = appText("dashboardModel.cannot-check-service-status")
            return false
        }
    }

    func refreshAfterResolution(_ outcome: ResolutionOutcome) async {
        if outcome.restored { failedSaves.remove(outcome.site) }
        if outcome.started && !outcome.closed { requestedMode = .site }
        if !(await refreshConfiguration(selecting: outcome.started && !outcome.closed ? outcome.site : nil, immediate: true)) {
            backup.result = [appText("backup.stale")]
            backup.needsAttention = true
        }
    }

    var recoveryBlocked: Bool { !recoveries.isEmpty || recoveryError != nil }

    func blocksSite(_ id: String) -> Bool {
        recoveryError != nil || recoveries.contains { $0.site == nil || $0.site == id }
            || resolutionRecords.contains { $0.record.siteID == id }
            || configuration?.sites.first { $0.id == id }?.startBlocker == .interruptedResolution
    }

    func canReviewDeletion(_ id: String) -> Bool { !blocksSite(id) }

    func canManageSite(_ id: String) -> Bool {
        guard !blocksSite(id) else { return false }
        guard let site = configuration?.sites.first(where: { $0.id == id }) else { return true }
        return site.secondaryBlockers.isEmpty && StartPresentation(site)?.mismatch != true
    }

    func inspectRecoveries(_ selection: BackupVaultSelection = .init()) async {
        await inspectResolutions()
        do {
            let records = try await Self.background(stack) { try $0.fullRestoreRecoveries(vault: selection) }
            guard !Task.isCancelled else { return }
            if records.isEmpty && resolutionRecords.isEmpty && !backup.needsAttention { quitReviewShown = false }
            recoveries = records
            recoveryError = nil
        } catch let failure as BackupFailure {
            if !Task.isCancelled { recoveryError = failure }
        } catch { assertionFailure("Unexpected recovery error") }
    }

    // Keep the worker in the same slot that requestQuit waits for. In particular,
    // never fall through update's ordinary dashboard refresh on a lock conflict.
    func startBackupWork(target: String, phase: String? = nil, work: @escaping (DashboardModel) async -> Void) {
        guard !busy, panel == .backup, backupPicker == nil, !manualDatabaseOperation else { return }
        recoveryObservation?.cancel()
        cancelDatabaseObservation()
        invalidateStatusCheck()
        quitReviewShown = false
        backup.operationID = UUID()
        backup.target = target
        backup.progress = nil
        backup.cancellation = BackupCancellation()
        operation = appText("backup.progress", target, phase ?? BackupPresentation.phase(.starting))
        task = Task {
            await work(self)
            backup.operationID = nil
            backup.progress = nil
            operation = nil
            task = nil
            guard quitState == .idle else { return }
            if backup.dismissAfterCleanup && !backup.needsAttention { closeBackup() }
            if !backup.lockBusy && recoveryError?.kind != .busy {
                databaseObservationAfterOperation = dashboardObservesDatabase
                resumeRequestedDatabaseObservation()
            }
        }
    }

    func showBackupPhase(_ label: String) {
        backup.progress = nil
        operation = appText("backup.progress", backup.target, label)
    }

    func showBackupProgress(_ event: BackupProgress) {
        guard event.operationID == backup.operationID else { return }
        backup.progress = event
        operation = appText("backup.progress", backup.target, BackupPresentation.phase(event.phase))
    }

    func checkStatus(retryDatabaseObservation: Bool = true) {
        // dashboard() scans DB generations under the operation lock. Poll only runtime status.
        guard !busy, panel != .backup else { return }
        if retryDatabaseObservation && databaseObservationRetryPending { requestDatabaseObservation(showChecking: true) }
        if let statusTask {
            if statusTask.isCancelled { statusRefreshRequested = true }
            return
        }
        statusTask = Task.detached { [weak self, stack, readStatus, installations, failedSaves, configuration] in
            do {
                let result: StackStatus
                if let readStatus { result = try await readStatus(stack) }
                else { result = try await stack.status(checkPages: true, detectedPHP: installations, dashboard: configuration) }
                let instance = stack.databaseAdminRunningTarget()
                let legacyWeb = stack.adminWebBlockKey
                await self?.setDatabaseAdminRuntime(instance: instance, legacyWeb: legacyWeb)
                let savesDatabase = stack.stopSavesDatabase(retrying: failedSaves)
                await self?.finishStatusCheck(status: result, error: nil, savesDatabase: savesDatabase)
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

    private func finishStatusCheck(status: StackStatus?, error: String?, savesDatabase: Bool = false) {
        // Keep the worker registered until it exits, even if a filesystem read ignores cancellation.
        let invalidated = statusTask?.isCancelled == true
        let retry = statusRefreshRequested
        invalidateStatusCheck()
        statusTask = nil
        if invalidated {
            if retry { checkStatus(retryDatabaseObservation: false) }
            return
        }
        if let status {
            sitesAwaitingStatus.removeAll()
            self.status = status
            stopSavesDatabase = savesDatabase
            progressRevision += 1
            serviceProgress = [:]
            if let database = status.services.first(where: { $0.service == "mariadb" }) {
                observeDatabaseAdmin(.stack, state: database.state, at: database.checkedAt)
            }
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
        let language = Localization.languageOverride
        return try await Task.detached(priority: .userInitiated) {
            try Localization.$languageOverride.withValue(language) { try action(stack) }
        }.value
    }
}

extension DashboardModel {
    private func setDatabaseAdminRuntime(instance: DatabaseAdminTargetIdentity?, legacyWeb: String?) {
        guard !Task.isCancelled else { return }
        if adminWebBlockKey != legacyWeb { adminWebBlockKey = legacyWeb }
        guard !busy, !databaseAdminWorking else { return }
        adminWebObservation = (instance, Date())
        if dashboardObservesDatabase, let status = databaseAdminStatus,
           instance != databaseAdminInstance || databaseWebStatusDisagrees(status, with: instance) {
            invalidateDatabaseStatus(databaseAdminSelection)
        } else if !databaseAdminChecking {
            databaseAdminInstance = instance
        }
    }

    private func databaseWebStatusDisagrees(_ checked: DatabaseAdminStatus,
                                            with instance: DatabaseAdminTargetIdentity?) -> Bool {
        if let instance { return instance.id != checked.instanceTarget }
        return checked.instanceRunning
    }

    private func observeDatabaseAdmin(_ target: DatabaseAdminTargetIdentity, state: ServiceState?, at date: Date = Date()) {
        let previous = adminObservations[target]
        let observation = DatabaseObservation(state: state, date: date)
        adminObservations[target] = observation
        if let status = adminStatuses[target], databaseStatusDisagrees(status, with: observation, after: previous) {
            invalidateDatabaseStatus(target)
        } else if state != .running, adminConnections[target]?.configured == true {
            adminConnections[target] = nil
        }
    }

    private func databaseStatusDisagrees(_ checked: DatabaseAdminStatus, with light: DatabaseObservation, after previous: DatabaseObservation?) -> Bool {
        guard previous == nil || previous?.state != light.state else { return false }
        return light.state == nil || (light.state == .running) != checked.databaseRunning ||
            (light.state == .unresponsive) != (checked.blocked == .databaseUnresponsive)
    }

    private func invalidateDatabaseStatus(_ target: DatabaseAdminTargetIdentity) {
        adminStatuses[target] = nil
        adminConnections[target] = nil
        if dashboardObservesDatabase {
            adminCheckedAt[target] = nil
            if target == databaseAdminSelection, !databaseObservationRetryPending {
                requestDatabaseObservation(showChecking: true)
            }
        }
    }

    var databaseAdminGuidance: (reason: String, next: String)? {
        DatabaseAdminPresentation.guidance(status: databaseAdminStatus)
    }

    private func observeRestoreChanges(force: Bool = false) {
        guard !busy, !manualDatabaseOperation, panel != .backup, recoveryObservation == nil else { return }
        recoveryObservation = Task {
            defer { recoveryObservation = nil }
            if !force && recoveryError == nil {
                let known = Set(recoveries.map(\.file))
                let changed = await Task.detached { [stack] in stack.fullRestoreRecordsChanged(since: known) }.value
                guard changed, !Task.isCancelled else { return }
            }
            await inspectRecoveries()
        }
    }

    func dashboardBecameActive() {
        dashboardObservesDatabase = true
        observeRestoreChanges(force: true)
        guard databaseAdminRefresh == nil else { return }
        databaseObservationOnActivation = true
        resumeRequestedDatabaseObservation()
    }

    func resumeRequestedDatabaseObservation() {
        guard !busy, panel != .backup, !databaseAdminWorking, databaseAdminRefresh == nil,
              !databaseObservationRetryPending, databaseObservationAfterOperation || databaseObservationOnActivation else { return }
        let showChecking = databaseObservationAfterOperation
        databaseObservationAfterOperation = false
        databaseObservationOnActivation = false
        requestDatabaseObservation(showChecking: showChecking)
    }

    private func requestDatabaseObservation(showChecking: Bool = false) {
        guard dashboardObservesDatabase, !busy, panel != .backup, !databaseAdminWorking,
              databaseAdminRefresh == nil else { return }
        databaseObservationOnActivation = false
        refreshDatabaseAdmin(target: databaseAdminSelection, automatic: true,
                             showChecking: showChecking || databaseObservationRetryPending)
    }

    private func cancelDatabaseObservation() {
        guard automaticDatabaseCheck else { return }
        databaseAdminRefresh?.cancel()
        databaseAdminRefresh = nil
        automaticDatabaseCheck = false
        databaseObservationRetryPending = false
        databaseAdminChecking = false
    }

    func refreshDatabaseAdmin() {
        guard !databaseAdminInteractionLocked else { return }
        cancelDatabaseObservation()
        adminMessages[databaseAdminSelection] = nil
        refreshDatabaseAdmin(target: databaseAdminSelection)
    }

    private func refreshDatabaseAdmin(target: DatabaseAdminTargetIdentity, automatic: Bool = false, showChecking: Bool = true) {
        guard quitState == .idle else { return }
        automaticDatabaseCheck = automatic
        databaseObservationShowsChecking = showChecking
        databaseObservationRetryPending = false
        if automatic && showChecking { databaseObservationAfterOperation = false }
        databaseAdminChecking = true
        let read = automatic ? readDatabaseObservation : readDatabaseAdminStatus
        let previous = adminObservations[target]
        let previousWebTarget = databaseAdminInstance
        let started = Date()
        databaseAdminRefresh = Task {
            var superseded = false
            defer {
                if !Task.isCancelled {
                    databaseAdminRefresh = nil
                    databaseAdminChecking = databaseObservationRetryPending
                    automaticDatabaseCheck = databaseObservationRetryPending
                    if superseded { requestDatabaseObservation(showChecking: true) }
                    resumeRequestedDatabaseObservation()
                }
            }
            do {
                let (status, instance) = try await Self.background(stack) {
                    (try read($0, target), $0.databaseAdminRunningTarget())
                }
                guard !Task.isCancelled else { return }
                let databaseChanged = adminObservations[target].map {
                    $0.date >= started && databaseStatusDisagrees(status, with: $0, after: previous)
                } ?? false
                let webChanged = adminWebObservation.map {
                    $0.date >= started && $0.target != previousWebTarget &&
                        ($0.target != instance || databaseWebStatusDisagrees(status, with: $0.target))
                } ?? false
                if databaseChanged || webChanged {
                    invalidateDatabaseStatus(target)
                    if !dashboardObservesDatabase { adminCheckedAt[target] = Date() }
                    superseded = dashboardObservesDatabase
                    return
                }
                adminObservationErrors[target] = nil
                adminStatuses[target] = status
                adminCheckedAt[target] = Date()
                adminSoftware = status
                databaseAdminInstance = instance
                databaseAdminPHP = status.selectedPHP
                if adminConnections[target] != nil { adminConnections[target] = status.connection }
            } catch is DatabaseObservationBusy where automatic {
                databaseObservationShowsChecking = true
                databaseObservationRetryPending = true
            } catch {
                let detail = await safeError(error)
                let (instance, recorded) = (try? await Self.background(stack) { stack in
                    let recorded = (try? stack.databaseAdminDisplayPreferences().identities.contains(target)) == true
                    return (stack.databaseAdminRunningTarget(), recorded)
                }) ?? (nil, false)
                guard !Task.isCancelled else { return }
                databaseAdminInstance = instance
                if recorded {
                    if accountRecords == nil { accountRecords = [] }
                    accountRecords?.insert(target)
                } else {
                    accountRecords?.remove(target)
                }
                adminStatuses[target] = nil
                adminConnections[target] = nil
                adminCheckedAt[target] = Date()
                if automatic { adminObservationErrors[target] = detail; return }
                adminObservationErrors[target] = nil
                if case .message(let earlier) = adminMessages[target], earlier != detail {
                    adminMessages[target] = .message(earlier + "\n" + detail)
                } else {
                    adminMessages[target] = .init(error: detail)
                }
            }
        }
    }

    func controlDatabaseService(start: Bool) {
        guard (start ? databaseStartBlock : databaseStopBlock) == nil else { return }
        performDatabaseAdminAction { stack, target in
            if start { try stack.startDatabaseService(target: target.id, expectedIdentity: target) }
            else { try stack.stopDatabaseService(target: target.id, expectedIdentity: target) }
            return .databaseChanged
        }
    }

    func openDatabaseAdmin() {
        performDatabaseAdminAction { stack, target in
            let result = try stack.openDatabaseAdminResult(target: target.id, expectedIdentity: target)
            return .open(result.url, result.startedDatabase)
        }
    }

    func stopDatabaseAdmin() {
        guard databaseCloseBlock == nil else { return }
        performDatabaseAdminAction { stack, target in
            try stack.stopDatabaseAdmin(expectedIdentity: target)
            return .stopped
        }
    }

    func showDatabaseAdminConnection() {
        performDatabaseAdminAction(observeAfter: false) { stack, target in
            .info(try stack.databaseAdminInfo(target: target.id, expectedIdentity: target))
        }
    }

    func selectDatabaseAdminPHP(_ series: String) {
        performDatabaseAdminAction(observeAfter: false) { stack, _ in
            try stack.setDatabaseAdminPHP(series: series)
            return .changedPHP(series)
        }
    }

    func submitDatabaseAdminPassword(_ draft: inout DatabaseAdminPasswordDraft) {
        guard !databaseAdminInteractionLocked, draft.validationError == nil else { return }
        let password = draft.password
        draft = .init()
        performDatabaseAdminAction(failureGuidance: appText("databaseAdmin.setup-retry")) { stack, target in
            try stack.setDatabaseAdminPassword(target: target.id, password: password, expectedIdentity: target)
            return .passwordSet
        }
    }

    private enum DatabaseAdminAction: Sendable {
        case open(URL, Bool), databaseChanged, info(DatabaseAdminConnection), changedPHP(String), passwordSet, stopped
    }

    private func performDatabaseAdminAction(failureGuidance: String? = nil, observeAfter: Bool = true,
                                            _ action: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminAction) {
        guard !databaseAdminInteractionLocked else { return }
        cancelDatabaseObservation()
        let target = databaseAdminSelection
        databaseAdminWorking = true
        adminMessages[target] = nil
        databaseAdminAction = Task {
            defer {
                databaseAdminWorking = false
                if observeAfter { refreshDatabaseAdmin(target: target, automatic: true) }
                resumeRequestedDatabaseObservation()
            }
            do {
                let result = try await Self.background(stack) { try action($0, target) }
                guard quitState == .idle else { return }
                switch result {
                case .databaseChanged:
                    adminStatuses[target] = nil
                    adminConnections[target] = nil
                case .open(let url, let started):
                    var notices = started ? [appText("databaseAdmin.auto-started")] : []
                    if !NSWorkspace.shared.open(url) { notices.append(appText("databaseAdmin.browser-failed")) }
                    if !notices.isEmpty { adminMessages[target] = .message(notices.joined(separator: " ")) }
                case .info(let connection):
                    adminConnections[target] = connection
                case .passwordSet:
                    if accountRecords == nil { accountRecords = [] }
                    accountRecords?.insert(target)
                    adminMessages[target] = .message(appText("databaseAdmin.password-saved"))
                case .stopped:
                    databaseAdminInstance = nil
                    adminMessages[target] = .message(appText("databaseAdmin.web-closed"))
                case .changedPHP(let series):
                    databaseAdminPHP = series
                    adminStatuses.removeAll() // Compatibility blocks refer to the previous series.
                    databaseAdminInstance = nil
                }
            } catch {
                let reason = await safeError(error)
                adminStatuses[target] = nil
                adminConnections[target] = nil
                adminCheckedAt[target] = Date()
                adminMessages[target] = .init(error: reason, retry: failureGuidance)
            }
            await refreshServiceProgress()
        }
    }

}
