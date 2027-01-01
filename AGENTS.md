# Working on Capso

- This fork uses [magenta9/Capso](https://github.com/magenta9/Capso) for GitHub Issues and pull requests. Confirm the target remote before writing. Compare upstream changes against [lzhgus/Capso](https://github.com/lzhgus/Capso).
- Start with [the vocabulary](GLOSSARY.md), [review checklist](CODING_STANDARDS.md) and relevant [architecture decisions](docs/adr/). Keep fork changes small and separable from upstream syncs.
- Edit `project.yml` and the Swift sources. XcodeGen creates the project. The [build and test guide](docs/agents/build-and-test.md) covers the optional hook, package tests, isolated App tests and language checks.
- Run `python3 -B .github/scripts/verify.py quick` plus tests for the changed paths. Record failures, skipped cases and hardware constraints. Use synthetic captures and test stores.
- Preserve the installed app, personal capture library, preferences and cloud credentials during verification. Release signing and distribution are separate operations.
