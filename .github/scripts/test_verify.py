import unittest

from verify import app_results, package_counts, selected_packages


class VerificationTests(unittest.TestCase):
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
