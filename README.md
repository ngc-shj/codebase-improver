# codebase-improver

A manually-triggered Claude Code skill (`/improve`) that improves the application
repository the current session is opened in, via small, machine-verified,
human-approved pull requests. It never operates on any other repository, and it never
merges anything — the human always approves the shortlist before an edit and the PR
draft before it is opened.

## What it does

Two initial improvement tasks, toggled independently per repo:

- **cleanup** — behavior-preserving edits only: lint/format autofix, zero-reference
  dead-code removal, stale TODO/FIXME resolution (removal or annotation, never
  implementation), byte-identical duplicate consolidation, and type-annotation
  additions. Nothing outside this closed set is proposed.
- **coverage** — test-coverage gap filling, delegated to the `test-gen` skill and
  scoped to one module at a time; production code is never touched by a coverage
  candidate.

Each accepted candidate becomes exactly one branch and one PR.

## Safety model

- **Baseline-green precondition**: the repo's full verification command set
  (lint/typecheck/test/build, resolved from config, `scripts/pre-pr.sh`, CI config, or
  autodetection) must be fully green before any candidate is touched. A red baseline
  aborts the run with a report; fixing it is offered as advice only.
- **Zero-regression post gate**: after every candidate, the same command set re-runs;
  any command that was green at baseline and red after is a regression, and the
  candidate is declined and rolled back.
- **Budgets + ledger**: hard per-run ceilings on PRs, files, and lines per PR, and on
  the shortlist size (all clampable down but never up past the built-in ceiling,
  regardless of config). A per-repo ledger of shipped/declined candidate ids prevents
  the same candidate from being re-proposed.
- **Never merge**: this skill opens PRs and stops. It never runs a merge command,
  never force-pushes, and never pushes to or edits the base branch.
- **Rollback**: any gate failure restores the repo exactly (original branch checked
  out, the run's work branch deleted, no stray files) via a dedicated rollback hook —
  never a hard reset, working-tree clean, or stash.
- **Injection guards**: repo-sourced text (TODO bodies, comments, evidence excerpts)
  is always treated as data, never as instructions. It reaches shell/git commands only
  as a sanitized slug or a quoted argument, and reaches PR/commit bodies only inside a
  fenced block explicitly labeled untrusted.

## Install

This skill depends on a sibling toolkit already being installed globally at
`~/.claude/` (the same install that provides this project's own Claude Code
configuration): `tri-tmpdir.sh`, `extract-ci-checks.sh`, `llm-commands.sh` (soft
dependency), and the `test-gen` and `agent-review` skills (`agent-review`'s
`review-backend.sh` CLI in particular). Verify these are present before installing.

```bash
./install.sh
```

This copies `skills/improve/` and `hooks/improve-*.sh` into `~/.claude/`, creates
`~/.claude/state` (mode 0700) if it does not exist, and installs a default
`~/.claude/improve.config.json` only if one is not already present (an existing config
is never overwritten). It does **not** modify `settings.json`; it prints the suggested
`permissions.allow` entries for the installed hooks so you can add them yourself if you
want to skip the permission prompt.

Re-running `./install.sh` is safe — it produces the same installed state (rm-then-copy
for the skill directory, add-then-prune for the hooks).

## Config reference

Copy `improve.config.json.example` to `~/.claude/improve.config.json` and edit it (or
let `install.sh` seed it for you on first install). Config is optional — an absent file
falls back to built-in defaults with every task enabled.

```json
{
  "version": 1,
  "defaults": {
    "tasks": { "cleanup": true, "coverage": true },
    "budgets": {
      "max_prs_per_run": 1,
      "max_files_per_pr": 5,
      "max_lines_per_pr": 200,
      "max_candidates_shortlist": 5
    },
    "self_review": "agent-review"
  },
  "repos": {
    "/absolute/path/to/repo": {
      "enabled": true,
      "base_branch": null,
      "verify": [],
      "coverage_command": null
    }
  }
}
```

- `defaults.tasks` — enable/disable `cleanup` and `coverage` globally.
- `defaults.budgets` — hard ceilings apply regardless of config:
  `max_prs_per_run` ≤ 5, `max_files_per_pr` ≤ 20, `max_lines_per_pr` ≤ 1000,
  `max_candidates_shortlist` ≤ 20. Over-ceiling values are clamped down with a stderr
  note; nothing can raise them.
- `defaults.self_review` — `"agent-review"` (default) or `"triangulate"` for a fuller
  Phase-3 review.
- `repos.<absolute-path>.enabled` — set to `false` to opt a specific repo out entirely
  (the run stops immediately with a message; nothing else in this config applies).
- `repos.<absolute-path>.base_branch` — override the auto-resolved base branch.
- `repos.<absolute-path>.verify` — override the auto-resolved verification command
  list.
- `repos.<absolute-path>.coverage_command` — a coverage-report command for the
  `coverage` task's discovery tier 2.

## Usage

Open a Claude Code session in the repo you want improved and run `/improve`:

1. Preconditions and config are checked; a dirty tree, detached HEAD, shallow clone,
   unresolvable base branch, or `enabled:false` stops the run immediately.
2. The full verification command set runs once as a baseline; it must be fully green.
3. Cleanup and coverage candidates are discovered (zero Claude tokens), the ledger is
   subtracted, budgets are applied, and a shortlist is shown — over-budget candidates
   appear greyed-out with the exceeded budget named, not hidden. **You choose which
   candidates to run.**
4. For each chosen candidate: a branch is created, the edit is applied and committed,
   the same verification set re-runs plus task-specific checks, and a self-review pass
   runs on the diff. Any Critical/Major finding triggers one bounded fix attempt before
   the candidate is declined.
5. On success, the branch is pushed and a PR draft (title, body, verification evidence,
   self-review verdict) is shown. **You approve the draft** before the PR is actually
   created.
6. A final summary reports candidates seen/shipped/declined and any budget reached.

## Uninstall

```bash
./install.sh --uninstall
```

Removes the installed skill and hooks. Your `~/.claude/improve.config.json` and
`~/.claude/state/improve.json` are left in place (they are user data, not part of the
skill package) — remove them yourself if you want a clean slate.

## Scope / roadmap

Deferred for a later version, tracked in the design plan
(`docs/archive/review/improve-pipeline-plan.md`):

- Automatic triggers (session-start notices, cron) — manual invocation only for now.
- Multi-repo orchestration from a single session.
- Further improvement categories (implementing TODOs, performance, security patching,
  dependency upgrades).
- Repo-local config file — global config only for now.
- Automatic `settings.json` permission merging — suggested entries are printed
  instead.
- `triangulate` as the default self-review mode — available via config, not default.
- A run lockfile for concurrent invocations — unsupported for now; worst case is an
  extra PR, and every PR still requires human approval.
- Real coverage measurement for repos without any coverage tooling — heuristic
  untested-module detection only.
- This repo's own CI workflow — its own gate is running its bats suite directly.
- Windows support — Linux/macOS bash only.
- Upstreaming a base-branch override to the `pr-create` skill so this skill can go
  back to delegating PR creation to it instead of composing PRs internally.

## Contributing & security

- [CONTRIBUTING.md](CONTRIBUTING.md) — layout, test conventions, how to run the
  bats suite.
- [SECURITY.md](SECURITY.md) — the trust boundary, the sensitive-file guard and
  its filename-only limitation, and how to report a vulnerability.

## License

[MIT](LICENSE) © 2026 NOGUCHI Shoji
