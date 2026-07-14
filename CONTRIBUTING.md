# Contributing

Thanks for your interest. This is a personal open-source project; contributions
are welcome, especially security findings (see [SECURITY.md](SECURITY.md)) and
tests.

## Layout

```
skills/improve/     the /improve skill: SKILL.md (router), pipeline.md
                    (steps 0-8), tasks/{cleanup,coverage}.md
hooks/              improve-{state,verify,prescreen,rollback,render}.sh
tests/              one .bats suite per hook + fixtures/make-target-repo.sh
docs/archive/review/ the design plan and the full code-review history
install.sh          copies skills/ and hooks/ into ~/.claude/
```

## Prerequisites

- `bash`, `git`, `jq` (hard dependencies), and [`bats`](https://github.com/bats-core/bats-core)
  to run the tests.
- The hooks call a sibling toolkit installed globally at `~/.claude/`
  (`tri-tmpdir.sh`, `extract-ci-checks.sh`, `llm-commands.sh` (soft), and the
  `test-gen` / `agent-review` skills). The unit tests do **not** require it —
  they stub every external command via `tests/fixtures/make-target-repo.sh`.

## Running the tests

```bash
bats tests/
```

Every change must keep the full suite green. The suite is hermetic: it uses
`$BATS_TEST_TMPDIR`, the `IMPROVE_CONFIG` / `IMPROVE_STATE` / `IMPROVE_GATE_TIMEOUT`
env seams, and PATH-stubbed tools — it never reads or writes the real
`~/.claude/`.

## Conventions

**Hooks** (`hooks/*.sh`):

- `set -u`; a header-comment contract documenting every subcommand, the JSON /
  exit-code output shape, and the security invariants the hook upholds.
- `--json` output is a single JSON document on stdout, built via `jq --arg` /
  `--argjson` (never string interpolation into a jq program). Diagnostics go to
  stderr only.
- Read a git command's exit status **directly**, never through a pipe — a pipe's
  tail status masks a gate failure. Treat "git succeeded with empty output" as a
  potential fail-open, not proof of success.
- No `git reset --hard` / `git clean` / stash / force-push / `gh pr merge`
  anywhere in executable code (they are forbidden patterns).

**Tests** (`tests/*.bats`):

- Invoke the real hook as a subprocess (`run bash "$HOOK" ...`), not a
  reimplementation.
- Every guard/gate ships a **red fixture** proving it can fail, and asserts
  observable state (branch tips, `git status --porcelain`, JSON shape) — not just
  exit codes.
- If you find a bug, add the regression test in the same change and confirm it is
  red against the unfixed code before fixing.

**Behavior-preservation:** the `cleanup` task must never change observable
behavior; the `coverage` task must never touch production code. Changes to the
guards that enforce this need a corresponding red fixture.

## Process

Non-trivial changes in this repo were developed and reviewed with the
`triangulate` skill (contract-first plan → implementation → multi-expert review to
convergence). The design plan and the complete finding-by-finding review history
live under [`docs/archive/review/`](docs/archive/review/) — read the
`-code-review.md` there before touching the sensitive-file guard or the rollback
path; both have a long hardening history worth understanding first.

## Commit / PR

- Keep commits focused; write the message about *why*, not *what*.
- Ensure `bats tests/` is green and the working tree is clean before opening a PR.
