---
id: "ADR-001"
title: "Replace Trunk with moon-native linting"
status: "Proposed"
date: "2026-12-28"
binding: false
gate: null
documents_shipped: false
verified_in: []
supersedes: []
superseded_by: null
format: "madr"
topics:
  - linting
  - formatting
  - git hooks
  - ci
aliases:
  - trunk removal
  - moon lint tasks
components:
  - bin/lint
  - libs/lint
  - lint tasks
symbols: []
context_scope: "selective"
---

<!-- markdownlint-disable MD025 -->

# ADR-001 Replace Trunk with moon-native linting

## Status

Proposed, 2026-12-28.

## Status History

```yaml
status_history:
  - date: 2026-12-28
    status: Proposed
    changed_by: "User: mvgijssel"
    reason: Initial proposal
    changed_via: adr-kit
```

## Context and Problem Statement

The repository is a Moon 1.41.8 monorepo with about 95 projects under `apps/`, `libs/` and `third_party/`. CI already runs `moon ci` with sharding, affected detection and a remote cache. Linting and formatting ran outside that system. Trunk (`trunk check`, `trunk fmt`) was a separate required CI job named `Trunk Check`, and it owned the git hooks through `core.hooksPath`. Trunk did not use Moon's project graph, task cache or shards, so lint results were not cached per project and a lint change could not be reasoned about the way a build change can.

Moon's own guides for ESLint and Prettier recommend defining lint and format as tasks in `.moon/tasks/**`, inherited by every project. The root project guide describes the root project as a place for one-off and maintenance tasks, and warns that `**/*` inputs at the root are expensive.

Measured backlog with `trunk check --all --show-existing` before the change: only Vale had existing findings (3,625 findings in 350 files). One ruff finding existed and is fixed. All other tools were clean.

## Decision Drivers

* Lint results use the same graph, cache, affected detection and shards as every other check.
* A change to one tool's config re-runs only that tool.
* Hooks work in git worktrees, which the maintainer uses heavily.
* Every tool version is pinned, as the repository's dependency rules require.
* The existing Vale backlog does not block unrelated changes.
* Existing path exclusions stay in force.

## Considered Options

* Moon-native linting: one inherited task per tool, a root project for files outside any project, a shared runner, and tracked git hooks.
* A single repo-wide linting project.
* Per-project hand-written lint configs and tasks.
* Moon's own `vcs.hooks` and `syncHooks` for the git hooks.
* Fix the Vale backlog first, then enforce everywhere.
* Upgrade to Moon 2.x first.
* Keep Trunk.

## Decision Outcome

Chosen option: **moon-native linting**, because it puts linting into the system that already owns build, test, caching and CI, and it follows Moon's documented pattern.

The implementation, on branch `moon-native-linting`, has these parts:

1. One inherited task per tool in `.moon/tasks/tasks.yml`: `lint_black`, `lint_buildifier`, `lint_isort`, `lint_prettier`, `lint_ruff`, `lint_shellcheck`, `lint_taplo`, `lint_vale` and `lint_yamllint`. A config change re-runs only that tool. A local-only `format` task applies formatters.
2. A root project (`moon.yml` at the repository root, `root: .` in the workspace sources) with `inheritedTasks.include: []`. It runs the same tools plus `lint_actionlint` and `lint_renovate` over files that belong to no project: `bin/`, `.github/`, `.claude/`, `openspec/`, `docs/` and root files.
3. A shared runner, `bin/lint` (`libs/lint/lint.py`, standard-library Python on the Hermit `python3`). It selects a project's files per tool by extension and shebang. Inside a Moon task it skips files owned by a nested Moon project, read from Moon's workspace graph. It applies the path exclusions in `libs/lint/config.toml`, ported one to one from `.trunk/trunk.yaml`, and exits 0 when nothing matches. Each of the 2,813 lintable files is linted by exactly one project.
4. Tool configs moved from `.trunk/configs/` to the repository root (`ruff.toml`, `.shellcheckrc`, `.yamllint.yaml`, `.isort.cfg`), so editors and direct runs agree with CI.
5. Every tool is pinned in `bin/`. Hermit packages: actionlint 1.7.12, buildifier 8.2.1, ruff 0.14.14, shellcheck 0.11.0, taplo 0.10.0, vale 3.13.0. A uv project, `third_party/python-lint`: black 26.1.0, isort 7.0.0, yamllint 1.38.0, tree-sitter 0.25.2, tree-sitter-yaml 0.7.2, behind `bin/black`, `bin/isort` and `bin/yamllint`. pnpm tool projects: prettier 3.8.1 and renovate 42.92.4, behind `bin/prettier` and `bin/renovate-config-validator`.
6. Vale keeps Trunk's hold-the-line behavior. `lint_vale` reports only findings on lines added against the merge base with `origin/main`. `LINT_BASE` overrides the base and `LINT_ALL=1` shows every finding. Because the result depends on git state, `lint_vale` is never cached. Other tools report every finding.
7. Git hooks are tracked scripts in `libs/lint/git-hooks`. `pre-commit` runs `bin/lint fix --staged` and restages only fully staged files, then runs the adr-kit judge (`bin/adr-kit-pre-commit`). `commit-msg` runs `bin/commitlint`. `pre-push` runs the affected `lint_*` tasks against `main`. `.envrc` sets `core.hooksPath` to that relative path, which git resolves per worktree.
8. The separate "Trunk Check Runner" CI job is removed. Linting runs inside the existing `moon ci` jobs. Removing the required status on GitHub is a manual step for the repository owner.

