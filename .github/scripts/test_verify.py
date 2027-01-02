import io
import plistlib
import re
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from verify import LANGUAGES, ROOT, app_results, app_tests, package_counts, selected_packages, verify


class VerificationTests(unittest.TestCase):
    def test_continuous_checks_only_use_linux(self):
        for workflow in ("ci.yml", "codeql.yml"):
            text = (ROOT / ".github/workflows" / workflow).read_text()
            runners = re.findall(r"^\s*runs-on:\s*(.+)$", text, re.MULTILINE)
            self.assertEqual(set(runners), {"ubuntu-latest"}, workflow)

    def test_full_run_reports_independent_failures_and_still_checks_all_locales(self):
        with tempfile.TemporaryDirectory() as folder, patch("verify.run"), \
                patch("verify.package_tests", side_effect=ValueError("package failed")) as packages, \
                patch("verify.build") as build, patch("verify.app_tests") as app, \
                patch("verify.subprocess.run"):
            app.side_effect = [ValueError("app failed")] + [None] * len(LANGUAGES)
            with redirect_stderr(io.StringIO()), self.assertRaisesRegex(ValueError, "packages.*app"):
                verify(SimpleNamespace(mode="full", names=[]), Path(folder), Path(folder))
            self.assertEqual(packages.call_args.args[0], [])
            self.assertEqual([c.args[0] for c in build.call_args_list], ["build", "build-for-testing"])
            self.assertEqual(app.call_args_list[0].args[2], [])
            self.assertEqual([c.args[4] for c in app.call_args_list[1:]], LANGUAGES)
            self.assertTrue(all(c.args[1].startswith("dev.capso.agenttest.") for c in app.call_args_list))

    def test_swift_analysis_only_creates_and_analyzes_a_local_database(self):
        with tempfile.TemporaryDirectory(prefix="CodeQL work ") as folder, patch("verify.run") as run:
            work = Path(folder)
            (work / "swift.sarif").write_text('{"runs":[{"results":[]}]}')
            with patch("builtins.print"):
                verify(SimpleNamespace(mode="codeql"), work, work)
            commands = [c.args for c in run.call_args_list if c.args[0] == "codeql"]
            self.assertEqual([c[1:3] for c in commands], [("database", "create"), ("database", "analyze")])
            self.assertIn("--language=swift", commands[0])
            self.assertIn("CODE_SIGNING_ALLOWED=NO", commands[0][-1])
            self.assertIn("-jobs 2", commands[0][-1])
            self.assertIn('"OTHER_SWIFT_FLAGS=$(inherited) -driver-batch-count 2"', commands[0][-1])
            self.assertIn(f'"{work / "DerivedData"}"', commands[0][-1])
            self.assertEqual(commands[0][3], commands[1][3])
            self.assertIn(work / "swift.sarif", commands[1])

    def test_replaced_host_is_rejected_even_if_the_descriptor_still_matches(self):
        with tempfile.TemporaryDirectory() as folder:
            products = Path(folder) / "Products"
            info = products / "Debug/Capso.app/Contents/Info.plist"
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.awesomemacapps.capso"}))
            identifier = "dev.capso.agenttest.example"
            target = {"TestHostBundleIdentifier": identifier, "EnvironmentVariables": {}}
            (products / "Capso_test.xctestrun").write_bytes(plistlib.dumps({"CapsoTests": target}))
            with patch("verify.run", side_effect=AssertionError("attempted to run a replaced app")):
                with self.assertRaisesRegex(ValueError, "nonisolated"):
                    app_tests(products, identifier, [], Path(folder))

    def test_package_discovery_and_typos(self):
        packages = selected_packages([])
        self.assertIn("HistoryKit", packages)
        self.assertEqual(selected_packages(["OCRKit"]), ["OCRKit"])
        with self.assertRaises(ValueError):
            selected_packages(["OCREditor"])

    def test_package_summaries_count_each_framework_once(self):
        xctest = "Executed 3 tests, with 0 failures\nExecuted 6 tests, with 1 test skipped and 0 failures"
        swift = '<testsuites><testsuite tests="8" skipped="1"/></testsuites>'
        self.assertEqual(package_counts(xctest, swift), (14, 2))
        self.assertEqual(package_counts('✔ Test "Corrections are skipped" passed', swift), (8, 1))
        with self.assertRaises(ValueError):
            package_counts("", '<testsuites><testsuite tests="0"/></testsuites>')

    def test_filter_requires_actual_execution_of_every_selection(self):
        nodes = [{"children": [
            {"nodeType": "Test Case", "nodeIdentifier": "Canvas/testDrag()", "result": "Passed"},
            {"nodeType": "Test Case", "nodeIdentifier": "Screens/testBoth()", "result": "Skipped"},
        ]}]
        self.assertEqual(app_results(nodes, ["Canvas/testDrag"])["Canvas/testDrag"], "Passed")
        for filters in (["Canvas", "Missing"], ["Screens"], ["Canvas/testTap"], ["Can"]):
            with self.subTest(filters=filters), self.assertRaises(ValueError):
                app_results(nodes, filters)
        with self.assertRaises(ValueError):
            app_results([], [])
        nodes[0]["children"][0]["result"] = "Failed"
        with self.assertRaises(ValueError):
            app_results(nodes, [])
