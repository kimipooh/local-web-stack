import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

enum LegacyDataFixture {
    static func registration(_ id: String, kind: String) -> [String: Any] {
        var row: [String: Any] = [
            "id": id, "kind": kind, "path": id, "name": "Legacy fixture " + id,
            "database": "lw_" + id.replacingOccurrences(of: "-", with: "_"),
            "creationId": UUID().uuidString, "creationOrigin": "redmine",
            "future": ["nested": [true, 17, NSNull(), ["list": ["literal } , [ \\", "日本語"]]]]
        ]
        if kind == "redmine" { row["redmine"] = ["format": 1, "version": "7.0.4", "additional": ["keep": true]] }
        return row
    }
}

final class LegacyDataTests: XCTestCase {
    func testRegistryKeepsUnsupportedRowsAcrossNormalMutations() throws {
        try fixture { stack, settings in
            let php = Site(id: "php", name: "PHP", path: "php", kind: .php, database: nil, php: "8.3")
            try stack.createSite(id: "plain", kind: .staticSite)
            let plain = try XCTUnwrap(stack.readSites(settings).first)
            let first = LegacyDataFixture.registration("legacy-first", kind: "redmine")
            let middle = LegacyDataFixture.registration("legacy-middle", kind: "redmine")
            let last = LegacyDataFixture.registration("legacy-last", kind: "redmine")
            let future = LegacyDataFixture.registration("future", kind: "new-kind")
            let originals = [first, middle, last, future].map { $0 as NSDictionary }
            let phpRow = try json(SiteRegistry.registration(for: php))
            let plainRow = try json(SiteRegistry.registration(for: plain))
            try write([first, phpRow, middle, plainRow, last, future], to: settings.sites)
            func assertLegacyRows() throws {
                let rows = try rows(in: settings.sites)
                XCTAssertEqual(rows.filter { ["redmine", "new-kind"].contains($0["kind"] as? String ?? "") }
                    .map { $0 as NSDictionary }, originals)
            }
            XCTAssertEqual(try stack.dashboard()?.sites.map(\.id), [php.id, plain.id])
            try makePHPFixture(settings, version: "8.3")
            try makePHPFixture(settings, version: "8.4")
            try stack.addSite(id: "blog", path: "blog", kind: .wordpress, php: "8.3", database: true)
            try assertLegacyRows()
            try stack.setPHP(site: php.id, series: "8.4")
            let identified = try XCTUnwrap(stack.readSites(settings).first { $0.id == php.id })
            XCTAssertEqual(identified.php, "8.4")
            XCTAssertNotNil(identified.creationId)
            XCTAssertEqual(identified.creationOrigin, "legacy")
            XCTAssertEqual(try rows(in: settings.sites).prefix(6).compactMap { $0["id"] as? String },
                           ["legacy-first", "php", "legacy-middle", "plain", "legacy-last", "future"])
            try assertLegacyRows()

            var removed = false
            XCTAssertThrowsError(try stack.deleteSite(id: plain.id, deleteFolder: true) { _ in
                removed = true
                XCTAssertEqual(try self.rows(in: settings.sites).compactMap { $0["id"] as? String },
                               ["legacy-first", "php", "legacy-middle", "legacy-last", "future", "blog"])
                try assertLegacyRows()
                throw LocalWebError("fixture rollback")
            })
            XCTAssertTrue(removed)
            XCTAssertEqual(try rows(in: settings.sites).prefix(6).compactMap { $0["id"] as? String },
                           ["legacy-first", "php", "legacy-middle", "plain", "legacy-last", "future"])
            try assertLegacyRows()
            try stack.deleteSite(id: plain.id)
            try assertLegacyRows()

            let data = try Data(contentsOf: settings.sites)
            for id in ["legacy-first", "legacy-middle", "legacy-last", "future"] {
                XCTAssertThrowsError(try stack.addSite(id: id, path: "other", kind: .staticSite, php: nil, database: false))
                XCTAssertThrowsError(try stack.createSite(id: id, kind: .staticSite))
                let same = Site(id: id, name: id, path: id, kind: .staticSite, database: nil, php: nil)
                XCTAssertThrowsError(try SiteRegistry.apply(.restore(SiteRegistry.registration(for: same), at: 0), id: id, in: settings)) {
                    XCTAssertEqual(($0 as? LocalWebError)?.message,
                                   StoredMessage(id == "future" ? "siteRegistry.unsupported-id" : "siteRegistry.legacy-redmine-id", id))
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), data)
                XCTAssertThrowsError(try stack.start(site: id)) {
                    XCTAssertTrue($0.localizedDescription.contains(id))
                }
                XCTAssertThrowsError(try stack.resumeRestore(id: id)) {
                    XCTAssertTrue($0.localizedDescription.contains(id))
                }
            }
            XCTAssertEqual(try Data(contentsOf: settings.sites), data)
        }
    }

    #if DEBUG
    func testRegistryExchangeAfterFinalComparison() throws {
        for id in ["issues", "new"] {
            try fixture { _, settings in
                let legacy = LegacyDataFixture.registration("issues", kind: "redmine")
                let other = Site(id: "other", name: "Other", path: "other", kind: .staticSite, database: nil, php: nil)
                let incoming = try JSONSerialization.data(withJSONObject: [legacy, json(SiteRegistry.registration(for: other))])
                let site = Site(id: id, name: id, path: id, kind: .staticSite, database: nil, php: nil)
                var attempts = 0
                let writer = SiteRegistry.Writer(beforeSwap: {
                    attempts += 1
                    if attempts == 1 {
                        try incoming.write(to: settings.sites, options: .atomic)
                        XCTAssertEqual(chmod(settings.sites.path, 0o640), 0)
                    }
                })
                let change = SiteRegistry.Change.add(try SiteRegistry.registration(for: site))
                if id == "issues" {
                    XCTAssertThrowsError(try writer.apply(change, id: id, in: settings)) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("siteRegistry.legacy-redmine-id", id))
                    }
                    XCTAssertEqual(try Data(contentsOf: settings.sites), incoming)
                    XCTAssertEqual(attempts, 1)
                } else {
                    try writer.apply(change, id: id, in: settings)
                    XCTAssertEqual(attempts, 2)
                    XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id), ["other", "new"])
                }
                XCTAssertEqual(try rows(in: settings.sites)[0] as NSDictionary, legacy as NSDictionary)
                XCTAssertEqual(try fs.attributesOfItem(atPath: settings.sites.path)[.posixPermissions] as? Int, 0o640)
            }
        }
    }

    func testRegistryPreservesVersionsWhenRollbackRaces() throws {
        try fixture { _, settings in
            let site = Site(id: "new", name: "New", path: "new", kind: .staticSite, database: nil, php: nil)
            let writer = SiteRegistry.Writer(beforeSwap: {
                try self.write([LegacyDataFixture.registration("issues", kind: "redmine")], to: settings.sites)
            }, beforeRollback: {
                try self.write([LegacyDataFixture.registration("third", kind: "future")], to: settings.sites)
            })
            XCTAssertThrowsError(try writer.apply(.add(SiteRegistry.registration(for: site)), id: site.id, in: settings))
            let conflicts = try fs.contentsOfDirectory(at: settings.sharedRoot, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("sites.conflict-") }
            XCTAssertEqual(Set(try conflicts.compactMap { try rows(in: $0).first?["id"] as? String }), ["new", "issues", "third"])
            XCTAssertEqual(try rows(in: settings.sites).first?["kind"] as? String, "redmine")
        }
    }
    #endif

    func testUnclassifiableRegistrationsNeverWriteAndOpaqueNumbersStayExact() throws {
        try fixture { stack, settings in
            let malformed = [
                #"[{"kind":"redmine"}]"#,
                #"[{"id":"legacy","kind":"redmine"},{"id":"legacy","kind":"future"}]"#,
                #"[{"id":"legacy","kind":7}]"#,
                #"[{"id":"legacy","\u0069d":"other","kind":"redmine"}]"#,
                #"[{"id":"legacy","kind":"redmine","kind":"future"}]"#,
                #"[{"id":"bad-site","kind":"php","path":"bad-site","name":"Bad PHP","php":"invalid"}]"#,
                #"{"id":"legacy","kind":"redmine"}"#,
            ]
            for value in malformed {
                let data = Data(value.utf8)
                try data.write(to: settings.sites)
                XCTAssertThrowsError(try stack.createSite(id: "new", kind: .staticSite), value)
                XCTAssertEqual(try Data(contentsOf: settings.sites), data)
            }
            let opaque = #"{"id":"future","kind":"future","future":{"number":1.1234567890123456789012345678901234567890123456789,"exponent":1e999,"value":"} ] \" { ["}}"#
            for encoding in [String.Encoding.utf8, .utf16BigEndian, .utf32LittleEndian] {
                try XCTUnwrap(("[" + opaque + "]").data(using: encoding)).write(to: settings.sites)
                try stack.createSite(id: "new", kind: .staticSite)
                XCTAssertTrue(try String(contentsOf: settings.sites, encoding: .utf8).contains(opaque))
                try removeIfPresent(settings.htdocs.appending(path: "new"))
            }
        }
    }

    #if DEBUG
    func testMAMPImportPreservesMixedRegistrationsOnSuccessAndRollback() throws {
        for fail in [false, true] {
            try SiteLifecycleTests.withMAMPImportFixture { stack, settings, source, initial in
                let legacy = LegacyDataFixture.registration("issues", kind: "redmine")
                let future = LegacyDataFixture.registration("future", kind: "unknown")
                let normal = Site(id: "other", name: "Other", path: "other", kind: .staticSite, database: nil, php: nil)
                let original = [legacy, try json(SiteRegistry.registration(for: normal)), future]
                try write(original, to: settings.sites)
                let bytes = try Data(contentsOf: settings.sites)
                let leftover = stack.home.appending(path: "redmine-import/held")
                try directory(leftover, privateAccess: true)
                XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "held", path: nil, name: nil,
                                                                        php: "8.3", operations: initial)) {
                    XCTAssertTrue($0.localizedDescription.contains(coreText("siteRegistry.legacy-redmine-id", "held")))
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), bytes)
                var operations = initial
                var reachedRequest = false
                if fail {
                    operations.request = { _ in
                        reachedRequest = true
                        return CommandResult(code: 0, text: "500")
                    }
                }
                func run() throws {
                    _ = try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil,
                                                           php: "8.3", operations: operations)
                }
                if fail {
                    XCTAssertThrowsError(try run())
                    XCTAssertTrue(reachedRequest)
                } else { try run() }
                let result = try rows(in: settings.sites)
                XCTAssertEqual(result.prefix(3).map { $0 as NSDictionary }, original.map { $0 as NSDictionary })
                XCTAssertEqual(result.compactMap { $0["id"] as? String }, ["issues", "other", "future"] + (fail ? [] : ["demo"]))
            }
        }
    }
    #endif

    func testUnregisteredLegacyIDsBlockAdmissionAndRestoreOnly() throws {
        try fixture { stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            let generation = try archive(kind: "static", in: vault)
            let paths = [settings.dumps.appending(path: ".redmine/shared"),
                         stack.home.appending(path: "redmine/local"),
                         stack.home.appending(path: "redmine-import/issues"),
                         stack.home.appending(path: "redmine-unregistration/pending.json")]
            for folder in paths.dropLast() { try directory(folder, privateAccess: true) }
            try directory(paths[3].deletingLastPathComponent(), privateAccess: true)
            try save("pending", to: paths[3])
            let before = try snapshot(paths + [settings.sites, settings.htdocs, stack.layout.staging])
            for id in ["shared", "local", "issues", "pending"] {
                func reserved(_ operation: () throws -> Void) {
                    XCTAssertThrowsError(try operation()) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("siteRegistry.legacy-redmine-id", id))
                    }
                }
                reserved { try stack.createSite(id: id, kind: .staticSite) }
                reserved { try stack.addSite(id: id, path: id, kind: .staticSite, php: nil, database: false) }
                reserved { _ = try stack.siteBackup(action: "import", site: id == "issues" ? nil : id,
                                                     file: vault.archive(generation), confirm: true) }
                reserved { _ = try stack.siteBackup(action: "restore", site: id, generation: generation, confirmSharedFiles: true) }
                let site = Site(id: id, name: id, path: id, kind: .staticSite, database: nil, php: nil)
                reserved { try SiteRegistry.apply(.restore(SiteRegistry.registration(for: site), at: 0),
                                                   id: id, in: settings, layout: stack.layout) }
                XCTAssertEqual(try snapshot(paths + [settings.sites, settings.htdocs, stack.layout.staging]), before)
            }
            #if DEBUG
            let late = Site(id: "late", name: "Late", path: "late", kind: .staticSite, database: nil, php: nil)
            let writer = SiteRegistry.Writer(beforeSwap: {
                try directory(stack.home.appending(path: "redmine-import/late"), privateAccess: true)
            })
            XCTAssertThrowsError(try writer.apply(.add(SiteRegistry.registration(for: late)), id: late.id,
                                                   in: settings, layout: stack.layout)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("siteRegistry.legacy-redmine-id", late.id))
            }
            XCTAssertEqual(try snapshot(paths + [settings.sites, settings.htdocs, stack.layout.staging]), before)
            #endif
            let php = Site(id: "local", name: "Local", path: "local", kind: .php, database: nil, php: "8.3")
            try write([json(SiteRegistry.registration(for: php))], to: settings.sites)
            try makePHPFixture(settings, version: "8.4")
            try stack.setPHP(site: php.id, series: "8.4")
            XCTAssertNotNil(try SiteRegistry(settings).sites.first?.creationId)
            try stack.deleteSite(id: php.id)
            XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
        }
    }

    func testDeletionUndoWithLegacyTraceRequiresOriginalFolderAndJournal() throws {
        for mode in ["same", "replaced", "journal"] {
            try fixture { stack, settings in
                try stack.createSite(id: "plain", kind: .staticSite)
                let legacy = settings.dumps.appending(path: ".redmine/plain")
                try directory(legacy, privateAccess: true)
                let before = try snapshot([legacy])
                let row = try SiteRegistry(settings).registration(at: 0)
                var deleting = stack
                #if DEBUG
                if mode == "journal" {
                    deleting.deletionCheckpoint = { point in
                        guard point == "before-rollback-write" else { return }
                        let record = try XCTUnwrap(stack.deletionRecords().first)
                        try removeIfPresent(record.file(stack.layout))
                    }
                }
                #else
                if mode == "journal" { return }
                #endif
                var removed = false
                XCTAssertThrowsError(try deleting.deleteSite(id: "plain", deleteFolder: true) { folder in
                    removed = true
                    XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
                    if mode == "replaced" {
                        try fs.moveItem(at: folder, to: settings.htdocs.appending(path: "original"))
                        try directory(folder)
                    }
                    throw LocalWebError("trash failed")
                })
                XCTAssertTrue(removed)
                let current = try SiteRegistry(settings)
                if mode == "same" {
                    XCTAssertEqual(try current.registration(at: 0), row)
                    XCTAssertTrue(try XCTUnwrap(stack.deletionRecords().first).mayReviewAgain)
                } else {
                    XCTAssertTrue(current.sites.isEmpty)
                    let saved = try XCTUnwrap(fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                        .first { $0.lastPathComponent.hasPrefix("deleted-registration-") })
                    XCTAssertEqual(try Data(contentsOf: saved.appending(path: "deleted-registration.json")), row)
                }
                XCTAssertEqual(try snapshot([legacy]), before)
            }
        }
    }

    func testExistingSiteFullRestoreAndJournalRecoveryWithLegacyTrace() throws {
        for recovery in [nil, "resume", "rollback"] as [String?] {
            try fixture { stack, settings in
                try stack.createSite(id: "plain", kind: .staticSite)
                let site = try XCTUnwrap(SiteRegistry(settings).sites.first)
                let page = settings.htdocs.appending(path: "plain/index.html")
                try save("candidate", to: page)
                let id = try XCTUnwrap(stack.siteBackup(action: "create", site: site.id).generations.first?.generation)
                try save("previous", to: page)
                if recovery != nil {
                    let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
                    try stack.beginBackupRestore(site, settings: settings, vault: vault, id: id, recovery: nil)
                    // Leave the real recovery record after switching the files.
                    _ = try stack.restoreFullBackup(site, settings: settings, vault: vault, recovery: nil, db: nil)
                    let file = try stack.backupJournal(site.id)
                    var journal = try decode(BackupRestoreJournal.self, from: file)
                    journal.phase = "switching-database"
                    try writePrivateFile(backupJSON(journal), to: file)
                }
                let legacy = settings.dumps.appending(path: ".redmine/plain")
                try directory(legacy, privateAccess: true)
                let before = try snapshot([legacy])
                _ = try stack.siteBackup(action: "restore", site: site.id, generation: recovery == nil ? id : nil,
                                         confirmSharedFiles: true, recovery: recovery)
                XCTAssertTrue(entryIsMissing(try stack.backupJournal(site.id)))
                XCTAssertEqual(try String(contentsOf: page, encoding: .utf8), recovery == "rollback" ? "previous" : "candidate")
                XCTAssertEqual(try snapshot([legacy]), before)
            }
        }
    }

    func testRecordedLegacyPortsAreExcludedFromAdminAndApache() throws {
        try fixture { stack, settings in
            let root = stack.home.appending(path: "redmine")
            for dir in ["a/state", "a/run", "b/state", "broken/state"] {
                try directory(root.appending(path: dir), privateAccess: true)
            }
            try write(["ports": ["puma": 49155, "web": 40000, "databaseAdmin": 0],
                       "lanSettings": ["automaticPort": 49156, "manual": ["port": 39215]]],
                      to: root.appending(path: "a/state/install.json"))
            try write(["configuration": ["binding": ["port": 49999]]], to: root.appending(path: "a/run/lan.json"))
            try write(["ports": ["puma": 49152, "web": 65535], "lan": ["port": 23001]], to: root.appending(path: "b/state/install.json"))
            try save("invalid", to: root.appending(path: "broken/state/install.json"))
            let before = try snapshot([root, stack.layout.settings])
            let expected: Set<UInt16> = [49155, 40000, 49156, 39215, 49999, 49152, 65535, 23001]
            XCTAssertEqual(stack.legacyRedminePorts(), expected)
            XCTAssertFalse(expected.contains(try stack.databaseAdminPort(saved: nil, settings: settings)))
            for port in expected {
                XCTAssertFalse(expected.contains(try stack.databaseAdminPort(saved: port, settings: settings)))
                for pair in [(port, settings.healthPort), (settings.sitePort, port)] {
                    XCTAssertThrowsError(try stack.setPorts(site: pair.0, health: pair.1)) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("stack.legacy-redmine-port", String(port)))
                    }
                }
            }
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let result = command(cli, ["--home", stack.home.path, "ports", "--site", "39215", "--health", "49155"])
            XCTAssertNotEqual(result.code, 0)
            XCTAssertTrue(result.text.contains("39215"))
            XCTAssertEqual(try snapshot([root, stack.layout.settings]), before)
        }
    }

    func testMixedVaultAndSettingsPreserveLegacyData() throws {
        try fixture { stack, settings in
            let legacy = LegacyDataFixture.registration("issues", kind: "redmine")
            let unknown = LegacyDataFixture.registration("future", kind: "other")
            try write([legacy, unknown], to: settings.sites)
            try stack.createSite(id: "site", kind: .staticSite)
            let siteFolder = settings.htdocs.appending(path: "site")
            try save("example", to: siteFolder.appending(path: "index.html"))
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)

            var protected = try legacyFiles(stack, settings)
            let old = try archive(kind: "redmine", in: vault)
            let future = try archive(kind: "future", in: vault)
            let broken = try archive(kind: nil, in: vault)
            let futureFormat = try archive(kind: "static", formatVersion: 3, in: vault)
            var unsupported = [old, future, broken, futureFormat]
            for field in [#""kind":"redmine""#, #""\u006bind":"redmine""#, #""redmine":{}"#,
                          #""formatVersion":1"#, #""siteID":"issues""#, #""generation":"invalid""#,
                          #""creationId":null,"creation\u0049d":null"#, #""purpose":"manual""#,
                          #""redmine":null,"redmine":{}"#] {
                unsupported.append(try archive(kind: "static", in: vault, extra: field))
            }
            for id in unsupported { protected.append(vault.generation(id)) }
            let oldCapture = vault.folder.appending(path: ".capture-" + UUID().uuidString)
            let oldWork = stack.layout.staging.appending(path: "full-" + UUID().uuidString)
            for (folder, marker, name) in [(oldCapture, vault.marker, ".reservation"), (oldWork, UUID(), ".full-work")] {
                try directory(folder, privateAccess: true)
                let receipt = folder.appending(path: name)
                try writePrivateFile(backupJSON(BackupVault.Reservation(vault: marker, directory: FolderIdentity(folder))), to: receipt)
                protected.append(folder)
            }
            let candidate = stack.layout.staging.appending(path: "lwABCDEF")
            try directory(candidate, privateAccess: true)
            let verifier = try BackupVerifierReservation(path: candidate, directory: FolderIdentity(candidate))
            let ledger = stack.layout.state.appending(path: ".full-verifier-" + UUID().uuidString)
            let verifierProof = candidate.appending(path: ".full-verifier")
            for file in [ledger, verifierProof] {
                try writePrivateFile(backupJSON(verifier), to: file)
            }
            protected += [candidate, ledger]
            let before = try snapshot(protected)

            let created = try XCTUnwrap(stack.siteBackup(action: "create", site: "site").generations.first)
            let list = try stack.siteBackup(action: "list")
            XCTAssertEqual(Set(list.generations.filter { $0.verification == "unsupported" }.map(\.generation)),
                           Set(unsupported))
            XCTAssertEqual(list.generations.first { $0.generation == created.generation }?.verification, "verified")
            XCTAssertNotNil(list.notice)
            for id in unsupported {
                for action in ["pin", "unpin", "freeze", "unfreeze", "delete", "verify", "check", "export", "import", "restore"] {
                    XCTAssertThrowsError(try stack.siteBackup(action: action, site: action == "restore" ? "site" : nil,
                                                              generation: id, file: action == "export" ? settings.sharedRoot.appending(path: "out") : nil,
                                                              confirmSharedFiles: true)) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("legacy-generation").message, action)
                    }
                    XCTAssertEqual(try snapshot(protected), before, action)
                }
                for action in ["verify", "check", "import"] {
                    XCTAssertThrowsError(try stack.siteBackup(action: action, file: vault.archive(id), confirm: true)) {
                        let expected = id == futureFormat ? backupError("format-version", "3") : backupError("legacy-generation")
                        XCTAssertEqual(($0 as? LocalWebError)?.message, expected.message, action)
                    }
                    XCTAssertEqual(try snapshot(protected), before, action)
                }
                XCTAssertEqual(try vault.record(id).verification, "verified")
            }
            for id in ["issues", "future"] {
                XCTAssertThrowsError(try stack.siteBackup(action: "import", site: id, file: vault.archive(created.generation),
                                                          path: "copy", confirm: true))
                XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: "copy")))
            }
            let imported = try stack.siteBackup(action: "import", site: "copy", file: vault.archive(created.generation), path: "copy", confirm: true)
            XCTAssertEqual(imported.dryRun, false)
            let remaining = try rows(in: settings.sites)
            XCTAssertEqual(remaining.map { $0["id"] as? String }, ["issues", "future", "site", "copy"])
            XCTAssertEqual(remaining[0] as NSDictionary, legacy as NSDictionary)
            XCTAssertEqual(remaining[1] as NSDictionary, unknown as NSDictionary)
            for action in ["pin", "unpin", "freeze", "unfreeze", "verify"] {
                XCTAssertNoThrow(try stack.siteBackup(action: action, generation: created.generation))
            }
            try save("changed", to: siteFolder.appending(path: "index.html"))
            _ = try stack.siteBackup(action: "restore", site: "site", generation: created.generation, confirmSharedFiles: true)
            XCTAssertEqual(try String(contentsOf: siteFolder.appending(path: "index.html"), encoding: .utf8), "example")
            _ = try stack.siteBackup(action: "unfreeze", generation: created.generation)
            _ = try stack.siteBackup(action: "delete", generation: created.generation)

            let localUnknown: [String: Any] = ["future": ["nested": ["local", 42]], "nullable": NSNull()]
            let prefs = stack.layout.config.appending(path: "db-admin.json")
            let oldAccount: [String: Any] = ["username": "_lws_db_admin", "creationID": UUID().uuidString,
                                             "configuredAt": 100, "extension": ["keep": true]]
            var local = try json(Data(contentsOf: stack.layout.settings))
            local.merge(localUnknown) { _, new in new }
            try write(local, to: stack.layout.settings)
            try write(["accounts": ["redmine:issues": oldAccount, "future": ["not": ["a typed marker"]]],
                       "unknownSetting": ["keep": true], "results": []], to: prefs)
            let savedPrefs = try json(Data(contentsOf: prefs))
            try makePHPFixture(settings, version: "8.4")
            try stack.setDatabaseAdminPHP(series: "8.4")
            try stack.setPorts(site: 45192, health: 45193)
            let changedLocal = try json(Data(contentsOf: stack.layout.settings))
            for key in localUnknown.keys { XCTAssertEqual(changedLocal[key] as? NSObject, local[key] as? NSObject) }
            let changedPrefs = try json(Data(contentsOf: prefs))
            XCTAssertEqual(changedPrefs["phpSeries"] as? String, "8.4")
            XCTAssertEqual(changedPrefs["accounts"] as? NSDictionary, savedPrefs["accounts"] as? NSDictionary)
            XCTAssertEqual(changedPrefs["unknownSetting"] as? NSDictionary, savedPrefs["unknownSetting"] as? NSDictionary)
            XCTAssertEqual(try snapshot(protected), before)
        }
    }

    #if DEBUG
    func testVaultFailedReturnReportsRetainedDirectoryOutsideReclaim() throws {
        try fixture { stack, settings in
            var vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            let id = try archive(kind: "static", in: vault)
            let live = vault.generation(id)
            let identity = try FolderIdentity(live)
            let frozen = vault.frozen(try vault.record(id))
            var kept: URL?
            vault.afterGenerationRetirement = { retired in
                kept = retired
                try directory(live, privateAccess: true)
                try writePrivateFile(backupJSON(id), to: frozen)
            }
            var message = ""
            XCTAssertThrowsError(try vault.change(id, action: "delete")) { message = $0.localizedDescription }
            let retained = try XCTUnwrap(kept)
            XCTAssertTrue(message.contains(retained.path))
            XCTAssertTrue(retained.lastPathComponent.hasPrefix(".deleting-"))
            let before = try snapshot([live, retained])
            try vault.cleanReservations()
            XCTAssertEqual(try FolderIdentity(retained), identity)
            XCTAssertEqual(try snapshot([live, retained]), before)
        }
    }

    func testVaultSwapBeforeDeletePreservesReplacementAndProtection() throws {
        try fixture { stack, settings in
            let location = settings.sharedRoot.appending(path: "vault")
            var vault = try BackupVault(stack: stack, settings: settings, location: location, allowShared: true)
            for mode in ["swap", "pin", "freeze", "reservation", "damage"] {
                let id = try archive(kind: "static", in: vault)
                let live = vault.generation(id)
                let original = try FolderIdentity(live)
                let saved = location.appending(path: "saved")
                let receipt = vault.receipt(id)
                let payload = vault.archive(id)
                var row = try vault.record(id)
                let freeze = vault.frozen(row)
                var observed: [String: String]?
                vault.beforeGenerationRetirement = {
                    switch mode {
                    case "swap":
                        // A byte-identical copy also passes the shared reservation check.
                        try fs.moveItem(at: live, to: saved)
                        try fs.copyItem(at: saved, to: live)
                    case "pin":
                        row.pinned = true
                        try writePrivateFile(backupJSON(row), to: receipt)
                    case "freeze":
                        try writePrivateFile(backupJSON(id), to: freeze)
                    case "reservation":
                        try removeIfPresent(live.appending(path: ".reservation"))
                    default:
                        try writePrivateFile(Data("damaged".utf8), to: payload)
                    }
                    observed = try self.snapshot([live])
                }
                XCTAssertThrowsError(try vault.change(id, action: "delete"), mode)
                XCTAssertNotNil(observed)
                XCTAssertEqual(try snapshot([live]), observed, mode)
                XCTAssertEqual(try FolderIdentity(mode == "swap" ? saved : live), original)
                if mode == "freeze" { try removeIfPresent(freeze) }
                XCTAssertFalse(try fs.contentsOfDirectory(atPath: location.path).contains { $0.hasPrefix(".deleting-") })
            }
        }
    }
    #endif

    func testSyncedGenerationSupportsVerifyExportRestoreAndLocalDelete() throws {
        try fixture { stack, settings in
            try stack.createSite(id: "site", kind: .staticSite)
            let page = settings.htdocs.appending(path: "site/index.html")
            try save("original", to: page)
            let location = settings.sharedRoot.appending(path: "vault")
            let id = try XCTUnwrap(stack.siteBackup(action: "create", site: "site", vault: location,
                                                  allowSharedVault: true).generations.first?.generation)
            let vault = try BackupVault(stack: stack, settings: settings, location: location, allowShared: true)
            let live = vault.generation(id)
            let source = settings.sharedRoot.appending(path: "other-mac")
            let mark = live.appending(path: ".reservation")
            // Simulate a publisher on a different volume, then sync its files unchanged.
            var reservation = try json(Data(contentsOf: mark))
            var identity = try XCTUnwrap(reservation["directory"] as? [String: Any])
            identity["volumeUUID"] = UUID().uuidString
            identity["birthSeconds"] = 1
            reservation["directory"] = identity
            let bytes = try JSONSerialization.data(withJSONObject: reservation)
            try writePrivateFile(bytes, to: mark)
            try fs.moveItem(at: live, to: source)
            try fs.copyItem(at: source, to: live)
            XCTAssertNotEqual(try FolderIdentity(source).inode, try FolderIdentity(live).inode)
            let interrupted = location.appending(path: ".capture-" + id.uuidString)
            try fs.copyItem(at: source, to: interrupted)
            let before = try snapshot([interrupted])
            let export = settings.sharedRoot.appending(path: "export.lws")
            XCTAssertEqual(try vault.list().first?.verification, "unverified")
            for action in ["verify", "export", "restore"] {
                if action == "restore" { try save("changed", to: page) }
                _ = try stack.siteBackup(action: action, site: action == "restore" ? "site" : nil, generation: id,
                                         vault: location, allowSharedVault: true, file: action == "export" ? export : nil,
                                         confirmSharedFiles: true)
            }
            XCTAssertEqual(try Data(contentsOf: mark), bytes)
            XCTAssertEqual(try Data(contentsOf: export), try Data(contentsOf: vault.archive(id)))
            XCTAssertEqual(try String(contentsOf: page, encoding: .utf8), "original")
            XCTAssertThrowsError(try vault.change(id, action: "delete"))
            _ = try vault.change(id, action: "unfreeze")
            _ = try vault.change(id, action: "delete")
            XCTAssertTrue(entryIsMissing(live))
            XCTAssertEqual(try snapshot([interrupted]), before)
        }
    }

    func testVaultRejectsMismatchedReceiptsReservationsAndFreezeOwners() throws {
        try fixture { stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            _ = try stack.siteBackup(action: "list")
            let legacy = try archive(kind: "redmine", in: vault)
            let freeze = vault.frozen(try vault.record(legacy))
            try writePrivateFile(backupJSON(legacy), to: freeze)
            let valid = try archive(kind: "static", in: vault, extra: #""redmine":null"#)
            let original = try snapshot([freeze])
            XCTAssertThrowsError(try vault.change(valid, action: "unfreeze"))
            XCTAssertThrowsError(try vault.change(valid, action: "freeze"))
            XCTAssertEqual(try snapshot([freeze]), original)
            for key in ["manifestSHA256", "site", "generation", "creationId", "vault", "directory", "purpose", "invalid"] {
                let id = try archive(kind: "static", in: vault)
                let receipt = ["manifestSHA256", "site", "generation", "creationId"].contains(key)
                let file = receipt ? vault.receipt(id) : vault.generation(id).appending(path: ".reservation")
                var fields = try json(Data(contentsOf: file))
                fields[key] = UUID().uuidString
                if key == "directory" { fields[key] = try json(backupJSON(FolderIdentity(vault.folder))) }
                try writePrivateFile(key == "invalid" ? Data("invalid".utf8) : JSONSerialization.data(withJSONObject: fields), to: file)
                let before = try snapshot([vault.folder])
                for action in ["pin", "unpin", "freeze", "unfreeze", "verify", "export", "restore", "delete"] {
                    let output = settings.sharedRoot.appending(path: "export.lws")
                    XCTAssertThrowsError(try stack.siteBackup(action: action, site: action == "restore" ? "issues" : nil,
                        generation: id, file: action == "export" ? output : nil, confirmSharedFiles: true)) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("invalid").message, key + action)
                    }
                    XCTAssertTrue(entryIsMissing(output))
                    XCTAssertEqual(try snapshot([vault.folder]), before, key + action)
                }
            }
        }
    }

    func testListReclaimsOnlyIdentifiedWork() throws {
        try fixture { stack, settings in
            let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
            var keep: [URL] = []
            var remove: [URL] = []
            func duplicate(_ file: URL) throws {
                let bytes = try Data(contentsOf: file)
                try writePrivateFile(bytes.dropLast() + Data(#","purp\u006fse":"future"}"#.utf8), to: file)
            }
            for mode in ["normal", "unknown", "missing", "duplicate", "redmine", "header", "ambiguous"] {
                let id = try archive(kind: mode == "redmine" ? "redmine" : (mode == "header" ? nil : "static"),
                                     in: vault, extra: mode == "ambiguous" ? #""kind":"redmine""# : nil)
                let work = vault.folder.appending(path: ".capture-" + id.uuidString)
                try fs.moveItem(at: vault.generation(id), to: work)
                let mark = work.appending(path: ".reservation")
                if ["unknown", "missing"].contains(mode) {
                    let reservation = try BackupVault.Reservation(vault: vault.marker, directory: FolderIdentity(work),
                                                                  purpose: mode == "missing" ? nil : "future")
                    try writePrivateFile(backupJSON(reservation), to: mark)
                }
                if mode == "duplicate" { try duplicate(mark) }
                if mode == "normal" { remove.append(work) } else { keep.append(work) }
            }
            remove.append(try stack.backupWork())
            let work = try stack.backupWork()
            try duplicate(work.appending(path: ".full-work"))
            keep.append(work)
            for (i, mode) in ["normal", "ledger", "proof", "both", "payload"].enumerated() {
                let path = stack.layout.staging.appending(path: "lwABCDE" + String(i))
                try directory(path, privateAccess: true)
                let mark = try BackupVerifierReservation(path: path, directory: FolderIdentity(path), purpose: "site-verifier")
                let ledger = stack.layout.state.appending(path: ".full-verifier-" + UUID().uuidString)
                let proof = path.appending(path: ".full-verifier")
                for file in [ledger, proof] { try writePrivateFile(backupJSON(mark), to: file) }
                if ["ledger", "both"].contains(mode) { try duplicate(ledger) }
                if ["proof", "both"].contains(mode) { try duplicate(proof) }
                if mode == "payload" { try save("unknown", to: path.appending(path: "generation.lws")) }
                if mode == "normal" { remove += [ledger, path] } else { keep += [ledger, path] }
            }
            let before = try snapshot(keep)
            _ = try stack.siteBackup(action: "list")
            XCTAssertEqual(try snapshot(keep), before)
            for path in remove { XCTAssertTrue(entryIsMissing(path), path.lastPathComponent) }
        }
    }

    func testAmbiguousAdminWebAndUnidentifiedResidueStayUntouched() throws {
        try fixture { stack, settings in
            let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
            let config = DatabaseAdminConfiguration(files: files)
            try directory(files.root, privateAccess: true)
            try directory(files.run, privateAccess: true)
            let instance = files.run.appending(path: "instance.json")
            let normal = DatabaseAdminTarget(id: "stack", creationID: nil, sharedRoot: settings.sharedRoot,
                                             socket: stack.layout.socket("mariadb"), schemas: [], dataIdentity: nil)
            let old = DatabaseAdminTarget(id: "redmine:issues", creationID: UUID(), sharedRoot: settings.sharedRoot,
                                          socket: stack.home.appending(path: "redmine/issues/run/db.sock"), schemas: [], dataIdentity: nil)
            func text<T: Encodable>(_ value: T) throws -> String { String(decoding: try backupJSON(value), as: UTF8.self) }
            func install(_ target: String) throws {
                let data = """
                {"settings":\(try text(settings)),"target":\(target),"series":"8.3","phpVersion":"8.3.0","version":"5.2.3",
                "port":40000,"executable":"file:///fixture/php-fpm","distribution":"file:///fixture/www"}
                """
                try writePrivateFile(Data(data.utf8), to: instance)
            }
            func held(legacy: Bool = false) throws {
                let expected = StoredMessage(legacy ? "dbAdmin.legacy-web" : "dbAdmin.usage-unverified")
                let before = try snapshot([files.root])
                XCTAssertNotNil(stack.legacyDatabaseAdminNotice())
                XCTAssertThrowsError(try stack.stopDatabaseAdmin()) {
                    XCTAssertEqual(($0 as? LocalWebError)?.message, expected)
                }
                XCTAssertThrowsError(try stack.openDatabaseAdmin()) {
                    XCTAssertEqual(($0 as? LocalWebError)?.message, expected)
                }
                XCTAssertEqual(try snapshot([files.root]), before)
            }
            let target = try text(normal)
            try install(target)
            XCTAssertNil(stack.legacyDatabaseAdminNotice())
            try install(text(old))
            try held(legacy: true)
            XCTAssertFalse(try stack.databaseAdminWebUses("stack"))
            for value in ["{}", target + #","t\u0061rget":"# + (try text(old)),
                          String(target.dropLast()) + #","i\u0064":"redmine:issues"}"#,
                          String(target.dropLast()) + #","socket":"file:///legacy/db.sock"}"#,
                          String(target.dropLast()) + #","creationID":null,"creationID":null}"#] {
                try install(value)
                try held()
                XCTAssertThrowsError(try stack.databaseAdminWebUses("stack"))
            }
            try removeIfPresent(instance)
            try directory(config.documentRoot, privateAccess: true)
            let file = config.documentRoot.appending(path: "config.inc.php")
            let known = config.phpMyAdmin(target: normal, secret: randomSecret())
            for value in ["legacy", config.phpMyAdmin(target: old, secret: randomSecret()), known + "\n// modified"] {
                try writePrivateFile(Data(value.utf8), to: file)
                try held()
            }
            try install(target)
            try held()
            try removeIfPresent(instance)
            try writePrivateFile(Data(known.utf8), to: file)
            XCTAssertNil(stack.legacyDatabaseAdminNotice())
            try stack.stopDatabaseAdmin()
            XCTAssertTrue(entryIsMissing(file))
            try directory(config.sessions, privateAccess: true)
            try held()
        }
    }

    #if DEBUG
    func testAdminPartialStartRetriesAndModifiedConfigurationBlocksDatabaseChanges() throws {
        guard let brew = Discovery.brewPrefix(), let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path),
              DatabaseAdminDistribution(prefix: brew).requirements != nil else { throw XCTSkip("Requires phpMyAdmin and Homebrew services") }
        try fixture(brew: brew) { stack, _ in
            let config = DatabaseAdminConfiguration(files: Layout(root: stack.layout.run.appending(path: "db-admin")))
            defer {
                try? stack.stopDatabaseAdmin()
                _ = try? stack.stop()
            }
            try stack.createSite(id: "demo", kind: .php, php: php, database: true)
            try stack.start(site: "demo")
            let generation = try XCTUnwrap(stack.siteBackup(action: "create", site: "demo").generations.first?.generation)
            try stack.setDatabaseAdminPassword(password: randomSecret())
            var failed = stack
            failed.adminWebDirectoriesCreated = {
                XCTAssertFalse(entryIsMissing(config.sessions))
                XCTAssertFalse(entryIsMissing(config.temporary))
                throw LocalWebError("fixture partial start")
            }
            XCTAssertThrowsError(try failed.openDatabaseAdmin()) {
                XCTAssertTrue($0.localizedDescription.contains("fixture partial start"))
            }
            XCTAssertTrue(entryIsMissing(config.sessions))
            XCTAssertTrue(entryIsMissing(config.temporary))
            try stack.stopDatabaseAdmin()
            _ = try stack.openDatabaseAdmin()
            XCTAssertTrue(try stack.databaseAdminWebUses("stack"))
            XCTAssertNil(try stack.databaseHold())
            let process = try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
            let file = config.documentRoot.appending(path: "config.inc.php")
            let original = try Data(contentsOf: file)
            do {
                defer { try? writePrivateFile(original, to: file, privateParent: false) }
                try writePrivateFile(original + Data("\n// modified".utf8), to: file, privateParent: false)
                let reason = coreText("dbAdmin.usage-unverified")
                XCTAssertEqual(stack.legacyDatabaseAdminNotice(), reason)
                XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").stopBlock, reason)
                XCTAssertThrowsError(try stack.stopDatabaseService(target: "stack")) { XCTAssertEqual($0.localizedDescription, reason) }
                XCTAssertThrowsError(try stack.restore(site: "demo", generation: "unused")) { XCTAssertEqual($0.localizedDescription, reason) }
                XCTAssertThrowsError(try stack.siteBackup(action: "restore", site: "demo", generation: generation,
                                                         confirmSharedFiles: true)) { XCTAssertEqual($0.localizedDescription, reason) }
                XCTAssertThrowsError(try stack.shutDown(saveChanges: false)) { XCTAssertTrue($0.localizedDescription.contains(reason)) }
                XCTAssertEqual(owned(readRecord("mariadb", stack.layout)), process)
                XCTAssertTrue(entryIsMissing(try stack.backupJournal("demo")))
            }
            try stack.stopDatabaseAdmin()
            XCTAssertFalse(try stack.databaseAdminWebUses("stack"))
        }
    }
    #endif

    func testNormalDatabaseLifecycleAndQuitLeaveLegacyRuntimeUntouched() throws {
        guard let brew = Discovery.brewPrefix(), let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path) else {
            throw XCTSkip("Homebrew Apache, MariaDB and PHP are required")
        }
        try fixture(brew: brew) { original, settings in
            var stack = original
            #if DEBUG
            stack.adminWebProcessCheck = { _ in
                XCTFail("A legacy DB administration process must never be inspected for shutdown")
                return .unknown
            }
            #endif
            defer {
                _ = try? stack.stop()
                XCTAssertTrue(["mariadb", "apache", stack.snapshotDatabaseService].allSatisfy { owned(readRecord($0, stack.layout)) == nil })
            }
            try write([LegacyDataFixture.registration("issues", kind: "redmine")], to: settings.sites)
            let evidence = try legacyFiles(stack, settings)
            let before = try snapshot(evidence)
            XCTAssertNotNil(stack.legacyDatabaseAdminNotice())
            XCTAssertThrowsError(try stack.openDatabaseAdmin()) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("dbAdmin.legacy-web"))
            }
            XCTAssertThrowsError(try stack.stopDatabaseAdmin())
            XCTAssertFalse((39200...39999).contains(try stack.databaseAdminPort(saved: 39215, settings: settings)))
            try stack.createSite(id: "demo", kind: .php, php: php, database: true)
            try stack.start(site: "demo")
            XCTAssertFalse(try stack.databaseAdminWebUses("stack"))
            XCTAssertNotNil(try stack.stop())
            try stack.start(site: "demo")
            _ = try stack.save(site: "demo")
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let saved = try XCTUnwrap(store.state().generation)
            XCTAssertEqual(try snapshot(evidence), before)
            try directory(settings.dumps.appending(path: ".redmine/demo"), privateAccess: true)
            let beforeRestore = try snapshot(evidence)
            try stack.restore(site: "demo", generation: saved)
            _ = try stack.retentionOverview()
            try stack.prune(site: "demo")
            try stack.deleteSite(id: "demo")
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
            let shutdown = try stack.shutDown(saveChanges: true)
            XCTAssertTrue(shutdown.messages.contains(coreText("dbAdmin.legacy-web")))
            XCTAssertEqual(try snapshot(evidence), beforeRestore)

            let instance = stack.layout.run.appending(path: "db-admin/run/instance.json")
            try writePrivateFile(Data("{\"target\":{\"future\":true}}".utf8), to: instance)
            let unidentified = try snapshot(evidence)
            _ = try stack.stop()
            _ = try stack.shutDown(saveChanges: false)
            XCTAssertThrowsError(try stack.openDatabaseAdmin())
            XCTAssertEqual(try snapshot(evidence), unidentified)
        }
    }

    func testUnsupportedCLIUsesOrdinaryUsageErrors() throws {
        try fixture { stack, _ in
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localweb")
            let home = stack.home.appending(path: "never-opened")
            for kind in ["redmine", "unknown"] {
                for (args, key, values) in [([kind, "anything"], "cli.unknown-command", [kind]),
                                           (["site", "create", "--id", "issues", "--kind", kind], "cli.kind-values", [])] {
                    let result = command(cli, ["--home", home.path] + args)
                    XCTAssertEqual(result.code, 2)
                    // The executable follows macOS preferences, while XCTest defaults to Japanese.
                    let messages = ["ja", "en"].map { language in
                        Localization.$languageOverride.withValue(language) {
                            Localization.text(key, arguments: values)
                        }
                    }
                    XCTAssertTrue(messages.contains { result.text.contains($0) })
                    XCTAssertTrue(entryIsMissing(home))
                }
            }
        }
    }

    private func fixture(brew: URL? = nil, _ body: (LocalStack, Settings) throws -> Void) throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "l"))
        let ports = (UInt16(46000)...UInt16(46400)).lazy.filter { (try? Endpoint.tcp($0).checkUnused()) != nil }
        let sitePort = try XCTUnwrap(ports.first)
        let healthPort = try XCTUnwrap(ports.dropFirst().first)
        let settings = Settings(sharedRoot: root.appending(path: "s"), brewPrefix: brew ?? root.appending(path: "b"),
                                sitePort: sitePort, healthPort: healthPort)
        for folder in [stack.layout.root, stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data,
                       stack.layout.state, stack.layout.staging, stack.layout.backups, settings.htdocs, settings.dumps] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        try write([], to: settings.sites)
        try SharedConfiguration.initialize(in: settings)
        try body(stack, settings)
    }

    private func makePHPFixture(_ settings: Settings, version: String) throws {
        let opt = settings.formula("php@" + version)
        for (name, output) in [("bin/php", version + ".99"), ("sbin/php-fpm", "PHP " + version + ".99 (fpm-fcgi)")] {
            let file = opt.appending(path: name)
            try directory(file.deletingLastPathComponent())
            try save("#!/bin/sh\nprintf '%s' '\(output)'\n", to: file)
            XCTAssertEqual(chmod(file.path, 0o700), 0)
        }
    }

    private func json(_ bytes: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func rows(in file: URL) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
    }

    private func write(_ object: Any, to file: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: file, options: .atomic)
    }

    private func snapshot(_ urls: [URL]) throws -> [String: String] {
        var result: [String: String] = [:]
        func visit(_ path: URL, relative: String) throws {
            var info = stat()
            guard lstat(path.path, &info) == 0 else { throw POSIXError(.ENOENT) }
            var value = "\(info.st_mode):\(info.st_uid):\(info.st_gid):\(info.st_ino):\(info.st_nlink):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                for name in try fs.contentsOfDirectory(atPath: path.path) {
                    try visit(path.appending(path: name), relative: relative + "/" + name)
                }
            case S_IFREG: value += ":" + (try fileDigest(path).sha256)
            case S_IFLNK: value += ":" + (try fs.destinationOfSymbolicLink(atPath: path.path))
            default: break
            }
            result[relative] = value
        }
        for (index, url) in urls.enumerated() { try visit(url, relative: String(index) + "/" + url.lastPathComponent) }
        return result
    }

    private func legacyFiles(_ stack: LocalStack, _ settings: Settings) throws -> [URL] {
        let uuid = UUID().uuidString
        let recordPaths = [
            "redmine/issues/mariadb/ibdata1", "redmine/issues/attachments/image", "redmine/issues/config/httpd.conf",
            "redmine/issues/app/config.ru", "redmine/issues/secrets/marker", "redmine/issues/run/lan.json",
            "redmine/issues/run/supervisor.json", "redmine/issues/run/db.sock", "redmine/issues/state/install.json", "redmine/issues/state/generations/pending/\(uuid).json",
            "backups/redmine/restore-\(uuid)/workspace/state/install.json", "redmine-unregistration/issues.json",
            "redmine-import/issues/import.json", "redmine/issues/run/db-admin-hold.json"
        ].map { stack.home.appending(path: $0) } + [
            settings.dumps.appending(path: ".redmine/issues/\(uuid).redmine.tar.gz"),
            settings.dumps.appending(path: ".redmine/issues/\(uuid).json")
        ]
        for (index, path) in recordPaths.enumerated() {
            try directory(path.deletingLastPathComponent(), privateAccess: true)
            try save("legacy fixture \(index)", to: path)
        }
        let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
        try directory(files.run, privateAccess: true)
        let instance = files.run.appending(path: "instance.json")
        let process = ProcessIdentity(pid: Int32.max, start: 10, executable: "/legacy/bin/httpd")
        let target = DatabaseAdminTarget(id: "redmine:issues", creationID: UUID(), sharedRoot: settings.sharedRoot,
                                        socket: stack.home.appending(path: "redmine/issues/run/db.sock"),
                                        schemas: ["lw_issues"], dataIdentity: nil)
        try write([
            "settings": try json(JSONEncoder().encode(settings)), "target": try json(JSONEncoder().encode(target)),
            "series": "8.3", "phpVersion": "8.3.0", "version": "5.2.3", "port": 39202,
            "executable": "file:///legacy/bin/php-fpm", "distribution": "file:///legacy/phpmyadmin",
            "webProcesses": ["apache": try json(JSONEncoder().encode(process))]
        ], to: instance)
        try encode(ServiceRecord(process: process), to: files.record("apache"))
        try save(String(process.pid), to: files.pid("apache"))
        return ["redmine", "redmine-import", "redmine-unregistration", "backups/redmine"].map { stack.home.appending(path: $0) }
            + [settings.dumps.appending(path: ".redmine"), files.root]
    }

    private func archive(kind: String?, formatVersion: Int = 1, in vault: BackupVault, extra: String? = nil) throws -> UUID {
        let id = UUID()
        let source = vault.folder.deletingLastPathComponent().appending(path: "source-" + id.uuidString)
        try directory(source, privateAccess: true)
        defer { try? removeIfPresent(source) }
        let manifest = SiteBackupManifest(formatVersion: 1, generation: id, createdAt: "2026-12-01", appVersion: "1.1.0",
            siteID: "issues", creationId: nil, name: "Issues", kind: .staticSite, originalURL: "http://localhost/issues/",
            path: "issues", php: nil, hasDatabase: false, database: nil, members: try SiteBackupArchive.inventory(source),
            exclusions: [:], acquisition: "site-quiesced", checks: ["sha256"], secretTypes: ["site-files"], purpose: "manual")
        _ = try vault.publish(manifest, source: source, sql: nil)
        _ = try vault.read(id)
        var text = String(decoding: try backupJSON(manifest), as: UTF8.self)
        if let kind {
            text = text.replacingOccurrences(of: #""kind":"static""#, with: "\"kind\":\"\(kind)\"")
                .replacingOccurrences(of: #""formatVersion":1"#, with: "\"formatVersion\":\(formatVersion)")
            if let extra { text = String(text.dropLast()) + "," + extra + "}" }
        } else { text = #"{"formatVersion":1,"kind":"static"}"# }
        let data = Data(text.utf8)
        var size = UInt64(data.count).bigEndian
        let bytes = SiteBackupArchive.signature + withUnsafeBytes(of: &size) { Data($0) }
            + data + Data(SHA256.hash(data: data))
        try writePrivateFile(bytes, to: vault.archive(id))
        let row = SiteBackupRecord(generation: id, site: "issues", creationId: nil, createdAt: "2026-12-01", purpose: "manual",
                                   manifestSHA256: SiteBackupArchive.digest(data), verification: "verified", pinned: false)
        try writePrivateFile(backupJSON(row), to: vault.receipt(id))
        return id
    }
}
