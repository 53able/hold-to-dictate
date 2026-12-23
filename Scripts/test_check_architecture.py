"""Self-test for Scripts/check_architecture.py.

Builds temp trees from Scripts/tests/check-architecture-fixture/ and asserts the checker
accepts/rejects them. Real-tree assertions run only once Sources/DictationCore/Domain exists
and the real allowlist has at least one entry.
"""
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
FIXTURE = HERE / "tests" / "check-architecture-fixture"
CHECKER = HERE / "check_architecture.py"
EMPTY_AL = FIXTURE / "allowlists" / "empty.txt"
REAL_ROOT = REPO / "Sources" / "DictationCore"
REAL_ALLOWLIST = HERE / "architecture-allowlist.txt"


def is_entry(line):
    s = line.strip()
    return bool(s) and not s.startswith("#")


def run_checker(root, allowlist):
    p = subprocess.run([sys.executable, "-I", str(CHECKER), "--root", str(root), "--allowlist", str(allowlist)],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return p.returncode, p.stdout


class CheckerTestCase(unittest.TestCase):
    def setUp(self):
        self.work = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.work)

    def tree(self, name):
        dest = self.work / name
        shutil.copytree(FIXTURE / name, dest)
        return dest

    def assertPasses(self, root, allowlist):
        status, out = run_checker(root, allowlist)
        self.assertEqual(status, 0, "expected exit 0\n" + out)

    def assertFails(self, root, allowlist, present=(), absent=()):
        status, out = run_checker(root, allowlist)
        self.assertNotEqual(status, 0, "expected non-zero exit\n" + out)
        for p in present:
            self.assertIn(p, out)
        for p in absent:
            self.assertNotIn(p, out)


class FixtureTests(CheckerTestCase):
    def test_1_domain_symbols(self):
        """Domain referencing LocalCleaner/UserDefaults/NSMenuItem fails"""
        self.assertFails(self.tree("domain-violation"), EMPTY_AL, [
            "Domain/Bad.swift:3:LocalCleaner", "Domain/Bad.swift:4:UserDefaults", "Domain/Bad.swift:5:NSMenuItem"])

    def test_2_application_symbol(self):
        """Application calling WhisperKitTranscriber.isSilent fails"""
        self.assertFails(self.tree("application-violation"), EMPTY_AL, ["Application/Bad.swift:4:WhisperKitTranscriber"])

    def test_3_clean(self):
        """MetricsSink / NSLock / NSError / NSRange / DictationMetric pass"""
        self.assertPasses(self.tree("clean"), EMPTY_AL)

    def test_4a_strings_and_comments(self):
        """'//' and symbols inside string literals and comments are not reported"""
        self.assertPasses(self.tree("strings-ok"), EMPTY_AL)

    def test_4b_code_after_string(self):
        """code after a string containing '//' is still parsed"""
        self.assertFails(self.tree("strings-tail"), EMPTY_AL, [
            "Domain/Tail.swift:2:Recorder", "Domain/Tail.swift:3:PasteInserter",
            "Domain/Tail.swift:4:Metrics", "Domain/Tail.swift:6:HotkeyMonitor",
        ], absent=["WhisperKitTranscriber"])

    def test_5a_missing_domain(self):
        """missing Domain/ fails"""
        d = self.tree("clean")
        shutil.rmtree(d / "Domain")
        self.assertFails(d, EMPTY_AL, ["required directory missing"])

    def test_5b_missing_application(self):
        """missing Application/ fails"""
        d = self.tree("clean")
        shutil.rmtree(d / "Application")
        self.assertFails(d, EMPTY_AL, ["required directory missing"])

    def test_5c_forbidden_imports(self):
        """forbidden framework imports fail (incl. @preconcurrency, #if canImport)"""
        self.assertFails(self.tree("imports"), EMPTY_AL, [
            "Domain/Imports.swift:2:AppKit", "Domain/Imports.swift:3:WhisperKit",
            "Domain/Imports.swift:5:AVFoundation", "Domain/Imports.swift:7:CoreGraphics",
        ], absent=["Imports.swift:1:"])

    def test_6a_violation_without_entry(self):
        """violation without allowlist entry fails"""
        self.assertFails(self.tree("allowlisted"), EMPTY_AL, ["Domain/Legacy.swift:2:LocalCleaner"])

    def test_6b_stale_entry(self):
        """stale allowlist entry fails"""
        self.assertFails(self.tree("allowlisted"), FIXTURE / "allowlists" / "stale.txt", ["stale allowlist entry"])

    def test_7_count_exceeded(self):
        """occurrences above allowlisted count fail"""
        self.assertFails(self.tree("allowlisted"), FIXTURE / "allowlists" / "too-low.txt", ["exceed allowlisted count"])

    def test_8_matching_entry(self):
        """violation with matching allowlist entry passes"""
        self.assertPasses(self.tree("allowlisted"), FIXTURE / "allowlists" / "ok.txt")


def real_tree_enabled():
    return ((REAL_ROOT / "Domain").is_dir() and (REAL_ROOT / "Application").is_dir()
            and REAL_ALLOWLIST.is_file()
            and any(is_entry(l) for l in REAL_ALLOWLIST.read_text(encoding="utf-8").splitlines()))


@unittest.skipUnless(real_tree_enabled(),
                     "need Sources/DictationCore/{Domain,Application} and a non-empty Scripts/architecture-allowlist.txt")
class RealTreeTests(CheckerTestCase):
    def setUp(self):
        super().setUp()
        self.lines = REAL_ALLOWLIST.read_text(encoding="utf-8").splitlines()

    def write(self, name, lines):
        path = self.work / name
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return path

    def test_committed_allowlist(self):
        """committed allowlist passes on the real tree"""
        self.assertPasses(REAL_ROOT, REAL_ALLOWLIST)

    def test_drop_one_entry(self):
        """dropping one allowlist entry fails (checker catches real violations)"""
        first = next(i for i, l in enumerate(self.lines) if is_entry(l))
        path = self.write("real-minus-one.txt", self.lines[:first] + self.lines[first + 1:])
        self.assertFails(REAL_ROOT, path, ["forbidden (not in allowlist)"])

    def test_stale_entry(self):
        """stale allowlist entry fails"""
        path = self.write("real-plus-stale.txt", self.lines + ["", "Domain/NoSuchFile.swift:LocalCleaner:1:test"])
        self.assertFails(REAL_ROOT, path, ["stale allowlist entry"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
