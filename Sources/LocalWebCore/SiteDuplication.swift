import Darwin
import Foundation

package struct BackupDuplicatePreview: Sendable {
    package let source: BackupSource?
    package let target: BackupImportTarget?
    package let notices: [BackupImportNotice]
    package let refusals: [BackupImportConflict]
    let origin: DuplicateOrigin?
}

struct DuplicateOrigin: Equatable, Sendable {
    let site: Site
    let settings: Settings
    let registration: String
    let folder: FolderIdentity?
    let file: BackupFileStamp?

    init(_ site: Site, settings: Settings, registry: SiteRegistry) throws {
        guard let index = registry.sites.firstIndex(of: site) else { throw ImportReviewChanged() }
        self.site = site
        self.settings = settings
        registration = try SiteBackupArchive.digest(registry.registration(at: index))
        let location = settings.htdocs.appending(path: site.path)
        guard SiteBackupArchive.isCanonical(location) else { throw ImportReviewChanged() }
        if site.isSingleFile(in: settings) {
            file = try BackupFileStamp(location)
            folder = nil
        } else {
            file = nil
            folder = try FolderIdentity(location)
        }
        if let expected = site.folderIdentity {
            guard let folder, expected.relation(to: folder) != .replaced else { throw ImportReviewChanged() }
        }
    }

    func check(_ stack: LocalStack, settings: Settings) throws {
        guard (try? Self(site, settings: settings, registry: SiteRegistry(settings))) == self,
              (try? stack.requireNoResolution(site)) != nil,
              (try? stack.requireNoBackupRestore(site.id)) != nil else { throw ImportReviewChanged() }
    }
}

package struct BackupDuplicateSession: Sendable {
    let job: DuplicateJob
    let source: DuplicateOrigin
    package let admission: BackupCleanup.Status
    package let database: BackupCleanup.Status
    let file: VerifiedBackupFile
    package var createdAt: String { file.createdAt }
    package var summary: BackupSource { file.source }
    package var temporaryVault: URL { job.vault.folder }

    func validate(in vault: BackupVault) throws {
        guard let receipt = job.receipt, try BackupReceipt(vault.requireSupported(job.generation), in: vault) == receipt,
              receipt.manifestSHA256 == file.manifestSHA256 else { throw ImportReviewChanged() }
    }
}

package struct BackupLeftover: Sendable {
    package let path: URL
    package let reason: BackupFailure.Kind
    package var message: String { coreText("backupFailure." + reason.rawValue) }
}

// Only the operation that obtained an exclusive directory may retire it. The UUID
// in a directory name is never by itself authority to delete anything.
struct DuplicateJob: Sendable {
    let vault: BackupVaultIdentity
    let folder: FolderIdentity
    let marker: BackupFileStamp
    let lock: BackupFileStamp
    let generation = UUID()
    var receipt: BackupReceipt?

    init(_ stack: LocalStack, settings: Settings, run: BackupRun) throws {
        let path = stack.layout.backups.appending(path: "duplicate-" + UUID().uuidString)
        _ = try BackupVault.destination(stack: stack, settings: settings, location: path, allowShared: false)
        guard mkdir(path.path, 0o700) == 0 else { throw backupError("vault") }
        do {
            folder = try FolderIdentity(path)
            let created = try BackupVault(stack: stack, settings: settings, location: path, allowShared: false, mode: .createNew)
            vault = created.identity
            marker = try BackupFileStamp(path.appending(path: ".localweb-vault"))
            let file = path.appending(path: ".lock")
            try SiteBackupArchive.output(file).close()
            lock = try BackupFileStamp(file)
            try check(created)
        } catch {
            // A partial initialization without all three identities cannot authorize deletion.
            run.cleanup.keep(path, error)
            throw error
        }
    }

    func check(_ current: BackupVault) throws {
        guard current.identity == vault, try FolderIdentity(current.folder) == folder,
              try BackupFileStamp(current.folder.appending(path: ".localweb-vault")) == marker,
              try BackupFileStamp(current.folder.appending(path: ".lock")) == lock else { throw ImportReviewChanged() }
        try current.recheck(vault.marker)
    }

    func locked<T>(_ stack: LocalStack, settings: Settings, run: BackupRun, _ body: (BackupVault) throws -> T) throws -> T {
        guard vault.folder.deletingLastPathComponent().path == stack.layout.backups.path else { throw ImportReviewChanged() }
        let current = try BackupVault(stack: stack, settings: settings, location: vault.folder, allowShared: false, mode: .openExisting)
        try check(current)
        run.begin(.locking)
        return try stack.withLocalLock(at: current.folder.appending(path: ".lock"), deadline: .now, existingOnly: true) {
            try check(current)
            return try body(current)
        }
    }