### Confirmation

Run `moon run :lint_ruff --affected` and the other `lint_*` tasks locally and in `moon ci`. Run `moon run prose-lint:test` and the Bats tests under `libs/lint`. A commit that adds a Vale finding on a new line fails the `pre-commit` hook and the `lint_vale` task.

## Decision Contract

### Must

* Define each linter as one inherited task in `.moon/tasks/tasks.yml`, and run it through `bin/lint`.
* Pin every linter version in `bin/`, a uv lockfile or a pnpm lockfile.
* Keep tool configs at the repository root.
* Keep git hooks as tracked scripts in `libs/lint/git-hooks`, selected by `core.hooksPath` in `.envrc`.
* Keep Vale reporting only findings on added lines unless `LINT_ALL=1` is set.

### Must Not

* Reintroduce Trunk, `trunk check`, `trunk fmt`, or a `.trunk/` directory.
* Use Moon's `vcs.hooks` or `syncHooks` while Moon 1.41 fails in git worktrees.
* Add a repo-wide lint project with `**/*` inputs.
* Run unpinned linters through `npx` or `uvx`.

### Exceptions

* None.

### Verification

* `.moon/tasks/tasks.yml` and the root `moon.yml` define the lint tasks.
* `libs/lint/config.toml` holds the exclusions.
* `.github/workflows/test.yaml` runs `moon ci` and has no Trunk job.

## Consequences

### Positive

* Lint runs through Moon's cache, affected detection, sharding and remote cache.
* A config change re-runs only the matching tool.
* Hooks work in git worktrees.
* All linter versions are pinned and reproducible.
* The Vale backlog (3,625 findings) does not block unrelated changes.

### Negative

* A cold full run starts about 860 lint task invocations, taking about 70 seconds locally. Most exit at once because they have no matching files.
* `lint_vale` is never cached, because its result depends on the merge base.
* `renovate:build` is too large for the remote cache (bazel-remote on B2), so it cannot be cached remotely. `root:lint_renovate` has narrow inputs to limit the cost.
* Moon 1.41 cannot read back cached task targets for a project whose id starts with a digit. `libs/1password-operator-bootstrap` and `libs/1password-secrets` got letter-first Moon ids (`onepassword-*`).
* After merge, each checkout whose `core.hooksPath` still points at Trunk's directory is repointed only when direnv loads `.envrc`.
* The repository owns the runner, the exclusion list and the hook scripts, which Trunk previously maintained.

## Pros and Cons of the Options

### Moon-native linting

* Good, because it follows Moon's documented pattern and reuses the existing graph, cache and CI.
* Good, because one task per tool keeps cache invalidation narrow.
* Bad, because the repository maintains the runner and hooks.

### A single repo-wide linting project

* Good, because it is simple to define.
* Bad, because every change affects it, its cache invalidates on every commit, and it cannot shard. This contradicts Moon's guidance.

### Per-project hand-written lint configs and tasks

* Good, because each project controls its own rules.
* Bad, because configs drift across about 95 projects. Moon and Prettier guidance argues against project-level configs.

### Moon's own `vcs.hooks` and `syncHooks`

* Good, because hook installation is built in.
* Bad, because Moon 1.41 fails with `Failed to create <worktree>/.git/hooks: Not a directory` in git worktrees, where `.git` is a file. With `syncHooks: true`, every `moon run` in a worktree fails.

### Fix the Vale backlog first

* Good, because enforcement would be uniform.
* Bad, because 3,625 findings in 350 files is out of scope for this change. Hold-the-line behavior gives the same protection for new lines.

### Upgrade to Moon 2.x first

* Good, because it may remove some of the 1.41 workarounds.
* Bad, because it is a separate change with its own risk.

### Keep Trunk

* Good, because it needs no migration.
* Bad, because it stays outside the Moon graph, cache and shards, and runs as a second required CI job.

## Open Questions

- [ ] Remove the "Trunk Check" required status check in the GitHub branch protection settings after merge. Owner: repository administrator.

## Related Decisions

* None. This is the first ADR in the repository.

## References

* `.moon/tasks/tasks.yml`: inherited lint tasks.
* `libs/lint/lint.py`, `libs/lint/config.toml`, `libs/lint/git-hooks/`: runner, exclusions, hooks.
* `.envrc`: sets `core.hooksPath`.
* `CLAUDE.md`, section "Prose linting": Vale scope and exclusions.
* Moon documentation: ESLint and Prettier guides, root project guide, https://moonrepo.dev/docs.

## Enforcement

This decision has no machine-checkable code surface worth a declarative rule. Compliance is checked by the `lint_*` tasks and review of the task definitions, so the Enforcement block is omitted.
