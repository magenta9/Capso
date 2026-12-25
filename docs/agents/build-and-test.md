# Build & Tests

Local build and test gotchas for fresh clones and git worktrees.

## Bootstrap `Capso.xcodeproj`

`*.xcodeproj` is gitignored. Generate the project from `project.yml` before running `xcodebuild`:

```bash
xcodegen generate
```

## Xcode toolchain & signing

If `xcode-select` points to CommandLineTools, `xcodebuild` and Swift `Testing` fail. Prefix commands with Xcode's `DEVELOPER_DIR`.

`project.yml` sets manual Developer ID signing (`CODE_SIGN_STYLE: Manual`) and pins `CapsoTests` to `language: en` for deterministic cross-host test runs, so local `xcodebuild test` runs need ad-hoc signing overrides:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild test -project Capso.xcodeproj -scheme Capso -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM="" \
  -only-testing:CapsoTests/<SuiteName>
```

For local Swift packages under `Packages/*`:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
swift test --package-path Packages/<PackageName>
```

## Static guardrails

Pre-commit (`.githooks/pre-commit`) runs:

```bash
python3 .github/scripts/check_guardrails.py
```

Ensure hooks are active in a fresh clone with `git config core.hooksPath .githooks`.
