#!/usr/bin/env python3
"""Headless Chromium verification & screenshot helper for Stitch boards and HTML prototypes.

Opens local HTML files via file:// with Playwright, blocks external HTTP/HTTPS requests,
and verifies:
  - 0 console errors
  - 0 uncaught page errors
  - 0 external network requests (http:// or https://)
  - No unexpected horizontal overflow (and optional strict vertical overflow)

Optionally exports @2x PNG screenshots and a JSON metrics summary for design reviews.

Examples:
  python3 scripts/verify_stitch_boards.py
  python3 scripts/verify_stitch_boards.py .stitch/screens/video/*/index.html --viewport 1560x975 --out-dir /tmp/stitch-video
  python3 scripts/verify_stitch_boards.py docs/design/prototypes/c5-post-capture.html --out-dir /tmp/c5 --json /tmp/c5/metrics.json
"""

from __future__ import annotations

import argparse
import glob
import json
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_GLOB = ".stitch/screens/*/*/index.html"


def parse_viewport(raw: str) -> tuple[int, int]:
    parts = raw.lower().split("x")
    if len(parts) != 2:
        raise argparse.ArgumentTypeError(f"Invalid viewport {raw!r}; expected WxH (e.g. 1440x900)")
    try:
        w, h = int(parts[0]), int(parts[1])
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"Invalid viewport {raw!r}; width and height must be integers") from exc
    if w <= 0 or h <= 0:
        raise argparse.ArgumentTypeError("Viewport dimensions must be positive")
    return w, h


def resolve_targets(raw_targets: list[str]) -> list[Path]:
    patterns = raw_targets if raw_targets else [DEFAULT_GLOB]
    found: list[Path] = []
    seen: set[Path] = set()

    for item in patterns:
        candidate = Path(item)
        matches: list[Path] = []
        if candidate.is_file():
            matches = [candidate]
        elif candidate.is_dir():
            matches = sorted(candidate.rglob("*.html"))
        else:
            # Support both repo-relative and absolute glob patterns
            expanded = sorted(glob.glob(item, recursive=True))
            if not expanded and not candidate.is_absolute():
                expanded = sorted(glob.glob(str(ROOT / item), recursive=True))
            matches = [Path(m) for m in expanded if Path(m).is_file()]

        for path in matches:
            resolved = path.resolve()
            if resolved not in seen:
                seen.add(resolved)
                found.append(resolved)

    return found


def slug_for(path: Path) -> str:
    try:
        rel = path.relative_to(ROOT)
    except ValueError:
        rel = Path(path.name)
    parts = list(rel.parts)
    if parts and parts[-1] == "index.html" and len(parts) >= 2:
        parts = parts[:-1]
    else:
        parts[-1] = Path(parts[-1]).stem
    # Drop leading .stitch/screens prefix for readable filenames
    if len(parts) >= 3 and parts[0] == ".stitch" and parts[1] == "screens":
        parts = parts[2:]
    return "_".join(parts)


