# Build & Tests

Local build and test commands and gotchas for fresh clones and git worktrees.

## Canonical verification scripts

Prefer the repo scripts over hand-rolling `DEVELOPER_DIR` / signing flags:

```bash
# Guardrails + all local Swift packages under Packages/*
.github/scripts/verify.sh

# Full run (guardrails + packages + xcodegen + CapsoTests)
.github/scripts/verify.sh --app

# Fast app iteration: build once, then re-run suites without recompiling
.github/scripts/verify.sh --app-only --build-only
.github/scripts/verify.sh --app-only --no-build --only W2RecordingUXTests

# Multi-locale layout & localization audit (build-for-testing once + test-without-building)
.github/scripts/l10n_audit.sh
```

`verify.sh` accepts repeatable `--only <Suite>` / `--skip <Suite>` filters (auto-prefixed with `CapsoTests/`); re-run `--build-only` after code or test edits.

## Host test caveats

`CapsoTests` runs inside the live macOS AppKit session:

- **Focus-sensitive shortcut tests** (e.g., `CaptureAllInOneAnnotationShortcutTests`): focus shifts during a long full run can cause spurious failures. Re-run isolated with `.github/scripts/verify.sh --app-only --no-build --only CaptureAllInOneAnnotationShortcutTests`.
- **Pre-existing `CapsoTests/LongCaptureOverlayTests` layout-loop baseline issue**: pass `--skip LongCaptureOverlayTests` during full-suite baselines so this baseline AppKit layout loop does not mask regressions.

## Direct commands & toolchain gotchas

- **Bootstrap `Capso.xcodeproj`**: `*.xcodeproj` is gitignored; run `xcodegen generate` before invoking `xcodebuild` directly.
- **Xcode `DEVELOPER_DIR`**: if `xcode-select` points to CommandLineTools, `xcodebuild` and Swift `Testing` fail. Prefix direct invocations with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- **Ad-hoc signing**: `project.yml` sets manual Developer ID signing (`CODE_SIGN_STYLE: Manual`) and pins `CapsoTests` to `language: en`, so direct `xcodebuild test` runs need ad-hoc overrides:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild test -project Capso.xcodeproj -scheme Capso -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM="" \
  -only-testing:CapsoTests/<SuiteName>
```

For a single Swift package under `Packages/*`:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
swift test --package-path Packages/<PackageName>
```

## Static guardrails

Pre-commit (`.githooks/pre-commit`) runs:

```bash
python3 .github/scripts/check_guardrails.py
```

Checks `.xcstrings` 12-locale completeness & format specifiers, static `String(localized:)` catalog coverage, `Info.plist` usage descriptions, `l10n_audit.sh` suite existence, unused local package deps, `CGEvent.tapCreate` timeout handling, and `NSPanel` `NSHostingView` sizing.

Ensure hooks are active in a fresh clone or worktree with `git config core.hooksPath .githooks`.
