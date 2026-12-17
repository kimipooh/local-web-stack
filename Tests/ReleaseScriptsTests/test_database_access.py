from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


class DatabaseAccessTests(unittest.TestCase):
    def test_local_client_and_server_entry_points(self):
        # Inventory low-level access across all Swift targets. Any new caller must
        # be checked here, even when it is introduced outside LocalWebCore.
        # These exact lines only collect paths for executable/identity checks.
        # Never exempt the containing method or any other reference in it.
        expected_checks = {
            ("RecreationResolution.swift", "preflight",
             'let tools = [settings.httpd, settings.client, settings.maria.appending(path: "bin/mariadbd"),'),
            ("RecreationResolution.swift", "preflight",
             'settings.maria.appending(path: "bin/mariadb-dump"), URL(fileURLWithPath: "/usr/bin/gzip")]'),
            ("RecreationReview.swift", "reviewRecreationLocked",
             '[settings.httpd, settings.client, settings.maria.appending(path: "bin/mariadb-dump")].allSatisfy({'),
        }
        checks = set()
        calls = set()
        binaries = set()
        for source in (ROOT / "Sources").rglob("*.swift"):
            method = None
            for line in source.read_text().splitlines():
                declaration = re.match(r"    (?:private |public |package |static )*func (\w+)", line)
                if declaration:
                    method = declaration[1]
                reference = (source.name, method, line.strip())
                if reference in expected_checks:
                    self.assertNotIn(reference, checks)
                    checks.add(reference)
                    continue
                for binary in re.findall(r'bin/(mariadb(?:d|-dump|-install-db)?|wp)"', line):
                    binaries.add((source.name, binary))
                if re.search(r"\.client\b|bin/mariadb-dump|spawn\(.*bin/mariadbd", line):
                    calls.add((source.name, method))
                    if ".client" in line:
                        if method in ("verifiedDatadir", "observedPing"):
                            self.assertIn("command(settings.client,", line)
                        elif method == "freezeManagedWritesForShutdown":
                            self.assertEqual(line.strip(), "client.executableURL = context.settings.client")
                        else:
                            self.assertIn("checkedClient(settings.client", line)
        self.assertEqual(checks, expected_checks)
        self.assertEqual(calls, {
            ("DatabaseAdmin.swift", "freezeManagedWritesForShutdown"),
            ("Database.swift", "verifiedDatadir"), ("Database.swift", "connect"),
            ("Database.swift", "dump"), ("Database.swift", "loadSQL"),
            ("Database.swift", "observedPing"),
            ("Database.swift", "deleteWithRecovery"), ("LocalStack.swift", "startDatabase"),
        })

        self.assertEqual(binaries, {
            ("Model.swift", "mariadb"), ("Database.swift", "mariadb-dump"),
            ("Database.swift", "mariadb-install-db"), ("LocalStack.swift", "mariadbd"),
            ("DatabaseAdminService.swift", "mariadbd"), ("SoftwareCheck.swift", "mariadbd"), ("WordPressInstaller.swift", "wp"),
        })

        core = ROOT / "Sources/LocalWebCore"
        database = (core / "Database.swift").read_text()
        self.assertEqual(database.count("command(settings.client,"), 2)
        probe = database.split("    func observedPing(", 1)[1].split("\n    func ", 1)[0]
        self.assertRegex(probe, r"(?s)try verifiedDatadir\(\).*?command\(settings\.client, arguments \+ \[")
        self.assertIn('"--execute=SELECT 1;"', probe)
        self.assertIn("inputPipe: pipe", probe)
        self.assertIn("try loadSQL(schema: schema", database)
        self.assertIn('input: "SELECT @@datadir;"', database)
        self.assertRegex(database, r"try verifiedDatadir\(\)\s+return command\(executable,")
        self.assertIn("try checkedClient(utility,", database)
        self.assertRegex((core / "LocalStack.swift").read_text(),
                         r"(?s)func startDatabase\(.*?verifiedDatadir\(allowStopped: true\).*?try spawn\(")
        freeze = (core / "DatabaseAdmin.swift").read_text().split("    func freezeManagedWritesForShutdown(", 1)[1]
        freeze = freeze.split("\n    func ", 1)[0]
        self.assertRegex(freeze, r"(?s)try context\.requireRunning\(\).*?withDatabaseSocketPin\(context\.target\.socket, process: generation\).*?client\.executableURL = context\.settings\.client")
        for option in ('"--no-defaults"', '"--protocol=socket"', '"--socket=\\(pin.path)"', '"--skip-reconnect"'):
            self.assertIn(option, freeze)
        self.assertIn("MariaDBReadLock(client: client", freeze)
        admin_context = (core / "DatabaseAdmin.swift").read_text().split("    private func databaseAdminContext(", 1)[1]
        self.assertRegex(admin_context, r'(?s)observeDatabase\(files: layout, settings: settings, socket: layout\.socket\("mariadb"\).*?try pinned\.verifiedDatadir\(\)')
        wordpress = (core / "WordPressInstaller.swift").read_text().split("    func run(", 1)[1]
        self.assertLess(wordpress.index("verifiedDatadir("), wordpress.index("return command(php,"))
