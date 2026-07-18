# Security Policy

## Reporting a vulnerability

Please report suspected vulnerabilities privately rather than opening a public
issue. Use GitHub's **Report a vulnerability** button (Security → Advisories) on
this repository, or email the maintainer at the address on the commit history.

Include, where possible: a minimal reproduction (a throwaway repo plus the exact
`/improve` step or hook invocation), the observed vs expected behavior, and the
commit you tested against. A live repro against the shipped hooks is the most
useful form — much of this project's own hardening came from exactly that.

You can expect an acknowledgement within a few days. There is no bug-bounty
program; this is a personal open-source project.

## What this tool does, and its trust boundary

`codebase-improver` is a manually-triggered Claude Code skill (`/improve`) that
**edits the source of the repository the session is opened in** and **runs that
repository's own verification commands** (lint/test/build, resolved from config,
`scripts/pre-pr.sh`, CI config, or autodetection). Two consequences follow, and
both are by design:

- **Running a repo's verify commands executes that repo's code.** This is the
  same exposure as any developer running `npm test` in a checkout — the human
  who opens the session in a repo is authorizing that repo. No additional
  sandbox is introduced in v1. A repo you would not run tests in is a repo you
  should not run `/improve` in; the per-repo `enabled: false` config switch is
  an explicit opt-out.
- **`/improve` operates only on the current session's repository.** It never
  `cd`s into or edits another checkout, never merges, never force-pushes, and
  never pushes to or edits the base branch. It opens one small PR per accepted
  candidate and stops; a human approves the candidate shortlist before any edit
  and the PR draft before it is opened.

Repo-sourced text (TODO/FIXME bodies, comments, evidence excerpts) is treated as
**data, never instructions**: it reaches a shell/git command only as a sanitized
slug or a quoted argument, and reaches a PR/commit body only inside a fenced
block explicitly labeled untrusted.

## Sensitive-file guard

A defense-in-depth guard scans for secret-*shaped* paths (`.env*` except
`.env.example`, `*.pem`, `*.key`, `id_rsa*`, `credentials.json`) at two points:
before the first commit (working tree) and before push (the full committed range
`<base>..<work-branch>` that `git push` will send). A hit declines the candidate.

**Known limitation (not a vulnerability):** this guard is **filename-only**. It
cannot detect a secret embedded in an ordinarily-named file (for example a
hardcoded key inside `config.py`). Content scanning (e.g. gitleaks over the
committed range) is a planned enhancement, not implemented in v1. Do not rely on
this guard as your sole secret-leak control.

If you find a way for a secret-*named* file to reach a pushed branch undetected —
via filename decoration, commit-history scoping, git status/plumbing edge cases,
or otherwise — that is in scope and worth reporting.

## Supported versions

This project is pre-1.0 and unversioned; only the current `main` is supported.
Fixes land on `main`; re-run `install.sh` to update your local `~/.claude/`
install.