    func remove(_ stack: LocalStack, run: BackupRun) {
        var retained = vault.folder
        do {
            try stack.withImportLocks(run) { settings in
                try locked(stack, settings: settings, run: run) { current in
                    run.begin(.deleting)
                    if let receipt {
                        guard try BackupReceipt(current.requireSupported(generation), in: current) == receipt else {
                            throw ImportReviewChanged()
                        }
                        try stack.requireNoBackupRestore(receipt.site)
                        _ = try current.change(generation, action: "delete", run: run)
                    }
                    try check(current)
                    let path = current.folder
                    let names = [".localweb-vault", ".lock"]
                    guard Set(try fs.contentsOfDirectory(atPath: path.path)) == Set(names) else { throw backupError("vault") }
                    let fd = open(SiteBackupArchive.noFollowPath(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                    guard fd >= 0 else { throw backupError("vault") }
                    defer { close(fd) }
                    var info = stat()
                    let retired = stack.layout.backups.appending(path: ".retired-" + UUID().uuidString)
                    guard fstat(fd, &info) == 0, info.st_dev == folder.device, info.st_ino == folder.inode,
                          renamex_np(path.path, retired.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("vault") }
                    retained = retired
                    guard try FolderIdentity(retired) == folder,
                          Set(try fs.contentsOfDirectory(atPath: retired.path)) == Set(names) else { throw ImportReviewChanged() }
                    for (name, stamp) in zip(names, [marker, lock]) {
                        guard try BackupFileStamp(retired.appending(path: name)) == stamp,
                              unlinkat(fd, name, 0) == 0 else { throw ImportReviewChanged() }
                    }
                    guard try FolderIdentity(retired) == folder, rmdir(retired.path) == 0 else { throw backupError("vault") }
                }
            }
        } catch { run.cleanup.keep(retained, error) }
    }
}

extension BackupCleanup {
    mutating func keep(_ path: URL, _ error: Error) {
        retained = retained ?? path
        leftovers.append(.init(path: path, reason: BackupFailure.classify(error)))
    }
}

extension LocalStack {
    func duplicatePreview(_ id: String, target: BackupImportTarget?, settings: Settings, run: BackupRun? = nil) throws -> BackupDuplicatePreview {
        let registry = try SiteRegistry(settings)
        guard let site = registry.sites.first(where: { $0.id == id }) else {
            return .init(source: nil, target: nil, notices: [], refusals: [.unregistered], origin: nil)
        }
        let source = BackupSource(site, singleFile: site.isSingleFile(in: settings), port: settings.sitePort)
        var notices: [BackupImportNotice] = [.temporary]
        var issues: [BackupImportConflict] = []
        let origin = try? DuplicateOrigin(site, settings: settings, registry: registry)
        if origin == nil { issues.append(.sourceChanged) }
        if (try? requireNoBackupRestore(id)) == nil { issues.append(.interrupted) }
        if (try? requireNoResolution(site)) == nil { issues.append(.resolution) }
        let folder = settings.htdocs.appending(path: site.path)
        if site.multisiteDomain != nil { issues.append(.multisite) }
        if !issues.isEmpty {
            return .init(source: source, target: nil, notices: notices, refusals: issues, origin: origin)
        }
        let proposed = try target ?? copyCandidate(for: source, settings: settings, registry: registry, run: run)
        issues += try importConflicts(proposed, source: source, settings: settings, registry: registry, duplicating: true)
        if issues.isEmpty { try requireImportVolume(settings.htdocs.appending(path: proposed.path)) }
        if site.kind == .wordpress {
            notices.append(.wordpress)
            do {
                let destination = settings.htdocs.appending(path: proposed.path)
                if !issues.contains(.invalidPath),
                   try wordpressMove(site, folder: folder, settings: settings, destination: destination,
                                     path: proposed.path) != nil { notices.append(.rewrite) }
            } catch let issue as BackupImportConflict { issues.append(issue) }
        } else if site.kind == .php, phpNeedsReview(folder, schema: site.database) {
            notices.append(.phpConnection)
        }
        return .init(source: source, target: proposed, notices: notices, refusals: issues, origin: origin)
    }

    func captureDuplicate(_ preview: BackupDuplicatePreview, run: BackupRun) throws -> BackupDuplicateSession {
        guard preview.refusals.isEmpty, let origin = preview.origin, let target = preview.target else {
            throw backupError("site")
        }
        run.reviewedSite = try BackupSiteReview(site: origin.site, settings: origin.settings)
        run.duplicatePreview = preview
        _ = try executeBackup(action: "create", site: origin.site.id, run: run)
        guard let job = run.job, let receipt = job.receipt else { throw backupError("invalid") }
        run.cleanup.sourceAdmission = run.cleanup.admission
        run.cleanup.sourceDatabase = run.cleanup.database
        run.duplicatePreview = nil
        return try withImportLocks(run) { settings in
            try job.locked(self, settings: settings, run: run) { vault in
                let file = vault.archive(job.generation)
                let identity = try BackupFileIdentity(file)
                let (manifest, digest) = try SiteBackupArchive.supportedManifest(file)
                guard digest == receipt.manifestSHA256, manifest.siteID == origin.site.id,
                      manifest.creationId == origin.site.creationId, manifest.multisite == nil,
                      target.id != origin.site.id else { throw ImportReviewChanged() }
                return BackupDuplicateSession(job: job, source: origin, admission: run.cleanup.admission,
                    database: run.cleanup.database,
                    file: VerifiedBackupFile(manifest, digest: digest, file: file, identity: identity))
            }
        }
    }
}
