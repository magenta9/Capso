#!/usr/bin/env python3
"""Run quick checks on Linux or macOS, and build and test Capso locally on macOS."""
from __future__ import annotations

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import tempfile
import uuid
from xml.etree import ElementTree

from check_guardrails import LANGUAGES, ROOT, language_suites

REGIONS = {
    "en": "US", "zh-Hans": "CN", "zh-Hant": "TW", "de": "DE", "es": "ES", "fr": "FR",
    "it": "IT", "ja": "JP", "ko": "KR", "pt-BR": "BR", "ru": "RU", "tr": "TR",
}
DESTINATION = f"platform=macOS,arch={platform.machine()}"


def run(*args, log=None):
    print("+", *args, flush=True)
    if log is None:
        subprocess.run(args, cwd=ROOT, check=True)
        return
    with log.open("w") as stream:
        status = subprocess.run(args, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT)
    if status.returncode:
        lines = log.read_text(errors="replace").splitlines()
        errors = [line for line in lines[:-12]
                  if ": error:" in line or line.startswith("error:") or " recorded an issue " in line]
        print("\n".join(errors[-25:] + lines[-12:]), file=sys.stderr)
        status.check_returncode()


def selected_packages(names):
    packages = sorted(p.parent.name for p in ROOT.glob("Packages/*/Package.swift") if p.is_file())
    if not packages or not set(names).issubset(packages):
        raise ValueError(f"Select packages from {packages}")
    return names or packages


