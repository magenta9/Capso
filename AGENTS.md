## Agent skills

### Issue tracker

Issues and specs live in GitHub Issues (`magenta9/Capso`) via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Pull requests

Target `magenta9/Capso` (`origin`) ONLY. Never open PRs against `lzhgus/Capso` (`upstream`) unless the user explicitly asks. Because this is a fork with an `upstream` remote and T3 Code's `pull_request_create` has no `repository` parameter (and ignores `remote.origin.gh-resolved = base`), **never call `pull_request_create`** here — push to `origin`, create via `gh pr create --repo magenta9/Capso --base main --head magenta9:<branch>`, and call `link_pull_request(url=...)`. See `docs/agents/issue-tracker.md`.

### Domain docs

Single-context layout (`GLOSSARY.md` and `docs/adr/` at the repo root). See `docs/agents/domain.md`.
