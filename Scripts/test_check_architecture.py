"""Exercise the architecture checker CLI on small, isolated Swift source trees."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


CHECKER = Path(__file__).resolve().with_name("check_architecture.py")


class ArchitectureCheckerTests(unittest.TestCase):
    def setUp(self):
        workspace = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.root = workspace / "Core"
        (self.root / "Domain").mkdir(parents=True)
        (self.root / "Application").mkdir()
        self.allowlist = workspace / "allowlist.txt"
        self.allowlist.write_text("", encoding="utf-8")

    def write_source(self, path, source):
        (self.root / path).write_text(source, encoding="utf-8")

    def assert_check(self, status, *diagnostics):
        result = subprocess.run(
            [sys.executable, "-I", str(CHECKER), "--root", str(self.root),
             "--allowlist", str(self.allowlist)],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, status, output)
        for diagnostic in diagnostics:
            self.assertIn(diagnostic, output)

    def test_accepts_foundation_and_ignores_dependencies_named_in_prose(self):
        self.write_source("Domain/Model.swift", """import Foundation
// import AppKit
let message = "Recorder and UserDefaults" // NSApplication
""")
        self.write_source("Application/Ports.swift", "protocol TranscriptionPort {}\n")

        self.assert_check(0, "Architecture check passed (0 allowlisted occurrence(s)).")

    def test_rejects_framework_import_and_adapter_reference_in_both_layers(self):
        self.write_source("Domain/Model.swift", "@preconcurrency import AppKit\n")
        self.write_source(
            "Application/UseCase.swift",
            'let url = "https://example.test"; let recorder = Recorder()\n',
        )

        self.assert_check(
            1,
            "Domain/Model.swift:1:AppKit: forbidden (not in allowlist)",
            "Application/UseCase.swift:1:Recorder: forbidden (not in allowlist)",
        )

    def test_missing_layer_is_a_configuration_error(self):
        (self.root / "Application").rmdir()

        self.assert_check(2, f"required directory missing: {self.root / 'Application'}")

    def test_rejects_occurrences_above_the_allowlist_limit(self):
        path = "Domain/Legacy.swift"
        self.allowlist.write_text(f"{path}:UserDefaults:1:legacy settings\n", encoding="utf-8")
        self.write_source(path, "let settings = UserDefaults.standard\n")

        self.assert_check(0, "Architecture check passed (1 allowlisted occurrence(s)).")

        self.write_source(path, "let settings = UserDefaults.standard\nlet other = UserDefaults.standard\n")

        self.assert_check(1, "Domain/Legacy.swift:2:UserDefaults: 2 occurrence(s) exceed allowlisted count 1")

    def test_removed_dependency_makes_the_allowlist_entry_stale(self):
        path = "Domain/Legacy.swift"
        self.allowlist.write_text(f"{path}:UserDefaults:1:legacy settings\n", encoding="utf-8")
        self.write_source(path, "let settings = Settings()\n")

        self.assert_check(1, "stale allowlist entry Domain/Legacy.swift:UserDefaults:1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
