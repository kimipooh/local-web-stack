from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


class DatabaseAccessTests(unittest.TestCase):
    def test_local_client_and_server_entry_points(self):
        # Inventory low-level access across all Swift targets. Any new caller must
        # be checked here, even when it is introduced outside LocalWebCore.
        calls = set()
        binaries = set()
        for source in (ROOT / "Sources").rglob("*.swift"):
            method = None
            for line in source.read_text().splitlines():
                declaration = re.match(r"    (?:private |public |static )*func (\w+)", line)
                if declaration:
                    method = declaration[1]
                for binary in re.findall(r'bin/(mariadb(?:d|-dump|-install-db)?|wp)"', line):
                    binaries.add((source.name, binary))
                if re.search(r"\.client\b|bin/mariadb-dump|spawn\(.*bin/mariadbd", line):
                    calls.add((source.name, method))
                    if ".client" in line and method not in ("verifiedDatadir", "freezeManagedWritesForShutdown"):
                        self.assertIn("checkedClient(settings.client", line)
        self.assertEqual(calls, {
            ("DatabaseAdmin.swift", "freezeManagedWritesForShutdown"),
            ("Database.swift", "verifiedDatadir"), ("Database.swift", "connect"),
            ("Database.swift", "dump"), ("Database.swift", "replace"),
            ("Database.swift", "deleteWithRecovery"), ("LocalStack.swift", "startDatabase"),
        })

        self.assertEqual(binaries, {
            ("Model.swift", "mariadb"), ("Database.swift", "mariadb-dump"),
            ("Database.swift", "mariadb-install-db"), ("LocalStack.swift", "mariadbd"),
            ("DatabaseAdminService.swift", "mariadbd"), ("SoftwareCheck.swift", "mariadbd"), ("WordPressInstaller.swift", "wp"),
        })

        core = ROOT / "Sources/LocalWebCore"
        database = (core / "Database.swift").read_text()
        self.assertEqual(database.count("command(settings.client,"), 1)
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
