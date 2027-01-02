#!/usr/bin/env python3
"""Fast source and catalog checks. Run on a clean checkout or an index snapshot."""
from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import plistlib
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
LANGUAGES = "en zh-Hans zh-Hant de es fr it ja ko pt-BR ru tr".split()
SUITES = Path(__file__).with_name("l10n_suites.txt")
FORMAT = re.compile(
    r"%(?:(\d+)\$)?[-+#0 ]*(?:(\*)(?:(\d+)\$)?|\d+)?"
    r"(?:\.(?:(\*)(?:(\d+)\$)?|\d*))?((?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfeEgGcCsSpPaAF])"
)
LITERAL = re.compile(r'\bString\(\s*localized:\s*"((?:[^"\\]|\\.)*)"([^)]*)\)')


def signature(text):
    """Include width/precision arguments and repeated positional references."""
    args = []
    for match in FORMAT.finditer(text.replace("%%", "")):
        pos, width, width_pos, precision, precision_pos, spec = match.groups()
        if width:
            args.append((width_pos, "d"))
        if precision:
            args.append((precision_pos, "d"))
        args.append((pos, spec))
    if any(pos for pos, _ in args) and not all(pos for pos, _ in args):
        raise ValueError("mixed numbered and unnumbered arguments")
    return Counter((int(pos or i), spec) for i, (pos, spec) in enumerate(args, 1))


def formats(unit):
    """Expand Apple plural substitutions before comparing with the source key."""
    if unit.get("variations"):
        for variants in unit["variations"].values():
            if "other" not in variants:
                raise ValueError("missing default variation")
            for variant in variants.values():
                yield from formats(variant)
        return

    text = unit["stringUnit"]["value"]
    if not text.strip():
        raise ValueError("empty translation")
    for name, sub in unit.get("substitutions", {}).items():
        prefix = f"%{sub['argNum']}$"
        marker = f"{prefix}#@{name}@"
        if text.count(marker) != 1:
            raise ValueError(f"missing or repeated substitution {marker}")
        spec = sub["formatSpecifier"]
        text = text.replace(marker, prefix + spec)
        variants = sub["variations"]["plural"]
        if "other" not in variants:
            raise ValueError(f"missing default plural for {name}")
        for item in variants.values():
            value = item["stringUnit"]["value"]
            if value.count("%arg") != 1 or signature(value.replace("%arg", "%" + spec)) != signature("%" + spec):
                raise ValueError(f"invalid plural argument for {name}")
    yield signature(text)


def swift_source(path):
    # Preserve quoted URLs and escaped quotes when discarding comments.
    pattern = r'"(?:[^"\\]|\\.)*"|//[^\n]*|/\*.*?\*/'
    return re.sub(pattern, lambda m: "\n" * m[0].count("\n") if m[0][0] == "/" else m[0],
                  path.read_text(encoding="utf-8"), flags=re.DOTALL)


def audit_dependencies():
    for manifest in sorted(ROOT.glob("Packages/*/Package.swift")):
        dependencies = re.findall(r'\.package\(\s*path:\s*"\.\./(\w+)"', swift_source(manifest))
        if not dependencies:
            continue
        code = "\n".join(swift_source(p) for folder in ("Sources", "Tests")
                         for p in (manifest.parent / folder).rglob("*.swift"))
        for name in dependencies:
            if not re.search(rf"\bimport\s+(?:\w+\s+)?{name}\b", code):
                print(f"{manifest.relative_to(ROOT)}: verify dependency on {name}")


def language_suites():
    suites = SUITES.read_text().split()
    if not suites or len(set(suites)) != len(suites):
        raise ValueError(f"{SUITES.name}: expected a nonempty list of distinct test suites")
    return suites


def check(audit=False):
    if audit:
        audit_dependencies()
    resources = ROOT / "App/Resources"
    catalogs = {p.stem: json.loads(p.read_text(encoding="utf-8"))["strings"]
                for p in resources.glob("*.xcstrings")}
    for table in ("Localizable", "InfoPlist"):
        if table not in catalogs:
            yield f"missing {table}.xcstrings"
    info = plistlib.loads((resources / "Info.plist").read_bytes())
    for key in info:
        if key.startswith("NS") and key.endswith("UsageDescription"):
            entry = catalogs.get("InfoPlist", {}).get(key)
            if not entry or entry.get("extractionState") == "stale":
                yield f"InfoPlist.xcstrings: missing or stale permission {key}"

    for table, entries in catalogs.items():
        for key, entry in entries.items():
            locales = entry.get("localizations", {})
            if entry.get("shouldTranslate") is False or key in {"CFBundleName", "CFBundleDisplayName"}:
                continue
            if locales or re.search("[A-Za-z]{3}", key):
                missing = sorted(set(LANGUAGES[1:]) - locales.keys())
                if entry.get("extractionState") == "stale":
                    if audit:
                        print(f"{table}: review stale key {key!r}")
                elif missing:
                    yield f"{table}.xcstrings: {key!r} missing {', '.join(missing)}"
            expected = signature(key)
            for lang, unit in locales.items():
                try:
                    if any(value != expected for value in formats(unit)):
                        raise ValueError("format arguments differ from source")
                except (KeyError, ValueError) as exc:
                    yield f"{table}.xcstrings: {key!r} [{lang}] {exc}"

    for folder in [ROOT / "App/Sources", *sorted(ROOT.glob("Packages/*/Sources"))]:
        for path in sorted(folder.rglob("*.swift")):
            text = swift_source(path)
            for match in LITERAL.finditer(text):
                raw, tail = match.groups()
                if r"\(" in raw:
                    continue
                key = re.sub(r"\\u\{([0-9a-fA-F]+)\}", lambda m: chr(int(m[1], 16)), raw)
                key = json.loads('"' + key.replace(r"\'", "'") + '"')
                table = re.search(r'\btable:\s*"([^"]+)"', tail)
                name = table[1] if table else "Localizable"
                entry = catalogs.get(name, {}).get(key)
                if entry is None or entry.get("extractionState") == "stale":
                    line = text.count("\n", 0, match.start()) + 1
                    state = "missing" if entry is None else "stale"
                    yield f"{path.relative_to(ROOT)}:{line}: {key!r} {state} in {name}.xcstrings"
            if audit:
                if ("CGEvent.tapCreate(" in text and "tapDisabledByTimeout" not in text
                        and "CaptureKeyboard.isKeyDown(" not in text):
                    print(f"{path.relative_to(ROOT)}: check event tap recovery")
                if (re.search(r"class\s+\w+\s*:\s*NSPanel\b", text) and "NSHostingView(" in text
                        and "installContent(" not in text and "sizingOptions" not in text):
                    print(f"{path.relative_to(ROOT)}: verify panel sizing")

    suites = language_suites()
    declared = set()
    for path in (ROOT / "App/Tests").rglob("*.swift"):
        declared.update(re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", swift_source(path)))
    for name in sorted(set(suites) - declared):
        yield f"{SUITES.name}: unknown XCTest suite {name}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audit", action="store_true", help="also list items for manual review")
    try:
        failures = list(check(parser.parse_args().audit))
    except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException) as exc:
        sys.exit(f"Guardrail input error: {exc}")
    if failures:
        sys.exit("\n".join(failures))
    print("Catalog, permission, source and suite checks passed.")
