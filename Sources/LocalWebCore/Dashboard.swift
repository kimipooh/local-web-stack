import Foundation

public struct GenerationSummary: Sendable, Identifiable {
    public let id: String
    public let createdAt: Date
    public let host: String
    public let parent: String?
    public var pruned = false
}

extension GenerationSummary {
    init(_ generation: Generation) {
        self.init(id: generation.id, createdAt: generation.createdAt, host: generation.host, parent: generation.parent)
    }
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
    public var latest: GenerationSummary? = nil
    public var heads: [String] = []
    public var fingerprint: String? = nil
    public var canStartFromLatest = false
    package var canRetryPending = false
    public var uploadWarnings: [String] = []
    public var adoptedBranch: GenerationSummary? = nil
}

public struct DatabaseSaveReport: Sendable {
    var messages: [String] = []
    var uploads: [Bool] = []
    public var requiresAttention: Bool { uploads.contains(false) || skippedSave }
    var skippedSave = false

    mutating func skipFullRestore(_ site: Site) {
        skippedSave = true
        messages.append(coreText("stack.skipped-save", site.name, site.id, coreText("backupRecovery.pending")))
    }

    public var text: String? {
        guard !messages.isEmpty else { return nil }
        var lines = messages
        if !uploads.isEmpty {
            if uploads.allSatisfy({ $0 }) {
                lines.append(coreText("stack.save-sync-confirmed"))
            } else {
                lines.append(coreText("stack.save-sync-unconfirmed"))
                lines.append(Localization.syncReminder)
            }
        }
        return lines.joined(separator: "\n")
    }
}

// Observations only. The locked start and archive checks remain authoritative.
package enum StartBlocker: Hashable, Sendable, Error {
    case busy
    case socketPathTooLong
    case interruptedResolution
    case interruptedFullRestore
    case interruptedRestore
    case interruptedDeletion
    case registrationChanged
    case unrecognizedRegistration(String)
    case sharedFolder(String)
    case unreadableState
    case missingLocalID
    case missingSharedID
    case legacyRegistration
    case sameCreation
    case unverifiedIdentity
    case unknownOrigin
    case databaseMismatch
    case invalidConnection
    case sharedDatabase
    case invalidPending
    case pendingDump
    case syncIncomplete
    case missingDump
    case missingManifest
    case incompleteGeneration
    case invalidManifest
    case corruptDump
    case invalidHistory
    case foreignGeneration
    case noHead
    case multipleHeads
    case missingApplied
    case differentCreations(local: UUID, shared: UUID)
    case unsaved
    case pendingWhilePublished
    case branchChoice
    case saveFailure
    case unknownSaveState
    case published
    case adminWrites
    case unregisteredDatadir
    case serviceUnavailable
    case planChanged

    var key: String {
        switch self {
        case .busy: "startBlocker.busy"
        case .socketPathTooLong: "startBlocker.socketPathTooLong"
        case .interruptedResolution: "startBlocker.interruptedResolution"
        case .interruptedFullRestore: "startBlocker.interruptedFullRestore"
        case .interruptedRestore: "startBlocker.interruptedRestore"
        case .interruptedDeletion: "startBlocker.interruptedDeletion"
        case .registrationChanged: "startBlocker.registrationChanged"
        case .unrecognizedRegistration: "startBlocker.unrecognizedRegistration"
        case .sharedFolder: "startBlocker.sharedFolder"
        case .unreadableState: "startBlocker.unreadableState"
        case .missingLocalID: "startBlocker.missingLocalID"
        case .missingSharedID: "startBlocker.missingSharedID"
        case .legacyRegistration: "startBlocker.legacyRegistration"
        case .sameCreation: "startBlocker.sameCreation"
        case .unverifiedIdentity: "startBlocker.unverifiedIdentity"
        case .unknownOrigin: "startBlocker.unknownOrigin"
        case .databaseMismatch: "startBlocker.databaseMismatch"
        case .invalidConnection: "startBlocker.invalidConnection"
        case .sharedDatabase: "startBlocker.sharedDatabase"
        case .invalidPending: "startBlocker.invalidPending"
        case .pendingDump: "startBlocker.pendingDump"
        case .syncIncomplete: "startBlocker.syncIncomplete"
        case .missingDump: "startBlocker.missingDump"
        case .missingManifest: "startBlocker.missingManifest"
        case .incompleteGeneration: "startBlocker.incompleteGeneration"
        case .invalidManifest: "startBlocker.invalidManifest"
        case .corruptDump: "startBlocker.corruptDump"
        case .invalidHistory: "startBlocker.invalidHistory"
        case .foreignGeneration: "startBlocker.foreignGeneration"
        case .noHead: "startBlocker.noHead"
        case .multipleHeads: "startBlocker.multipleHeads"
        case .missingApplied: "startBlocker.missingApplied"
        case .differentCreations: "startBlocker.differentCreations"
        case .unsaved: "startBlocker.unsaved"
        case .pendingWhilePublished: "startBlocker.pendingWhilePublished"
        case .branchChoice: "startBlocker.branchChoice"
        case .saveFailure: "startBlocker.saveFailure"
        case .unknownSaveState: "startBlocker.unknownSaveState"
        case .published: "startBlocker.published"
        case .adminWrites: "startBlocker.adminWrites"
        case .unregisteredDatadir: "startBlocker.unregisteredDatadir"
        case .serviceUnavailable: "startBlocker.serviceUnavailable"
        case .planChanged: "startBlocker.planChanged"
        }
    }

    package var label: String { coreText(key + ".label") }
    package var guidance: String { guidanceMessage.display }
    var guidanceMessage: StoredMessage {
        switch self {
        case .unrecognizedRegistration(let id), .sharedFolder(let id): StoredMessage(key + ".guidance", id)
        default: StoredMessage(key + ".guidance")
        }
    }

    var isInterruption: Bool {
        switch self {
        case .interruptedResolution, .interruptedFullRestore, .interruptedRestore, .interruptedDeletion: true
        default: false
        }
    }

    // Stable within each group. Pending takes precedence on an ordinary start,
    // but follows the new shared history checks when the creation IDs differ.
    private func priority(recreated: Bool) -> Int {
        if self == .interruptedResolution { return -1 }
        if isInterruption { return 1 }
        switch self {
        case .busy: return 0
        case .pendingDump: return recreated ? 5 : 2
        case .syncIncomplete, .missingManifest, .missingDump, .incompleteGeneration, .invalidManifest,
             .corruptDump, .invalidHistory, .foreignGeneration, .noHead, .multipleHeads, .missingApplied: return 3
        case .differentCreations: return 4
        case .unsaved, .pendingWhilePublished, .branchChoice, .saveFailure, .unknownSaveState: return 5
        case .serviceUnavailable, .unregisteredDatadir, .published, .adminWrites: return 6
        default: return 2
        }
    }

    static func ordered(_ reasons: [Self]) -> [Self] {
        let recreated = reasons.contains { if case .differentCreations = $0 { return true }; return false }
        var seen = Set<Self>()
        return reasons.filter { seen.insert($0).inserted }.sorted {
            $0.priority(recreated: recreated) < $1.priority(recreated: recreated)
        }
    }
}

