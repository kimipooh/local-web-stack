import Foundation
import LocalWebCore

enum QuitState: Equatable {
    case idle, preparing, saving, failed, confirmingDiscard, stopping, saveReport, finished

    enum TerminationRequest {
        case begin, waitForReply, terminate
    }

    var terminationRequest: TerminationRequest {
        switch self {
        case .idle: .begin
        case .finished: .terminate
        default: .waitForReply
        }
    }

    var progressLabel: String? {
        switch self {
        case .preparing: appText("dashboardModel.preparing-to-quit")
        case .saving: appText("dashboardModel.saving-before-quit")
        case .stopping: appText("dashboardModel.stopping-services")
        default: nil
        }
    }

    mutating func show(_ progress: LocalStack.ShutdownProgress) {
        switch progress {
        case .saving: self = .saving
        case .stopping: self = .stopping
        }
    }

    mutating func request() -> Bool {
        guard self == .idle else { return false }
        self = .preparing
        return true
    }

    mutating func fail() { self = .failed }
    mutating func retry() { self = .preparing }
    mutating func confirmDiscard() { self = .confirmingDiscard }
    mutating func discard() { self = .stopping }
    mutating func showingSaveReport() { self = .saveReport }
    mutating func finish() { self = .finished }
    mutating func cancel() { self = .idle }
}

enum ServicePresentation {
    static func label(state: ServiceState?, transition: ServiceState? = nil, failed: Bool = false) -> String {
        (transition ?? state)?.label ?? (failed ? appText("presentation.check-failed") : appText("dashboardView.checking"))
    }

    static func icon(_ state: ServiceState?) -> String {
        switch state {
        case .running: "checkmark.circle.fill"
        case .stopped: "stop.circle"
        case .failed, .unresponsive: "exclamationmark.triangle"
        case .starting, .stopping, nil: "clock"
        }
    }

    static func runningSummary(_ running: [String]?) -> String {
        if let running, !running.isEmpty {
            return appText("dashboardView.running", running.joined(separator: Localization.listSeparator))
        }
        return appText(running == nil ? "dashboardView.checking-running-services" : "dashboardView.no-services-running")
    }
}

enum LaunchPresentation {
    static func stop(savesDatabase: Bool) -> String {
        appText(savesDatabase ? "dashboardView.stop-save" : "dashboardView.stop")
    }

    static func regularStart(mode: StackMode, site: String?, reapplying: Bool) -> String {
        guard mode == .site, let site else { return appText("dashboardView.start") }
        return appText(reapplying ? "dashboardView.reapply-site" : "dashboardView.start-site", site)
    }
}

struct DashboardServiceGroups {
    struct Tile: Identifiable {
        let id: String
        let name: String
        let owner: String
        let state: String
        let icon: String
        let running: Bool
        let inProgress: Bool
        var version: String? = nil
        var checkedAt: Date? = nil
        var error: String? = nil
        var hasDetails = true
        var title: String { appText("dashboardView.service-title", name, owner) }
        var accessibilityLabel: String { [title, state].joined(separator: ", ") }
    }

    let web: [Tile]
    let database: [Tile]
    let php: [Tile]

    init(statuses: [ServiceStatus], progress: [String: DashboardServiceProgress], statusFailed: Bool,
         versions: [String: BinaryVersion], phpVersions: [String: String], expectedPHP: [String]) {
        func regular(_ service: String, name: String, version: String?) -> Tile {
            let status = statuses.first { $0.service == service }
            let live = progress[service]
            let transition = live?.state
            let state = transition ?? status?.state
            return Tile(id: service, name: name, owner: appText("dashboardView.services-websites"),
                        state: ServicePresentation.label(state: status?.state, transition: transition, failed: statusFailed),
                        icon: ServicePresentation.icon(state), running: state == .running,
                        inProgress: state == .starting || state == .stopping, version: version,
                        checkedAt: state == status?.state ? status?.checkedAt : nil,
                        error: live == nil ? status?.error : live?.error, hasDetails: status != nil || live != nil)
        }

        web = [regular("apache", name: "Apache", version: versions["apache"]?.label ?? appText("dashboardView.checking"))]
        database = [regular("mariadb", name: "MariaDB", version: versions["mariadb"]?.label ?? appText("dashboardView.checking"))]
        let observed = Set(statuses.map(\.service)).union(progress.keys)
        let services = Set(expectedPHP.map { "php-fpm-" + $0 }).union(observed.filter { $0.hasPrefix("php-fpm-") })
        php = services.sorted { $0.compare($1, options: .numeric) == .orderedAscending }.map { service in
            let series = String(service.dropFirst("php-fpm-".count))
            return regular(service, name: "PHP-FPM " + series, version: phpVersions[series])
        }
    }


}

enum SitePresentation {
    static func publication(published: Bool, apache: ServiceState?, error: String?) -> String {
        if error != nil { return appText("presentation.needs-review") }
        guard published else { return appText("presentation.stopped") }
        switch apache {
        case .running: return appText("presentation.published")
        case .stopped, nil: return appText("presentation.stopped")
        default: return appText("presentation.needs-review")
        }
    }

    static func generationLabels(usesDatabase: Bool, saving: Bool, failed: Bool,
                                 unsaved: Bool, saved: Bool, pending: Bool,
                                 newer: Bool, branched: Bool, hasIssues: Bool, adoptedBranch: Bool = false) -> [String] {
        guard usesDatabase else { return ["—"] }
        if saving { return [appText("presentation.saving")] }
        var labels: [String] = []
        if failed { labels.append(appText("presentation.save-failed")) }
        if unsaved || failed { labels.append(appText("presentation.unsaved")) }
        if pending || hasIssues { labels.append(appText("presentation.review-incomplete-generations-or-history")) }
        if adoptedBranch { labels.append(appText("presentation.adopted-branch")) }
        if branched { labels.append(appText("presentation.branched-history")) }
        if newer { labels.append(appText("presentation.newer-generation-available")) }
        if labels.isEmpty { labels.append(saved ? appText("presentation.saved") : appText("presentation.no-generations")) }
        return labels
    }
}
