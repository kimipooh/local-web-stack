import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class LocalArchiveStoreTests: XCTestCase {
    private let sql = Data("sample\n-- Dump completed on a test host\n".utf8)

    private func fixture(_ body: (LocalStack, URL) throws -> Void) throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        let stack = LocalStack(home: root.appending(path: "local"))
        try directory(stack.layout.backups, privateAccess: true)
        defer { try? fs.removeItem(at: root) }
        try body(stack, root)
    }

    private func detached(_ stack: LocalStack, site: String = "test-site", data: Data? = nil,
                          sealed: Bool = false) throws -> URL {
        let id = UUID()
        let folder = stack.layout.backups.appending(path: "detached-\(site)-\(id)")
        try directory(folder, privateAccess: true)
        let bytes = data ?? sql
        try writePrivateFile(bytes, to: folder.appending(path: "database.sql"))
        if sealed {
            let state = Data("{}".utf8)
            try writePrivateFile(state, to: folder.appending(path: "\(site).json"))
            let record = LocalArchiveManifest(formatVersion: 1, archiveID: id, operationID: UUID(),
                purpose: .recreationResolution, createdAt: Date(), siteID: site, creationId: UUID(),
                schema: "old_db", appliedGeneration: UUID().uuidString, unsaved: true, pending: false,
                members: [
                    .init(name: "database.sql", role: .database, bytes: UInt64(bytes.count), sha256: SiteBackupArchive.digest(bytes)),
                    .init(name: "\(site).json", role: .state, bytes: 2, sha256: SiteBackupArchive.digest(state)),
                ], sealed: true)
            try writePrivateFile(backupJSON(record), to: folder.appending(path: "archive.json"))
        }
        return folder
    }

    private func deleted(_ stack: LocalStack) throws -> URL {
        let file = stack.layout.backups.appending(path: "deleted-another-site-\(UUID().uuidString.lowercased()).sql")
        try writePrivateFile(sql, to: file)
        return file
    }

    private func first(_ stack: LocalStack) throws -> LocalArchiveEntry {
        try XCTUnwrap(stack.listLocalArchives().first)
    }

    private func refused(_ stack: LocalStack, _ entry: LocalArchiveEntry, _ expected: LocalArchiveError,
                         confirmed: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        guard case let .stopped(error, location, removed, _) = stack.deleteLocalArchive(entry, confirmed: confirmed)
        else { return XCTFail("Unexpected deletion", file: file, line: line) }
        XCTAssertEqual(error, expected, file: file, line: line)
        XCTAssertEqual(location.path, entry.location.path, file: file, line: line)
        XCTAssertTrue(removed.isEmpty, file: file, line: line)
    }

    func testKindsAndStrictDirectChildrenWithoutSettingsOrRegistry() throws {
        try fixture { stack, _ in
            let new = try detached(stack, sealed: true)
            let old = try detached(stack, site: "old-name-a")
            for name in ["old-name-a.json", "db-old-name-a.php", "\(UUID()).sql.gz", ".restore-\(UUID()).json"] {
                try save("", to: old.appending(path: name))
            }
            let journal = stack.layout.backups.appending(path: "detached-journal-\(UUID())")
            try directory(journal)
            try save("{}", to: journal.appending(path: ".restore.json"))
            let single = try deleted(stack)
            for name in ["restore-\(UUID())", "unpublished", "duplicate-\(UUID())", "full", "failed-test",
                         "deleted-registration-demo-\(UUID())", "other", ".retiring-\(UUID())", "detached-bad-uuid",
                         "detached--\(UUID())", "detached-A-\(UUID())", "deleted-wrong-\(UUID()).sql"] {
                try directory(stack.layout.backups.appending(path: name))
            }
            for member in [".localweb-vault", ".hidden", ".reservation", "other.json", "extra", "not-uuid.sql.gz"] {
                try save("", to: detached(stack).appending(path: member))
            }
            // On a case-insensitive volume, writing over database.sql can keep its original spelling.
            let wrongCase = stack.layout.backups.appending(path: "detached-case-\(UUID())")
            try directory(wrongCase)
            try sql.write(to: wrongCase.appending(path: "database.SQL"))
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: wrongCase.path), ["database.SQL"])
            try directory(detached(stack).appending(path: "db-test-site.php"))
            try fs.createSymbolicLink(at: stack.layout.backups.appending(path: "detached-link-\(UUID())"), withDestinationURL: old)
            try fs.createSymbolicLink(at: stack.layout.backups.appending(path: "deleted-link-\(UUID()).sql"), withDestinationURL: single)
            try fs.createSymbolicLink(at: detached(stack).appending(path: "test-site.json"), withDestinationURL: single)
            let hard = try detached(stack)
            try fs.linkItem(at: hard.appending(path: "database.sql"), to: stack.layout.backups.appending(path: "alias"))
            try sql.write(to: stack.layout.backups.appending(path: "deleted-demo-not-an-id.sql"))
            let entries = try stack.listLocalArchives()
            XCTAssertEqual(Set(entries.map(\.id)), Set([new, old, journal, single].map(\.lastPathComponent)))
            let current = try XCTUnwrap(entries.first)
            XCTAssertEqual(current.kind, .detached)
            XCTAssertEqual(current.integrity, .verified)
            XCTAssertEqual(current.formatVersion, 1)
            XCTAssertEqual(current.sealed, true)
            XCTAssertEqual(current.members.map(\.name), ["archive.json", "database.sql", "test-site.json"])
            XCTAssertEqual(current.members[1].role, "database")
            XCTAssertEqual(current.members[1].bytes, UInt64(sql.count))
            XCTAssertEqual(current.members[1].sha256, SiteBackupArchive.digest(sql))
            XCTAssertEqual(current.siteID, "test-site")
            XCTAssertEqual(current.sqlBytes, UInt64(sql.count))
            XCTAssertEqual(current.purpose, .recreationResolution)
            XCTAssertEqual(current.schema, "old_db")
            XCTAssertEqual(current.unsaved, true)
            XCTAssertEqual(current.pending, false)
            XCTAssertNotNil(current.createdAt)
            XCTAssertNil(current.protection)
            let legacy = try XCTUnwrap(entries.first { $0.siteID == "old-name-a" })
            XCTAssertEqual(legacy.kind, .legacy)
            XCTAssertEqual(try stack.inspectLocalArchive(legacy).integrity, .legacy)
            XCTAssertNil(legacy.createdAt)
            XCTAssertTrue(legacy.members.allSatisfy { $0.sha256 == nil })
            let noSQL = try XCTUnwrap(entries.first { $0.siteID == "journal" })
            XCTAssertEqual(noSQL.integrity, .noSQL)
            XCTAssertNil(noSQL.sqlBytes)
            let deleted = try XCTUnwrap(entries.first { $0.siteID == "another-site" })
            XCTAssertEqual(deleted.kind, .deletedSQL)
            XCTAssertEqual(deleted.integrity, .trailerOnly)
        }
    }

    func testCorruptOrUnsealedRecordsNeverFallBackToLegacy() throws {
        try fixture { stack, root in
            let sameSize = try detached(stack, sealed: true)
            try Data("[]".utf8).write(to: sameSize.appending(path: "test-site.json"))
            let truncated = try detached(stack, sealed: true)
            try save("bad", to: truncated.appending(path: "database.sql"))
            let missing = try detached(stack, sealed: true)
            try fs.removeItem(at: missing.appending(path: "test-site.json"))
            let unsealed = try detached(stack, sealed: true).appending(path: "archive.json")
            var fields = try configurationObject(at: unsealed)
            fields["sealed"] = false
            try JSONSerialization.data(withJSONObject: fields).write(to: unsealed)
            try save("{", to: detached(stack).appending(path: "archive.json"))
            _ = try detached(stack, data: Data())
            try save("bad", to: deleted(stack))
            let entries = try stack.listLocalArchives()
            XCTAssertEqual(entries.count, 7)
            XCTAssertEqual(entries.filter { $0.kind == .detached }.count, 5)
            for entry in entries {
                XCTAssertEqual(entry.integrity, .mismatch)
                refused(stack, entry, .invalid)
                XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: LocalArchiveDestination(root.appending(path: "out.sql"))))
            }
            XCTAssertTrue(entryIsMissing(root.appending(path: "out.sql")))
        }
    }

    func testExportExactBytesAndRefuseExistingProtectedAndLinkedPaths() throws {
        try fixture { stack, root in
            _ = try detached(stack, sealed: true)
            let entry = try first(stack)
            let output = root.appending(path: "out.sql")
            var bytes = [UInt64]()
            try stack.exportArchiveSQL(entry, to: LocalArchiveDestination(output)) { done, total in
                XCTAssertEqual(total, UInt64(self.sql.count))
                bytes.append(done)
            }
            XCTAssertEqual(bytes.first, 0)
            XCTAssertEqual(bytes.last, UInt64(sql.count))
            XCTAssertEqual(try Data(contentsOf: output), sql)
            try requirePrivateFile(output, mode: 0o600, type: S_IFREG)
            try save("keep", to: output)
            let before = try BackupFileStamp(output)
            let shared = root.appending(path: "shared")
            try directory(shared.appending(path: "sub"))
            try directory(stack.layout.config, privateAccess: true)
            try encode(Settings(sharedRoot: shared, brewPrefix: root, sitePort: 37801, healthPort: 37802), to: stack.layout.settings)
            let vault = root.appending(path: "custom")
            try directory(vault.appending(path: "sub"))
            try save("marker", to: vault.appending(path: ".localweb-vault"))
            let link = root.appending(path: "link")
            try fs.createSymbolicLink(at: link, withDestinationURL: root)
            let broken = root.appending(path: "broken.sql")
            try fs.createSymbolicLink(at: broken, withDestinationURL: root.appending(path: "missing"))
            for path in [output, broken, root.appending(path: "bad.php"), stack.layout.backups.appending(path: "out.sql"),
                         shared.appending(path: "sub/out.sql"), vault.appending(path: "sub/out.sql"),
                         link.appending(path: "elsewhere.sql")] {
                XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: LocalArchiveDestination(path)))
            }
            XCTAssertEqual(try BackupFileStamp(output), before)
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "keep")
            XCTAssertTrue(entryIsMissing(root.appending(path: "elsewhere.sql")))
        }
    }

    func testParentSwapAfterSelectionAndDuringCopy() throws {
        try fixture { stack, root in
            _ = try deleted(stack)
            let entry = try first(stack)
            for duringCopy in [false, true] {
                let parent = root.appending(path: "out-\(duringCopy)")
                let old = root.appending(path: "old-\(duringCopy)")
                try directory(parent)
                let selected = try LocalArchiveDestination(parent.appending(path: "export.sql"))
                func swap() throws {
                    try fs.moveItem(at: parent, to: old)
                    try directory(parent)
                }
                if !duringCopy { try swap() }
                XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: selected, progress: { count, _ in
                    if duringCopy && count > 0 { try? swap() }
                }))
                XCTAssertEqual(try fs.contentsOfDirectory(atPath: parent.path), [])
                XCTAssertEqual(try fs.contentsOfDirectory(atPath: old.path), [])
            }
        }
    }

    func testCancelDuringCopyAndCompetingDestination() throws {
        try fixture { stack, root in
            let data = Data(repeating: 65, count: 2_500_000) + sql
            _ = try detached(stack, data: data)
            let entry = try first(stack)
            let folder = root.appending(path: "out")
            try directory(folder)
            let url = folder.appending(path: "export.sql")
            let selection = try LocalArchiveDestination(url)
            var cancel = false
            XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: selection, progress: { copied, total in
                if copied > 0 && copied < total { cancel = true }
            }, cancel: { cancel })) { XCTAssertEqual($0 as? LocalArchiveError, .cancelled) }
            XCTAssertTrue(cancel)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: folder.path), [])
            XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: selection, progress: { copied, total in
                if copied == total { try? save("keep", to: url) }
            })) { XCTAssertEqual($0 as? LocalArchiveError, .exists) }
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "keep")
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: folder.path), ["export.sql"])
        }
    }

    func testCancellationDoesNotUnlinkReplacementTemporaryFile() throws {
        try fixture { stack, root in
            _ = try deleted(stack)
            let entry = try first(stack)
            let folder = root.appending(path: "exports")
            try directory(folder)
            let selection = try LocalArchiveDestination(folder.appending(path: "export.sql"))
            var replacement: URL?
            XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: selection, progress: { copied, _ in
                guard copied > 0, let temp = try? fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first
                else { return }
                try? save("keep", to: temp)
                replacement = temp
            }, cancel: { replacement != nil })) { XCTAssertEqual($0 as? LocalArchiveError, .cancelled) }
            XCTAssertEqual(try String(contentsOf: XCTUnwrap(replacement), encoding: .utf8), "keep")
            XCTAssertTrue(entryIsMissing(selection.url))
            try stack.exportArchiveSQL(entry, to: selection)
            XCTAssertEqual(try Data(contentsOf: selection.url), sql)
        }
    }

    func testListingIdentityAndMemberSetExpire() throws {
        for change in ["replace", "add", "remove", "fileLink", "directoryLink", "sameSize", "single"] {
            try fixture { stack, root in
                let target = change == "single" ? try deleted(stack) : try detached(stack, sealed: true)
                let member = target.appending(path: "database.sql")
                let entry = try first(stack)
                let saved = root.appending(path: "saved")
                switch change {
                case "replace":
                    try fs.moveItem(at: target, to: saved)
                    try fs.copyItem(at: saved, to: target)
                case "add": try save("unexpected", to: target.appending(path: "db-test-site.php"))
                case "remove": try fs.removeItem(at: target.appending(path: "test-site.json"))
                case "fileLink":
                    try fs.moveItem(at: member, to: saved)
                    try fs.createSymbolicLink(at: member, withDestinationURL: saved)
                case "directoryLink":
                    try fs.moveItem(at: target, to: saved)
                    try fs.createSymbolicLink(at: target, withDestinationURL: saved)
                case "sameSize": try Data("[]".utf8).write(to: target.appending(path: "test-site.json"), options: .atomic)
                default:
                    try fs.moveItem(at: target, to: saved)
                    try sql.write(to: target)
                }
                XCTAssertThrowsError(try stack.inspectLocalArchive(entry))
                XCTAssertThrowsError(try stack.exportArchiveSQL(entry, to: LocalArchiveDestination(root.appending(path: "copy.sql"))))
                refused(stack, entry, .changed)
                XCTAssertEqual(try Data(contentsOf: change == "single" ? target : member), sql)
            }
        }
    }

    func testResolutionDeletionRestoreFullRestorePlansWorkAndInUse() throws {
        try fixture { stack, _ in
            _ = try detached(stack, sealed: true)
            let entry = try first(stack)
            let state = stack.layout.state
            try directory(state, privateAccess: true)
            let id = entry.archiveID.uuidString.lowercased()
            for name in [".site-resolution-\(UUID()).json", ".deletion-\(UUID()).json", ".restore.json",
                         ".restore-\(UUID()).json", ".full-restore-other.json", ".archive-plan-other.json"] {
                let journal = state.appending(path: name)
                try encode(["references": ["path": "backups/detached-\(entry.siteID)-\(id)"]], to: journal)
                XCTAssertEqual(try stack.inspectLocalArchive(entry).protection, .referenced)
                refused(stack, entry, .referenced)
                try save("{", to: journal)
                refused(stack, entry, .unreadableRecord)
                try fs.removeItem(at: journal)
            }
            let work = state.appending(path: ".delete-other-\(UUID())")
            try directory(work, privateAccess: true)
            try encode(["archiveID": id], to: work.appending(path: "state.json"))
            refused(stack, entry, .referenced)
            try fs.removeItem(at: work)
            let plan = state.appending(path: ".archive-plan-\(entry.siteID).json")
            try encode(["id": entry.siteID], to: plan)
            refused(stack, entry, .referenced)
            try fs.removeItem(at: plan)
            let restore = state.appending(path: ".restore.json")
            try encode(["candidateInode": stack.inode(entry.location)], to: restore)
            refused(stack, entry, .referenced)
            try encode(["candidateInode": UInt64(0)], to: restore)
            // A saved site-deletion plan shares the work directory prefix.
            try encode(["id": "other"], to: state.appending(path: ".delete-plan-other.json"))
            try stack.withLocalArchiveInUse(entry.archiveID) {
                XCTAssertEqual(try stack.inspectLocalArchive(entry).protection, .inUse)
                refused(LocalStack(home: stack.home), entry, .inUse)
            }
            refused(stack, entry, .confirmation, confirmed: false)
            XCTAssertNil(try stack.inspectLocalArchive(entry).protection)
            XCTAssertEqual(try Data(contentsOf: entry.location.appending(path: "database.sql")), sql)
        }
    }

    func testDeletionSQLTransactionAndOrphanWorkAreProtected() throws {
        try fixture { stack, _ in
            let file = try deleted(stack)
            let entry = try first(stack)
            try directory(stack.layout.state, privateAccess: true)
            let journal = stack.layout.state.appending(path: ".deletion-\(entry.archiveID).json")
            try encode(["transaction": entry.archiveID], to: journal)
            refused(stack, entry, .referenced)
            try fs.removeItem(at: journal)
            let work = stack.layout.state.appending(path: ".delete-\(entry.siteID)-\(entry.archiveID.uuidString.lowercased())")
            try directory(work)
            refused(stack, entry, .referenced)
            XCTAssertEqual(try Data(contentsOf: file), sql)
            try fs.removeItem(at: work)
            guard case .deleted = stack.deleteLocalArchive(entry, confirmed: true) else { return XCTFail() }
            XCTAssertTrue(entryIsMissing(file))
        }
    }

    func testDeleteOnlySelectionPreservingNeighborBytesAndInodes() throws {
        try fixture { stack, _ in
            let keep = try detached(stack, site: "keep", sealed: true)
            let vault = stack.layout.backups.appending(path: "detached-vault-\(UUID())")
            let restore = stack.layout.backups.appending(path: "restore-\(UUID())")
            for folder in [vault, restore] { try directory(folder) }
            try save("marker", to: vault.appending(path: ".localweb-vault"))
            try save("contents", to: restore.appending(path: "database.sql"))
            let single = try deleted(stack)
            let neighbors = [vault.appending(path: ".localweb-vault"), restore.appending(path: "database.sql"), single]
                + (try fs.contentsOfDirectory(at: keep, includingPropertiesForKeys: nil))
            let stamps = try neighbors.map(BackupFileStamp.init)
            let bytes = try neighbors.map { try Data(contentsOf: $0) }
            let folders = try [vault, restore, keep].map(FolderIdentity.init)
            for target in [try detached(stack, sealed: true), try detached(stack), try deleted(stack)] {
                let entry = try XCTUnwrap(stack.listLocalArchives().first { $0.id == target.lastPathComponent })
                guard case .deleted = stack.deleteLocalArchive(entry, confirmed: true) else { return XCTFail() }
                XCTAssertTrue(entryIsMissing(target))
                XCTAssertEqual(try neighbors.map(BackupFileStamp.init), stamps)
                XCTAssertEqual(try neighbors.map { try Data(contentsOf: $0) }, bytes)
                XCTAssertEqual(try [vault, restore, keep].map(FolderIdentity.init), folders)
            }
            XCTAssertEqual(Set(try fs.contentsOfDirectory(atPath: stack.layout.backups.path)),
                           Set([vault, restore, keep, single].map(\.lastPathComponent)))
        }
    }

    #if DEBUG
    func testSurpriseAfterRetirementOrFirstUnlinkLeavesSQLAndReportsRemainder() throws {
        for checkpoint in ["archiveRetired", "archiveMemberRemoved"] {
            try fixture { stack, _ in
                _ = try detached(stack, sealed: true)
                let entry = try first(stack)
                var interrupted = stack
                interrupted.backupCheckpoint = { phase in
                    guard phase == checkpoint,
                          let name = try? fs.contentsOfDirectory(atPath: stack.layout.backups.path)
                            .first(where: { $0.hasPrefix(".retiring-") }) else { return }
                    try? save("unexpected", to: stack.layout.backups.appending(path: name + "/unexpected"))
                }
                guard case let .stopped(reason, location, removed, remaining) =
                        interrupted.deleteLocalArchive(entry, confirmed: true) else { return XCTFail() }
                XCTAssertEqual(reason, .changed)
                XCTAssertTrue(location.lastPathComponent.hasPrefix(".retiring-"))
                XCTAssertEqual(removed, checkpoint == "archiveRetired" ? [] : ["test-site.json"])
                XCTAssertEqual(remaining, try fs.contentsOfDirectory(atPath: location.path).sorted())
                XCTAssertEqual(try Data(contentsOf: location.appending(path: "database.sql")), sql)
                XCTAssertEqual(try String(contentsOf: location.appending(path: "unexpected"), encoding: .utf8), "unexpected")
            }
        }
    }
    #endif

    func testLegacyArchiveNamedArchiveNeverDowngradesBrokenManifest() throws {
        try fixture { stack, _ in
            let old = try detached(stack, site: "archive")
            let file = old.appending(path: "archive.json")
            let state = GenerationState(generation: "before", unsaved: true, creationId: UUID(), database: "lw_demo")
            try encode(state, to: file)
            let entry = try first(stack)
            XCTAssertEqual(entry.kind, .legacy)
            XCTAssertEqual(entry.integrity, .legacy)
            var fields = try configurationObject(at: file)
            fields["formatVersion"] = 1
            try JSONSerialization.data(withJSONObject: fields).write(to: file)
            XCTAssertEqual(try first(stack).integrity, .mismatch)
            refused(stack, try first(stack), .invalid)
            try encode(state, to: file)
            guard case .deleted = stack.deleteLocalArchive(try first(stack), confirmed: true) else { return XCTFail() }
            let writer = try LocalArchiveWriter(layout: stack.layout, site: "demo", id: UUID())
            try writer.seal(purpose: .archiveLocal, operationID: nil, creationId: UUID(), schema: "lw_demo",
                            generation: "before", unsaved: false, pending: false)
            XCTAssertEqual(try first(stack).appliedGeneration, "before")
        }
    }

    #if DEBUG
    private func sqlIntents(_ stack: LocalStack) throws -> [String] {
        try fs.contentsOfDirectory(atPath: stack.layout.state.path).filter { $0.hasPrefix(".retiring-sql-") }
    }

    func testFailedSQLRenameRemovesOnlyItsOwnIntent() throws {
        try fixture { stack, _ in
            let file = try deleted(stack)
            let entry = try first(stack)
            let backups = stack.layout.backups
            let other = stack.layout.state.appending(path: ".retiring-sql-\(UUID()).json")
            try directory(stack.layout.state, privateAccess: true)
            try writePrivateFile(Data("keep".utf8), to: other)
            var interrupted = stack
            interrupted.backupCheckpoint = { point in
                if point == "archiveIntentSaved" { XCTAssertEqual(chmod(backups.path, 0o500), 0) }
            }
            defer { XCTAssertEqual(chmod(backups.path, 0o700), 0) }
            refused(interrupted, entry, .io)
            XCTAssertEqual(try Data(contentsOf: file), sql)
            XCTAssertEqual(try sqlIntents(stack), [other.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: other), Data("keep".utf8))
        }
    }

    func testSQLIntentUnlinkFailureStopsAfterRemovingSQL() throws {
        try fixture { stack, _ in
            let file = try deleted(stack)
            let entry = try first(stack)
            let state = stack.layout.state
            var interrupted = stack
            interrupted.backupCheckpoint = { point in
                if point == "archiveMemberRemoved" { XCTAssertEqual(chmod(state.path, 0o500), 0) }
            }
            defer { XCTAssertEqual(chmod(state.path, 0o700), 0) }
            guard case .stopped(.io, let location, let removed, _) = interrupted.deleteLocalArchive(entry, confirmed: true)
            else { return XCTFail("Failed intent cleanup must not report deletion success") }
            XCTAssertEqual(removed, [location.lastPathComponent])
            XCTAssertTrue(entryIsMissing(file) && entryIsMissing(location))
            XCTAssertEqual(try sqlIntents(stack).count, 1)
        }
    }

    func testRetiredSQLRequiresRecordedIdentityAndHashAfterRestart() throws {
        try fixture { stack, _ in
            _ = try deleted(stack)
            let original = try first(stack)
            let backups = stack.layout.backups
            let saved = backups.appending(path: "saved")
            var interrupted = stack
            interrupted.backupCheckpoint = { point in
                guard point == "archiveRetired", let name = try? fs.contentsOfDirectory(atPath: backups.path)
                    .first(where: { $0.hasPrefix(".retiring-") }) else { return }
                try? fs.moveItem(at: backups.appending(path: name), to: saved)
            }
            guard case .stopped(_, let location, _, _) = interrupted.deleteLocalArchive(original, confirmed: true)
            else { return XCTFail() }
            XCTAssertEqual(try sqlIntents(stack).count, 1)
            let fresh = LocalStack(home: stack.home)
            let unknown = backups.appending(path: ".retiring-\(UUID())")
            try writePrivateFile(sql, to: unknown)
            try writePrivateFile(sql, to: location)
            XCTAssertTrue(try fresh.listLocalArchives().isEmpty) // same bytes, wrong identity
            try fs.removeItem(at: location)
            try fs.moveItem(at: saved, to: location)
            let handle = try FileHandle(forWritingTo: location)
            try handle.write(contentsOf: Data("X".utf8))
            XCTAssertTrue(try fresh.listLocalArchives().isEmpty) // same inode and size, wrong digest
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: sql)
            try handle.close()
            let found = try first(fresh)
            XCTAssertEqual(found.kind, .deletedSQL)
            XCTAssertEqual(found.archiveID, original.archiveID)
            XCTAssertEqual(found.siteID, original.siteID)
            XCTAssertEqual(found.location.path, location.path)
            guard case .deleted = fresh.deleteLocalArchive(found, confirmed: true) else { return XCTFail() }
            XCTAssertTrue(entryIsMissing(location))
            XCTAssertTrue(try sqlIntents(fresh).isEmpty)
            XCTAssertEqual(try Data(contentsOf: unknown), sql)
        }
    }

    func testDeletedSQLRechecksRenamedFileBeforeUnlink() throws {
        try fixture { stack, _ in
            _ = try deleted(stack)
            let entry = try first(stack)
            let saved = stack.layout.backups.appending(path: "saved")
            var racing = stack
            racing.backupCheckpoint = { point in
                guard point == "archiveRetired", let name = try? fs.contentsOfDirectory(atPath: stack.layout.backups.path)
                    .first(where: { $0.hasPrefix(".retiring-") }) else { return }
                let target = stack.layout.backups.appending(path: name)
                try? fs.moveItem(at: target, to: saved)
                try? save("replacement", to: target)
            }
            guard case .stopped(.changed, let location, let removed, _) = racing.deleteLocalArchive(entry, confirmed: true)
            else { return XCTFail() }
            XCTAssertTrue(removed.isEmpty)
            XCTAssertEqual(try Data(contentsOf: saved), sql)
            XCTAssertEqual(try String(contentsOf: location, encoding: .utf8), "replacement")
        }
    }
    #endif

    func testArchiveStateNameCollisionAndExclusiveCreation() throws {
        try fixture { stack, root in
            let id = UUID()
            let state = root.appending(path: "archive.json")
            try save("{}", to: state)
            let writer = try LocalArchiveWriter(layout: stack.layout, site: "archive", id: id)
            XCTAssertThrowsError(try LocalArchiveWriter(layout: stack.layout, site: "archive", id: id))
            try writer.copy(state, expectedHash: fileDigest(state).sha256)
            let operation = UUID()
            try writer.seal(purpose: .temporaryRecovery, operationID: operation, creationId: UUID(), schema: nil,
                            generation: nil, unsaved: nil, pending: false)
            let record = try decodeUniqueRecord(LocalArchiveManifest.self, from: writer.url.appending(path: "archive.json"))
            XCTAssertEqual(record.operationID, operation)
            XCTAssertEqual(record.members.first?.name, "state-archive.json")
            XCTAssertEqual(try first(stack).integrity, .verified)
        }
    }

    func testLocalizedArchiveStrings() throws {
        for language in ["ja", "en"] {
            let bundle = try XCTUnwrap(Localization.resourceBundle(in: Localization.bundle, language: language))
            let file = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file),
                                                                               format: nil) as? [String: String])
            let strings = Localization.$languageOverride.withValue(language) {
                LocalArchiveKind.allCases.map(\.label) + LocalArchiveIntegrity.allCases.map(\.label)
                    + LocalArchivePurpose.allCases.map(\.label) + LocalArchiveError.allCases.compactMap(\.errorDescription)
            }
            XCTAssertEqual(strings.sorted(), table.filter { $0.key.hasPrefix("archiveStore.") }.values.sorted())
            XCTAssertTrue(strings.allSatisfy { !$0.isEmpty && !$0.contains("%") })
        }
    }
}
