import os
from pathlib import Path
import subprocess
import unittest


class ReleaseSymbolsTests(unittest.TestCase):
    def test_registry_and_deletion_test_hooks_are_absent(self):
        root = os.environ.get("LOCALWEB_BUILD_ROOT")
        if not root:
            self.skipTest("Set LOCALWEB_BUILD_ROOT to the completed Release build")
        scratch = Path(root) / "swiftpm"
        for product in ("localweb", "LocalWebStack"):
            with self.subTest(product=product):
                binary = scratch / "out" / "Products" / "Release" / product
                if not binary.is_file():
                    binary = scratch / "release" / product
                self.assertTrue(binary.is_file(), str(binary))
                symbols = subprocess.check_output(["nm", str(binary)])
                names = subprocess.check_output(["swift", "demangle"], input=symbols)
                for hook in (b"beforeWrite", b"beforeSwap", b"beforeRollback", b"beforeRollbackWrite", b"deletionCheckpoint", b"DeletionInterruption",
                             b"importMAMPSiteForTesting", b"adminWebProcessCheck", b"beforeGenerationRetirement",
                             b"afterGenerationRetirement", b"adminWebDirectoriesCreated"):
                    self.assertFalse(hook in names, hook.decode())
