import Foundation

public struct GenerationSummary: Sendable, Identifiable {
    public let id: String
    public let createdAt: Date
    public let host: String
    public let parent: String?
}

public struct SiteGenerations: Sendable {
    public let local: String?
    public let unsaved: Bool
    public let pending: Bool
    public let newer: Bool
    public let branched: Bool
    public let issues: [String]
    public let blocked: String?
    public let entries: [GenerationSummary]
}

public struct DashboardSite: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let php: String?
    public let usesDatabase: Bool
    public let url: URL
    public let published: Bool
    public let generations: SiteGenerations?
    public let lastError: String?
    var recordedSaveFailure: String? = nil
    public var saveFailure: String? { recordedSaveFailure ?? lastError.flatMap(SaveFailure.display) }
    public var canAdoptLocalData = false
    public var canArchiveLocalData = false
}

public struct DashboardConfiguration: Sendable {
    public let sharedRoot: URL
    public let sitePort: UInt16
    public let healthPort: UInt16
    public var interruptedRestores: [String] = []
    public var recoveryProblems: [String] = []
    public let interruptedDeletions: [String]
    public let sites: [DashboardSite]
}

public struct ShutdownSaveFailure: LocalizedError {
    public let attemptedSites: Set<String>
    public let errorDescription: String?
    public let requiresDatabaseRestart: Bool
}
