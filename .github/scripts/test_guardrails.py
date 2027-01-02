"""Exercise the same staged snapshot a developer commits, including partial staging."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CATALOG = Path("App/Resources/Localizable.xcstrings")
SOURCE = Path("Packages/Demo/Sources/Demo.swift")


class GuardrailsTests(unittest.TestCase):
    def run_command(self, *args, success=True):
        result = subprocess.run(args, cwd=self.repo, env=self.env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def write(self, path, text):
        path = self.repo / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.run_command("git", "init", "-q")
        for path in (".githooks/pre-commit", ".github/scripts/check_guardrails.py"):
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, self.repo / path)
        self.write(".github/scripts/l10n_suites.txt", "LayoutTests\n")
        self.write("App/Tests/LayoutTests.swift", "final class LayoutTests: XCTestCase {}")
        self.write("App/Resources/Info.plist", plistlib.dumps({}).decode())
        self.write("App/Resources/InfoPlist.xcstrings", '{"strings": {}}')
        self.write(SOURCE, 'let title = String(localized: "File %@ has %lld pages")')
        self.catalog = {"strings": {"File %@ has %lld pages": {"localizations": {
            lang: {"stringUnit": {"state": "translated", "value": "%2$lld pages: %1$@"}}
            for lang in "de es fr it ja ko pt-BR ru tr zh-Hans zh-Hant".split()
        }}}}
        self.write(CATALOG, json.dumps(self.catalog))
        self.run_command("git", "add", ".")

    def test_only_index_is_checked(self):
        self.write(SOURCE, 'let s = String(localized: "not staged")')
        self.run_command(".githooks/pre-commit")
        self.run_command("git", "add", str(SOURCE))
        self.write(SOURCE, "let s = 1")
        result = self.run_command(".githooks/pre-commit", success=False)
        self.assertIn("not staged", result)
        self.assertEqual((self.repo / SOURCE).read_text(), "let s = 1")
        self.assertIn("not staged", self.run_command("git", "show", ":" + str(SOURCE)))

    def test_mistyped_missing_and_repeated_arguments(self):
        original = json.dumps(self.catalog)
        for text in ("%2$@ pages: %1$@", "%1$@", "%2$lld pages: %1$@ %1$@", "%lld %@"):
            with self.subTest(text=text):
                self.write(CATALOG, original.replace("%2$lld pages: %1$@", text, 1))
                self.assertIn("de", self.run_command("python3", ".github/scripts/check_guardrails.py",
                                                     success=False))

    def test_equal_numbers_of_findings_do_not_hide_new_errors(self):
        for key in ("Typo A", "Typo B"):
            self.write(SOURCE, f'let s = String(localized: "{key}")')
            self.run_command("git", "add", str(SOURCE))
            self.assertIn(key, self.run_command(".githooks/pre-commit", success=False))

    def test_missing_suite_and_active_permission(self):
        self.write(".github/scripts/l10n_suites.txt", "UnknownTests\n")
        self.write("App/Resources/Info.plist", plistlib.dumps({"NSCameraUsageDescription": "Camera"}).decode())
        result = self.run_command("python3", ".github/scripts/check_guardrails.py", success=False)
        self.assertIn("UnknownTests", result)
        self.assertIn("NSCameraUsageDescription", result)

    def test_empty_or_duplicate_suite_list_fails(self):
        for content in ("\n", "LayoutTests\nLayoutTests\n"):
            with self.subTest(content=content):
                self.write(".github/scripts/l10n_suites.txt", content)
                self.run_command("git", "add", ".github/scripts/l10n_suites.txt")
                self.assertIn("nonempty list of distinct", self.run_command(".githooks/pre-commit", success=False))

    def test_missing_locale_and_stale_but_referenced_package_string(self):
        entry = self.catalog["strings"]["File %@ has %lld pages"]
        del entry["localizations"]["tr"]
        self.write(CATALOG, json.dumps(self.catalog))
        self.assertIn("tr", self.run_command("python3", ".github/scripts/check_guardrails.py", success=False))
        entry["extractionState"] = "stale"
        self.write(CATALOG, json.dumps(self.catalog))
        self.assertIn("stale", self.run_command("python3", ".github/scripts/check_guardrails.py", success=False))
        self.write(SOURCE, "// Unreferenced stale strings remain available for review")
        self.run_command("python3", ".github/scripts/check_guardrails.py")

    def test_plural_substitutions_retain_the_source_arguments(self):
        item = self.catalog["strings"]["File %@ has %lld pages"]["localizations"]["ru"]
        item["stringUnit"]["value"] = "%1$@ %2$#@pages@"
        item["substitutions"] = {"pages": {
            "argNum": 2, "formatSpecifier": "lld",
            "variations": {"plural": {"other": {"stringUnit": {"value": "%arg страниц"}}}}
        }}
        self.write(CATALOG, json.dumps(self.catalog))
        self.run_command("python3", ".github/scripts/check_guardrails.py")
        self.write(CATALOG, json.dumps(self.catalog).replace("%arg", "%@"))
        self.assertIn("ru", self.run_command("python3", ".github/scripts/check_guardrails.py", success=False))