package struct RecreationComparison: Sendable {
    package let siteID: String
    package let name: String
    package let localCreationID: UUID?
    package let localDatabase: String?
    package let appliedID: String?
    package var applied: GenerationSummary?
    package let unsaved: Bool?
    package let pending: Bool?
    package let sharedCreationID: UUID?
    package let sharedDatabase: String?
    package let head: GenerationSummary?
    package let headCount: Int?

    init(_ site: Site, state: GenerationState?, history: GenerationHistory?, saveStateKnown: Bool = true) {
        siteID = site.id
        name = site.name
        localCreationID = state?.creationId
        localDatabase = state?.database
        appliedID = state?.generation
        unsaved = saveStateKnown ? state?.unsaved : nil
        pending = state.map { $0.pending != nil }
        sharedCreationID = site.creationId
        sharedDatabase = site.database
        headCount = history?.heads.count
        if let history, history.blockingIssues.isEmpty, history.heads.count == 1, let id = history.heads.first {
            head = history.records[id].map(GenerationSummary.init)
        } else { head = nil }
    }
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
    public var saveFailure: String? { recordedSaveFailure }
    public var canAdoptLocalData = false
    public var canArchiveLocalData = false
    public var kind: SiteKind = .php
    // Bind GUI operations and selection to the registration in this dashboard snapshot.
    package var restoreRefusal: String? = nil
    package var backupReview: BackupSiteReview? = nil
    package var startBlocker: StartBlocker? = nil
    package var secondaryBlockers: [StartBlocker] = []
    package var comparison: RecreationComparison? = nil
    var clearedHtaccess: HtaccessProblem? = nil
}

public struct DashboardServiceProgress: Equatable, Sendable {
    public let state: ServiceState
    public let error: String?
}

public struct DashboardConfiguration: Sendable {
    public let documentRoot: URL
    public let accessURL: URL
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