def package_counts(text, swift_report):
    # XCTest prints per-suite totals before its final summary. Swift Testing runs separately.
    counts = re.findall(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?\d+ failures?", text)
    xctest, skipped = counts[-1] if counts else ("0", "0")
    suites = ElementTree.fromstring(swift_report).findall("testsuite")
    total = int(xctest) + sum(int(item.attrib["tests"]) for item in suites)
    skipped = int(skipped or 0) + sum(int(item.get("skipped", 0)) for item in suites)
    if total <= skipped:
        raise ValueError("No package tests ran")
    return total, skipped


def package_tests(names, work, results):
    failures = []
    for name in selected_packages(names):
        log = results / f"{name}.log"
        try:
            run("swift", "test", "--package-path", ROOT / "Packages" / name,
                "--scratch-path", work / name, "--xunit-output", results / f"{name}.xml", log=log)
            report = results / f"{name}-swift-testing.xml"
            total, skipped = package_counts(log.read_text(errors="replace"), report.read_bytes())
            print(f"{name}: {total - skipped} passed, {skipped} skipped", flush=True)
        except (ValueError, OSError, ElementTree.ParseError, subprocess.CalledProcessError) as error:
            print(f"{name}: {error}", file=sys.stderr)
            failures.append(name)
    if failures:
        raise ValueError(f"Failed packages: {', '.join(failures)}")


def app_results(nodes, selections):
    def cases(tree):
        for node in tree:
            if node.get("nodeType") == "Test Case":
                yield node["nodeIdentifier"].removesuffix("()"), node["result"]
            else:
                yield from cases(node.get("children", []))

    tests = dict(cases(nodes))
    passed = {name for name, status in tests.items() if status == "Passed"}
    missing = [s for s in selections if not any(t == s or t.startswith(s + "/") for t in passed)]
    failed = [name for name, status in tests.items() if status not in ("Passed", "Skipped")]
    if not passed or missing:
        raise ValueError(f"No passes for {missing or 'selection'}")
    if failed:
        raise ValueError(f"Failed tests: {failed}")
    return tests


def product_identifier(products, configuration):
    plist = products / configuration / "Capso.app/Contents/Info.plist"
    return plistlib.loads(plist.read_bytes())["CFBundleIdentifier"]


def build(action, work, results, identifier=None):
    configuration = "Debug" if action == "build-for-testing" else "Release"
    options = [f"CAPSO_BUNDLE_ID={identifier}"] if identifier else []
    run("xcodebuild", "-project", "Capso.xcodeproj", "-scheme", "Capso",
        "-destination", DESTINATION, "-derivedDataPath", work, "-configuration", configuration,
        "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
        "DEVELOPMENT_TEAM=", *options, action, log=results / f"{configuration}.log")
    products = work / "Build/Products"
    bundle = product_identifier(products, configuration)
    if bundle != (identifier or "com.awesomemacapps.capso"):
        raise ValueError(f"Unexpected {configuration} app identifier: {bundle}")
    print(f"{configuration} build passed ({bundle})", flush=True)
    return products


def app_tests(products, identifier, selections, results, language=None):
    # Only use the descriptor produced in this invocation. Its __TESTROOT__ is its parent.
    descriptor, = products.glob("Capso_*.xctestrun")
    plan = plistlib.loads(descriptor.read_bytes())
    target = plan["CapsoTests"]
    if (target["TestHostBundleIdentifier"] != identifier or ".agenttest." not in identifier
            or product_identifier(products, "Debug") != identifier):
        raise ValueError("Refusing to launch a nonisolated test host")
    label = language or "App"
    home = products.parent / f"home-{label}"
    (home / "Library/Preferences").mkdir(parents=True)
    (home / "tmp").mkdir()
    env = target["EnvironmentVariables"]
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home / "tmp"),
               CAPSO_VERIFY_HOME=str(home), CAPSO_VERIFY_ID=identifier)
    if language:
        target.update(TestLanguage=language, TestRegion=REGIONS[language])
        # A hosted macOS app may read its language before XCTest applies TestLanguage.
        locale = "pt_BR" if language == "pt-BR" else f"{language}_{REGIONS[language]}"
        target["CommandLineArguments"].extend(["-AppleLanguages", f'("{language}")', "-AppleLocale", locale])
        env["CAPSO_VERIFY_LANGUAGE"] = language
    path = products / f"Verify-{label}.xctestrun"
    path.write_bytes(plistlib.dumps(plan))
    filters = [f"-only-testing:CapsoTests/{s}" for s in selections]
    result = results / f"{label}.xcresult"
    report = results / f"{label}.json"
    try:
        run("xcodebuild", "test-without-building", "-xctestrun", path, "-destination", DESTINATION,
            "-parallel-testing-enabled", "NO", "-resultBundlePath", result,
            *filters, log=results / f"{label}.log")
    finally:
        if result.is_dir():
            run("xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result, log=report)
    if product_identifier(products, "Debug") != identifier:
        raise ValueError("The test host was replaced during verification")
    tests = app_results(json.loads(report.read_text())["testNodes"], selections)
    print(f"{label}: {dict(Counter(tests.values()))}", flush=True)
    for name, status in tests.items():
        if status == "Skipped":
            print(f"  Skipped: {name}")


def swift_codeql(work, results):
    """Run the standard Swift suite locally with the CodeQL CLI bundle."""
    database = work / "swift-database"
    report = results / "swift.sarif"
    # CodeQL parses --command itself and only groups arguments in double quotes.
    command = subprocess.list2cmdline([
        "xcodebuild", "-project", "Capso.xcodeproj", "-scheme", "Capso", "-destination", DESTINATION,
        "-derivedDataPath", str(work / "DerivedData"), "-configuration", "Debug",
        # Xcode appends its own -j value. Limit the batches that launch Swift extractors.
        "-jobs", "2", "OTHER_SWIFT_FLAGS=$(inherited) -driver-batch-count 2",
        "CODE_SIGNING_REQUIRED=NO", "CODE_SIGNING_ALLOWED=NO", "DEVELOPMENT_TEAM=",
        "COMPILATION_CACHE_ENABLE_CACHING=NO", "SWIFT_ENABLE_COMPILE_CACHE=NO",
        "SWIFT_USE_INTEGRATED_DRIVER=NO", "build",
    ])
    run("codeql", "database", "create", database, "--language=swift", "--command", command,
        log=results / "codeql-build.log")
    run("codeql", "database", "analyze", database, "codeql/swift-queries",
        "--format=sarif-latest", "--output", report, log=results / "codeql-analysis.log")
    findings = [item for scan in json.loads(report.read_text())["runs"] for item in scan.get("results", [])]
    print(f"Swift CodeQL: {len(findings)} findings")
    for item in findings:
        print(item["ruleId"], item["message"]["text"])


def verify(args, work, results):
    mode = args.mode
    if mode in ("l10n", "full"):
        suites = language_suites()
    if mode in ("quick", "full"):
        run(sys.executable, "-B", ".github/scripts/check_guardrails.py")
        for folder in (".github/scripts", "scripts"):
            run(sys.executable, "-B", "-m", "unittest", "discover", "-s", folder)
        if mode == "quick":
            return

    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    run("xcodebuild", "-version")
    run("xcrun", "--sdk", "macosx", "--show-sdk-version")

    failures = []

    def check(label, operation, *parameters):
        try:
            operation(*parameters)
        except (ValueError, OSError, subprocess.CalledProcessError) as error:
            print(f"{label}: {error}", file=sys.stderr)
            failures.append(label)

    if mode in ("packages", "full"):
        check("packages", package_tests, args.names, work, results)
    if mode != "packages":
        run("xcodegen", "--version")
        run("xcodegen", "generate")
    if mode == "codeql":
        swift_codeql(work, results)
    if mode in ("release", "full"):
        check("release", build, "build", work, results)
    if mode in ("app", "l10n", "full"):
        identifier = "dev.capso.agenttest." + uuid.uuid4().hex[:10]
        products = build("build-for-testing", work, results, identifier)
        try:
            if mode in ("app", "full"):
                check("app", app_tests, products, identifier, args.names, results)
            if mode in ("l10n", "full"):
                languages = args.names or ["en", "zh-Hans", "zh-Hant", "de", "fr", "ru"]
                if mode == "full" or args.all:
                    languages = LANGUAGES
                for lang in languages:
                    check(lang, app_tests, products, identifier, suites, results, lang)
        finally:
            # cfprefsd stores the generated app domain outside the host's temporary home.
            if subprocess.run(["defaults", "read", identifier], capture_output=True).returncode == 0:
                run("defaults", "delete", identifier)
    if failures:
        raise ValueError("Failed checks: " + ", ".join(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--results", type=Path, help="New directory for logs and result bundles")
    modes = parser.add_subparsers(dest="mode", required=True)
    for mode, help_text in [
        ("quick", "Run static checks and Python tests"),
        ("release", "Build an unsigned Release locally"),
        ("full", "Run quick checks, all packages, Release, App tests and all 12 languages locally"),
        ("codeql", "Run local Swift analysis with the CodeQL CLI bundle"),
    ]:
        modes.add_parser(mode, help=help_text).set_defaults(names=[])
    modes.add_parser("packages").add_argument("names", nargs="*", metavar="PACKAGE")
    modes.add_parser("app").add_argument("names", nargs="*", metavar="SUITE[/testMethod]")
    l10n = modes.add_parser("l10n")
    l10n.add_argument("--all", action="store_true")
    l10n.add_argument("names", nargs="*", metavar="LANG")
    args = parser.parse_args()
    if args.mode == "l10n" and (set(args.names) - REGIONS.keys() or (args.names and args.all)):
        parser.error("Use --all or select languages from " + ", ".join(LANGUAGES))
    if len(set(args.names)) != len(args.names):
        parser.error("Duplicate selections")
    with tempfile.TemporaryDirectory(prefix="CapsoVerify-") as tmp:
        work = Path(tmp).resolve()
        results = args.results.resolve() if args.results else work / "logs"
        results.mkdir(parents=True)
        print("Verification results:", results if args.results else "temporary (use --results to retain)")
        verify(args, work, results)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Verification failed: {error}")
