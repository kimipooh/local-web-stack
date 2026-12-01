import LocalWebCore

enum QuitState: Equatable {
    case idle, saving, failed, confirmingDiscard, stopping, finished

    mutating func request() -> Bool {
        guard self == .idle else { return false }
        self = .saving
        return true
    }

    mutating func fail() { self = .failed }
    mutating func retry() { self = .saving }
    mutating func confirmDiscard() { self = .confirmingDiscard }
    mutating func discard() { self = .stopping }
    mutating func finish() { self = .finished }
    mutating func cancel() { self = .idle }
}

enum ServicePresentation {
    static func label(state: ServiceState?, transition: ServiceState? = nil, failed: Bool = false) -> String {
        (transition ?? state)?.label ?? (failed ? appText("presentation.check-failed") : appText("dashboardView.checking"))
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
