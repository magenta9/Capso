## Agent skills

### Issue tracker

Issues and specs live in GitHub Issues (`magenta9/Capso`) via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Pull requests

Target `magenta9/Capso` (`origin`) only — never open PRs against `lzhgus/Capso` (`upstream`) or call `pull_request_create` (it ignores the fork base). Create via `gh pr create` and link with `link_pull_request`; see `docs/agents/issue-tracker.md`.

### Build & tests

Generate `Capso.xcodeproj` with `xcodegen` and run local Swift/Xcode tests with Xcode `DEVELOPER_DIR` and ad-hoc signing; static guardrails run via `.github/scripts/check_guardrails.py`. See `docs/agents/build-and-test.md`.

### UI & design system

Before changing macOS surfaces, chrome, or Stitch boards, read `.stitch/DESIGN.md`; verify Stitch boards and local HTML prototypes with `scripts/verify_stitch_boards.py`.

### Code review

Apply every rule in `CODING_STANDARDS.md` during diff and PR review.

### Domain docs

Single-context layout (`GLOSSARY.md` and `docs/adr/` at the repo root). See `docs/agents/domain.md`.
