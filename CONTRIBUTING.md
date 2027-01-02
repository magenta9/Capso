# Contributing to Capso

This is [magenta9/Capso](https://github.com/magenta9/Capso), a fork of [lzhgus/Capso](https://github.com/lzhgus/Capso). Use this fork’s [issues](https://github.com/magenta9/Capso/issues) and pull requests for its changes.

## Development Setup

### Requirements

- macOS 15.0+ (Sequoia)
- Full Xcode with the macOS 26 SDK (tested with Xcode 26.6)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Swift 6 and Python 3.9+

### Getting Started

```bash
git clone https://github.com/magenta9/Capso.git
cd Capso
git remote add upstream https://github.com/lzhgus/Capso.git
xcodegen generate
open Capso.xcodeproj
```

The generated project is local. A normal app launch uses the installed app’s bundle identifier and can share its preferences and capture history. Use the isolated runner for tests.

### Running Tests

Start with `python3 -B .github/scripts/verify.py quick`. GitHub runs Linux checks. Run `python3 -B .github/scripts/verify.py full` on an unlocked Mac for the package, build, App and language checks. The [build and test guide](docs/agents/build-and-test.md) covers targeted reruns, local Swift CodeQL analysis and retention of results.

### Project Structure

Reusable logic lives in the Swift packages under `Packages/`. The `App/` target coordinates the user interface and system integration. See [domain terminology](GLOSSARY.md) and the [review checklist](CODING_STANDARDS.md).

## Code Style

- **Swift 6.0 strict concurrency** is enforced. Keep UI coordinators on `@MainActor`.
- **No linter or formatter** is configured. Follow existing code patterns.
- Use `@preconcurrency import` for frameworks that haven't adopted Sendable.
- Types crossing actor boundaries must conform to `Sendable`.
- Prefer SwiftUI for new UI and use AppKit (`NSPanel`, `NSWindow`) for overlays and system-level UI.

## Making Changes

### Before You Start

Check for related issues before starting a large change. Small fixes can go directly to a pull request. Keep changes focused and separate upstream syncs from product changes.

### Pull Request Process

1. Create a feature branch in your fork.
2. Run the relevant checks from the [verification guide](docs/agents/build-and-test.md). The runner regenerates the Xcode project for app builds.
3. Open the pull request against `magenta9/Capso:main`. Describe the user-visible result, tests run and remaining limitations. Include UI evidence made from synthetic content when relevant.

## Good First Issues

Look for issues labeled [`good first issue`](https://github.com/magenta9/Capso/labels/good%20first%20issue).

New contributors can help with the following areas.
- Adding new annotation tools (see `Packages/AnnotationKit/`)
- Improving localization across the 12 supported languages
- Writing tests for existing packages
- UI polish and accessibility improvements

## Architecture Notes

Place new behavior in the layer that owns it.

| Layer | Location | Purpose |
|-------|----------|---------|
| Package | `Packages/[Kit]/` | Reusable logic and its own tests |
| Coordinator | `App/Sources/[Feature]/` | Orchestrates UI flow, owns windows/panels |
| View | `App/Sources/[Feature]/` | SwiftUI views and AppKit NSViews |

Check existing product and target dependencies in each `Package.swift`. Keep dependencies explicit and avoid cycles.

## License

By contributing, you agree that your contributions will be licensed under the same [MIT License](LICENSE) that covers the project.
