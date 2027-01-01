# Build and verify Capso

Use macOS with a full Xcode installation, XcodeGen and Python 3.9 or later. CI uses Xcode 26.6. The deployment target is macOS 15. Set `DEVELOPER_DIR` to the desired Xcode developer directory when it differs from `/Applications/Xcode.app/Contents/Developer`. SwiftPM may need network access on a fresh checkout.

## Fast feedback

Run these commands at the repository root. The quick check uses the working tree. The optional commit hook checks the Git index, including partially staged files. It runs only the static checks. Check your existing hook setting before opting in, since local Git configuration can be shared by linked worktrees.

```sh
python3 -B .github/scripts/verify.py quick
python3 -B .github/scripts/check_guardrails.py --audit
git config --show-origin --get core.hooksPath
git config --local core.hooksPath .githooks
.githooks/pre-commit
```

An unset hooks path makes `git config --get` exit with status 1. Restore your previous value when opting out, or unset the local key if it was previously absent. The audit also lists stale translations, package imports, event taps and panels that need human review. A manually sized panel can be correct. Check the actual layout before changing it.

## Select a verification run

| Command after `python3 -B .github/scripts/verify.py` | Coverage |
| --- | --- |
| `packages OCRKit HistoryKit` | Selected Swift packages |
| `packages` | All manifests under `Packages/*/Package.swift`, currently 14 |
| `app CaptureKeyboardTests` | Named App suites or individual methods such as `CaptureKeyboardTests/testScrollCaptureStartsOnceAndIgnoresKeysInOtherWindows` |
| `app` | Debug build and all App tests |
| `release` | Unsigned Release build with the production identifier. No installation or upload |
| `l10n` | Language suite in English, Simplified and Traditional Chinese, German, French and Russian |
| `l10n ja pt-BR` | Selected supported languages |
| `l10n --all` | The language suite under all 12 supported locales |
| `full` | Quick checks, every package, Release, Debug, all App tests and the full language sweep |

The runner regenerates the Xcode project and uses a new build directory. Only tests in the same invocation share that build. The test host gets a fresh bundle identifier, private home and application support directory. Preferences for that generated app domain are removed at the end. Foundation on macOS can still return the user's system temp folder. Give fixtures unique names and remove them during teardown.

Run UI tests on an unlocked desktop. They create windows and change focus. Use two displays to verify pointer-following and cross-display card movement. Keep a record of skips, failures, display configuration and lock state. The [language suite list](../../.github/scripts/l10n_suites.txt) includes runtime language, packaged strings, layout, plural and capture checks. Some tests additionally open a specific language bundle.

## Full verification and results

```sh
python3 -B .github/scripts/verify.py --results "build/verification-$(date +%Y%m%d-%H%M%S)" full
```

Provide a new results path **before** the mode to retain logs, package reports, test identifiers and `.xcresult` bundles. Without this option the runner cleans its temporary output on exit. Inspect reports for private data before sharing them.

CI runs the quick checks followed by independent package, App, Release and language jobs. A Markdown-only change can skip the workflow. Swift CodeQL runs on its scheduled or manual workflow. Record the actual checks on the candidate commit. Use `release` above for build verification and keep the signed publishing workflow separate.

## Publishing boundary

The [signed release workflow](../../.github/workflows/build-release.yml) is disabled by default on this fork. Only `magenta9/Capso` can opt in by setting the Actions variable `CAPSO_RELEASE_REPOSITORY` to `magenta9/Capso`. Once enabled, pushing a version tag such as `v1.6.1` or manually selecting that tag with `create_release` checked starts signing, notarization and GitHub draft creation. Branches and pull requests do not qualify.

Only `lzhgus/Capso` can run the Homebrew and Sparkle publication steps. The app's update feed is independent of these workflow gates. Validate changes to the gates with offline event fixtures. Keep signing credentials out of verification runs.