def verify_boards(
    targets: list[Path],
    viewport: tuple[int, int],
    scale: int,
    out_dir: Path | None,
    full_page: bool,
    wait_ms: int,
    check_vertical_overflow: bool,
    allow_horizontal_overflow: bool,
) -> tuple[list[dict[str, Any]], int]:
    try:
        from playwright.sync_api import sync_playwright
    except ImportError as exc:
        print(
            "ERROR: playwright is not installed in this Python environment.\n"
            "Install it or run with a Python that has playwright (e.g. /opt/homebrew/bin/python3).",
            file=sys.stderr,
        )
        raise SystemExit(2) from exc

    if out_dir is not None:
        out_dir.mkdir(parents=True, exist_ok=True)

    results: list[dict[str, Any]] = []
    failures = 0

    with sync_playwright() as p:
        browser = p.chromium.launch()
        context = browser.new_context(
            viewport={"width": viewport[0], "height": viewport[1]},
            device_scale_factor=scale,
        )

        # Block and record any external http/https traffic so local boards never hang or leak.
        external_requests: list[str] = []

        def handle_route(route: Any) -> None:
            url = route.request.url
            if url.startswith(("http://", "https://")):
                external_requests.append(url)
                route.abort()
            else:
                route.continue_()

        context.route("**/*", handle_route)
        page = context.new_page()

        console_errors: list[str] = []
        page_errors: list[str] = []

        page.on("console", lambda msg: console_errors.append(msg.text) if msg.type == "error" else None)
        page.on("pageerror", lambda err: page_errors.append(str(err)))

        for target in targets:
            console_errors.clear()
            page_errors.clear()
            external_requests.clear()

            page.goto(target.as_uri(), wait_until="load")
            page.evaluate("() => document.fonts ? document.fonts.ready : Promise.resolve()")
            if wait_ms > 0:
                page.wait_for_timeout(wait_ms)

            metrics = page.evaluate(
                """() => {
                    const doc = document.documentElement;
                    const body = document.body;
                    const stage = document.querySelector('.stage, .board, [data-stage]');
                    const stageRect = stage ? stage.getBoundingClientRect() : null;
                    return {
                        docClientWidth: doc.clientWidth,
                        docScrollWidth: doc.scrollWidth,
                        docClientHeight: doc.clientHeight,
                        docScrollHeight: doc.scrollHeight,
                        bodyScrollWidth: body ? body.scrollWidth : 0,
                        bodyScrollHeight: body ? body.scrollHeight : 0,
                        stageWidth: stageRect ? Math.round(stageRect.width) : null,
                        stageHeight: stageRect ? Math.round(stageRect.height) : null,
                        stageOverflowX: stage ? Math.max(0, Math.round(stage.scrollWidth - stage.clientWidth)) : null,
                        stageOverflowY: stage ? Math.max(0, Math.round(stage.scrollHeight - stage.clientHeight)) : null,
                    };
                }"""
            )

            # A fixed-canvas board wider than the requested viewport (e.g. 1560px video board at 1440px)
            # is reported honestly; horizontal overflow inside the board itself is always flagged.
            doc_overflow_x = max(0, metrics["docScrollWidth"] - metrics["docClientWidth"])
            doc_overflow_y = max(0, metrics["docScrollHeight"] - metrics["docClientHeight"])
            fixed_stage_wider = (
                metrics["stageWidth"] is not None
                and metrics["stageWidth"] > viewport[0]
                and metrics["stageOverflowX"] == 0
                and doc_overflow_x <= (metrics["stageWidth"] - viewport[0] + 2)
            )

            issues: list[str] = []
            if console_errors:
                issues.append(f"{len(console_errors)} console error(s)")
            if page_errors:
                issues.append(f"{len(page_errors)} page error(s)")
            if external_requests:
                issues.append(f"{len(external_requests)} external request(s)")
            if not allow_horizontal_overflow:
                if metrics["stageOverflowX"] is not None and metrics["stageOverflowX"] > 1:
                    issues.append(f"stage horizontal overflow +{metrics['stageOverflowX']}px")
                elif doc_overflow_x > 1 and not fixed_stage_wider:
                    issues.append(f"document horizontal overflow +{doc_overflow_x}px")
            if check_vertical_overflow and doc_overflow_y > 1:
                issues.append(f"document vertical overflow +{doc_overflow_y}px")

            screenshot_path: str | None = None
            if out_dir is not None:
                png_path = out_dir / f"{slug_for(target)}.png"
                page.screenshot(path=str(png_path), full_page=full_page)
                screenshot_path = str(png_path)

            try:
                display_path = target.relative_to(ROOT).as_posix()
            except ValueError:
                display_path = str(target)

            passed = not issues
            if not passed:
                failures += 1

            record = {
                "path": display_path,
                "status": "PASS" if passed else "FAIL",
                "issues": issues,
                "consoleErrors": list(console_errors),
                "pageErrors": list(page_errors),
                "externalRequests": list(external_requests),
                "metrics": metrics,
                "screenshot": screenshot_path,
            }
            results.append(record)

            status_tag = "PASS" if passed else "FAIL"
            extra = f" — {', '.join(issues)}" if issues else ""
            shot_note = f" -> {screenshot_path}" if screenshot_path else ""
            print(f"[{status_tag}] {display_path}{extra}{shot_note}")

        browser.close()

    return results, failures


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Verify Stitch HTML boards and local prototypes in headless Chromium."
    )
    parser.add_argument(
        "targets",
        nargs="*",
        help=f"HTML files, directories, or globs (default: {DEFAULT_GLOB})",
    )
    parser.add_argument(
        "--viewport",
        type=parse_viewport,
        default=(1440, 900),
        help="Viewport WxH (default: 1440x900)",
    )
    parser.add_argument(
        "--scale",
        type=int,
        default=2,
        help="Device scale factor for screenshots (default: 2)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=None,
        help="Optional directory to write PNG screenshots",
    )
    parser.add_argument(
        "--full-page",
        action="store_true",
        help="Capture full scrollable page instead of viewport",
    )
    parser.add_argument(
        "--wait-ms",
        type=int,
        default=150,
        help="Extra settle delay after load/fonts.ready in ms (default: 150)",
    )
    parser.add_argument(
        "--check-vertical-overflow",
        action="store_true",
        help="Fail when document scrollHeight exceeds viewport height",
    )
    parser.add_argument(
        "--allow-horizontal-overflow",
        action="store_true",
        help="Report horizontal metrics without failing on horizontal overflow",
    )
    parser.add_argument(
        "--json",
        dest="json_path",
        type=Path,
        default=None,
        help="Optional path to write full JSON metrics report",
    )

    args = parser.parse_args()
    targets = resolve_targets(args.targets)
    if not targets:
        print("No HTML targets matched.", file=sys.stderr)
        return 2

    results, failures = verify_boards(
        targets=targets,
        viewport=args.viewport,
        scale=args.scale,
        out_dir=args.out_dir,
        full_page=args.full_page,
        wait_ms=args.wait_ms,
        check_vertical_overflow=args.check_vertical_overflow,
        allow_horizontal_overflow=args.allow_horizontal_overflow,
    )

    if args.json_path is not None:
        args.json_path.parent.mkdir(parents=True, exist_ok=True)
        args.json_path.write_text(json.dumps(results, indent=2), encoding="utf-8")

    total = len(results)
    passed = total - failures
    print(f"\nSummary: {passed}/{total} passed, {failures} failed.")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
