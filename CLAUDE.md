# Development Guidelines for AI Assistants

## Project Structure

This Moon monorepo uses a **two-directory structure**. All code MUST go into one of these directories:

- **`apps/`**: Deployable applications, services, and environment-specific configurations (clusters, stacks)
- **`libs/`**: Reusable libraries, shared utilities, build tools, and external dependency wrappers

### Code Placement Rules

**DO NOT** place new code in `stacks/`, `services/`, `tools/`, `third_party/`, or any other top-level directory. These directories are deprecated and being migrated.

| If your code... | Place it in |
|-----------------|-------------|
| Is deployable independently | `apps/` |
| Has its own CI/CD pipeline | `apps/` |
| Is environment-specific (cluster config) | `apps/` |
| Is reusable across projects | `libs/` |
| Is a build tool or utility | `libs/` |
| Wraps an external dependency | `third_party/` |

## Core Commands

### Project Discovery
```bash
bin/help                      # Interactive help with real targets and descriptions
moon query projects           # List all projects
moon project <name>           # Show project details
moon query tasks              # List all tasks
```

### Common Operations
```bash
moon run <project>:build      # Build a project
moon run <project>:test       # Test a project
moon run :test --affected     # Test only affected projects
moon check --all              # Run build/test/lint on all projects
moon ci <base> <head>         # Run affected tasks in CI mode
```

## Code Quality Standards

- **Formatting & Linting**: Use `moon run :format` and the `lint_*` tasks before committing (see Linting)
- **Testing**: All projects include tests for TDD and AI performance
- **Environment Setup**: Use `direnv allow` to setup binary dependencies
- **Platform Detection**: Use `IS_MACOS` and `IS_LINUX` environment variables

### Linting

Moon runs every linter; there is no Trunk. Each project inherits one task per tool from
`.moon/tasks/tasks.yml`: `lint_black`, `lint_buildifier`, `lint_isort`, `lint_prettier`,
`lint_ruff`, `lint_shellcheck`, `lint_taplo`, `lint_vale` and `lint_yamllint`. The root project
(`moon.yml`) runs the same tasks, plus `lint_actionlint` and `lint_renovate`, over the files that
belong to no project: `bin/`, `.github/`, `.claude/`, `openspec/`, `docs/` and root files. CI
runs them through `moon ci` like any other task, so only affected projects are linted.

Every task calls `bin/lint` (`libs/lint/lint.py`), which selects the project's files for the
tool, skips files owned by a nested project, applies `libs/lint/config.toml`, and exits 0 when a
project has nothing to check. Tool configuration stays in each tool's own file at the root
(`.yamllint.yaml`, `.shellcheckrc`, `ruff.toml`, `.isort.cfg`, `.prettierrc`, `.prettierignore`,
`.vale.ini`). `libs/lint/config.toml` holds only path exclusions. `bin/` pins every tool.
Hermit packages provide actionlint, buildifier, ruff, shellcheck, taplo, and vale.
`third_party/python-lint` (uv) sits behind `bin/black`, `bin/isort`, and `bin/yamllint`, and pnpm
tool projects sit behind `bin/prettier` and `bin/renovate-config-validator`.

```bash
moon run :format                     # apply every formatter to every project (local only)
bin/lint fix path/to/file            # format specific files
moon run <project>:lint_yamllint     # one tool, one project
bin/lint check shellcheck bin        # one tool over explicit paths, outside moon
LINT_ALL=1 bin/lint check vale docs  # include the existing prose backlog
moon run lint:test prose-lint:test   # bats suites for bin/lint and the prose adapter
```

Git hooks live in `libs/lint/git-hooks`, and `.envrc` sets `core.hooksPath` to that relative path,
so every worktree uses its own copy. pre-commit formats the staged files and restages them, but
stops on a file that also has unstaged changes; it then runs the adr-kit judge through
`bin/adr-kit-pre-commit`, which is copied verbatim and excluded from every linter. commit-msg runs `bin/commitlint`. pre-push runs the
affected `lint_*` tasks against main. moon's own `vcs.hooks` is unused because moon 1.41 cannot
sync hooks in a git worktree.

### Prose linting

`lint_vale` runs Vale 3.13.0 with Google 0.6.3 at warning and error levels. `bin/lint` runs
`vale sync` whenever the `Packages` line in `.vale.ini` changes, so no global Vale installation
or populated style cache is needed.

Coverage:

- First-party `.md` and `.markdown` files, including `openspec/specs/`, active
  `openspec/changes/`, and `openspec/changes/archive/`. Markdown code fences and inline
  code stay excluded. OpenSpec requirement keywords and change-section headings have
  narrow syntax exceptions; their prose still receives checks. These exact syntax
  exceptions apply to Markdown by extension because Vale 3.13 matches ignore patterns
  by extension, not by source path.
- First-party `.py` comments and module, class, and function documentation strings,
  through Vale's native Python parser. Ordinary strings are not prose.
- Comments in `apps/**/*.yaml`, `apps/**/*.yml`, `libs/**/*.yaml`, and `libs/**/*.yml`,
  including Kubernetes manifests and Helm values. A pinned YAML grammar selects comment
  nodes, not scalar values. Quoted hashes and literal or folded block scalars are not prose.
- Helm template comments and YAML comments in those YAML paths beneath `templates/`,
  plus `apps/**/templates/*.{tpl,txt}` and `libs/**/templates/*.{tpl,txt}` at any depth.
  The adapter recognizes trimmed comment delimiters and masks template expressions before
  parsing YAML. It does not render charts or contact a cluster. Diagnostics retain source
  paths, lines, and columns.

The adapter checks static comments, not prose produced by template evaluation, embedded
scripts, or scalar values. It parses masked templates without validating rendered YAML;
unclosed template expressions or comments produce an error. Python parser support is
limited to the grammar bundled with the pinned Vale version. Bats fixtures exercise all
three comment formats through `bin/lint`, including the PiKVM deployment and Envoy template.

The global exclusions in `libs/lint/config.toml` apply to every tool. Vale also excludes `specs/`,
`third_party/`, downloaded `.vale/` styles, regression fixtures, dependency directories
(`node_modules/`, `vendor/`, `vendored/`, `charts/`, `.venv/`, `venv/`), build output (`dist/`,
`build/`), generated Python protobuf files, generated changelogs, and adr-kit's generated index
files. Generated assistant instructions in `.claude/commands/opsx/`, `.claude/commands/speckit.*.md`,
and `.claude/skills/openspec-*/` are excluded; OpenSpec specifications are not.
`openspec/config.yaml` is outside the YAML scope.
Use `bin/lint` rather than a recursive direct Vale invocation to retain these path exclusions.

Existing findings, about 3,600, remain a backlog. `lint_vale` reports only findings on lines
the change adds against its merge base with `origin/main` (or `LINT_BASE`), so it is never
cached; the other tools have no backlog and report every finding. Google spelling is off; no
dictionary is configured. The `Packages` and `BasedOnStyles` settings in `.vale.ini` support a
later, separately pinned ai-tells rollout. ai-tells is not enabled now.

## File Creation Policy

- **ALWAYS** prefer editing existing files over creating new ones
- **NEVER** create files unless absolutely necessary for the goal
- **NEVER** proactively create documentation files (*.md) or README files
- Only create documentation when explicitly requested

## Technology Stack

- **Build**: Moon monorepo orchestration (https://moonrepo.dev)
- **Infrastructure**: Talos Linux, Kubernetes
- **Automation**: Home Assistant, ESPHome, pyinfra
- **Quality**: moon `lint_*` tasks via `bin/lint`: black, isort, ruff, shellcheck, yamllint, prettier, taplo, buildifier, vale, actionlint, renovate

## Moon Concepts

- **Tasks**: Defined in `moon.yml` files in each project, or globally in `.moon/tasks/`
- **Caching**: Automatic content-based caching - repeated runs are instant
- **Dependencies**: Use `deps: ['^:build']` to depend on upstream project builds
- **CI Mode**: `moon ci <base> <head>` detects and runs only affected tasks
- **Sharding**: Use `--shard current/total` for parallel CI execution

## Best Practices

### Dependency Management
All external dependencies MUST be pinned to specific versions to prevent security vulnerabilities and unexpected behavior changes:
- **npm/yarn**: Use exact versions (e.g., `"lodash": "4.17.21"` not `"lodash": "^4.17.21"`)
- **Python**: Pin to exact versions in requirements.txt (e.g., `mkdocs==1.6.1`)
- **Docker**: Use specific tags (e.g., `python:3.12.8-slim` not `python:3.12-slim` or `python:latest`)
- **Terraform**: Pin provider versions (e.g., `version = "2.11.0"` not `version = "~> 2.11"`)
- **GitHub Actions**: Use commit SHAs or exact tags (e.g., `actions/checkout@v4` or `actions/checkout@b4ffde65f46336ab88eb53be808477a3936bae11`)
- **Go modules**: Use specific versions in go.mod
- **Helm charts**: Pin chart versions in Chart.yaml

**NEVER** use tools that run unpinned packages:
- **`npx`**: Fetches and runs the latest version of packages without version control
- **`uvx`**: Same issue - runs packages without pinning versions

Instead, install dependencies explicitly with pinned versions, then run them directly.

This ensures reproducible builds, prevents security vulnerabilities from compromised package updates, and avoids unexpected breaking changes. Use Renovatebot for automated dependency updates.

### Platform Detection
Use consistent environment variables:
- Chezmoi templates: `{{ if eq (env "IS_MACOS") "true" }}`
- Goss tests: `skip: {{.Env.IS_MACOS}}`
- Shell scripts: `if [ "$IS_MACOS" = "true" ]; then`

### Kubernetes Naming
Format: `<kind>-<name>.yaml` (e.g., `deployment-app.yaml`, `service-app.yaml`)

### kind (Kubernetes in Docker) Configuration
When creating kind clusters in Coder workspaces (docker-in-docker environment), **ALWAYS** use the native snapshotter instead of overlayfs to avoid overlay filesystem mount errors:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".containerd]
    snapshotter = "native"
nodes:
- role: control-plane
```
**Why**: The default overlayfs snapshotter fails in docker-in-docker with error:
```
failed to mount rootfs component: ... fstype: overlay, ... data: "...,index=off", err: invalid argument
```
The native snapshotter avoids this by using simple directory copies instead of overlay mounts.
**DO NOT** use `extraMounts` or `type: DirectoryOrCreate` - these don't solve the overlay issue and the `type` field is invalid in kind v1alpha4.

### Terraform Best Practices
Use `postconditions` in `data` resources to validate their state:
```hcl
data "aws_instance" "example" {
  instance_id = "i-1234567890abcdef0"

  lifecycle {
    postcondition {
      condition     = self.state == "running"
      error_message = "Instance must be running"
    }
  }
}
```

### Releases
Releases are managed via project-specific release tasks. Artifacts are automatically published to GitHub as part of the release process.

#### Commit messages are load-bearing

Version decisions are **derived** from conventional-commit types, so a wrongly-typed subject does
not merely read badly — it silently ships nothing. `commitlint.config.js` is therefore enforced
twice, and the split is not redundancy:

- **locally**, by the `commit-msg` hook in `libs/lint/git-hooks`, on each commit as it is written
- **in CI**, by the `Commit Convention` job, on the **pull request title**

The CI half is the one that matters. This repo allows **squash merges only** and
`squash_merge_commit_title` is `PR_TITLE`, so a branch's individual commit messages never enter
`main`'s history — the PR title becomes the conventional commit release-please reads. Retitling a
PR re-runs the check.

**OpenBao plugins (`libs/openbao-netbird-plugin`, `libs/openbao-cloudflare-plugin`)** are the
onboarded packages. One workflow, in a fixed order, and the ordering is load-bearing. The
release RECORD must exist before anything can attach an asset to it:

| Workflow | Trigger | Owns |
|---|---|---|
| `.github/workflows/release.yaml` | `push: main` + nightly | version decisions (`version.txt`, CHANGELOG, tag, GitHub Release), then publishing the artifacts and proposing the consumer pins |

Merge-to-published, end to end:

1. A `fix:` or `feat:` commit touching a plugin directory lands on `main`. release-please routes
   it to a package by **file path**, not by the scope in the subject, and opens **one** release
   PR covering both packages at independent versions.
2. A human merges the release PR. That writes `libs/<plugin>/version.txt` and cuts a
   `<component>@<version>` tag.
3. The same workflow then runs `moon run :publish --query "tag=publish"` — selected by **tag**, so
   there is no list to maintain; a project opts in with `tags: [publish]` and defines its own
   `publish` task. There is no shared tag task, because the three targets do genuinely different
   things: two push a multi-arch image to ghcr, while `libs/haos-image` attaches a decompressed
   disk image to a GitHub release. Each plugin's `publish.sh` reads its `version.txt` — there
   is **no fallback version** — and probes the registry via `bin/registry-tag-exists`, which
   answers in **three** states: present → skip; an explicit `http 404` → publish; **anything
   else → fail**. A probe that fails for an unrelated reason is never read as permission to
   push, because re-pushing a live tag changes its digest and silently invalidates the checksums
   pinned downstream.
   Each plugin's `build` runs the **production** `docker buildx build` and emits two things its
   `publish` consumes: the multi-arch **OCI layout** that gets transferred to ghcr with
   `regctl image import`. It is never rebuilt, because a rebuild can differ and the pinned checksum
   would then describe bytes nobody published. Plus the **per-arch plugin checksum**, copied out of the
   image it just built. That is why the checksum can be trusted: it describes the artifact that
   actually ships.
4. `moon run release:self_upgrade` then **opens a pull request** carrying every consumer's pins
   in **one** commit, as `vgijssel-bot`. It writes nothing itself: it `deps` on a `self_upgrade`
   task per consuming app — `secret:self_upgrade` for the init-container image tags and the
   matching `plugins.<name>.{version,sha256}`, `smarthome:self_upgrade` for the HAOS image's
   derived name plus its `url` and `checksum`, across both of that app's bundles, and commits
   whatever they left in the worktree. Adding a consumer is a
   script plus one `deps` line; the release tooling learns nothing about it. Those values are
   **bot-written**; hand edits are overwritten.
5. **A human merges that PR**, and that is what makes the new plugin the deployed state. It is a
   PR and not a push to `main` because this is the only point at which the newly published
   plugin is validated against the apps that deploy it.

Things that look like bugs and are not:

- **The publish step reads none of release-please's outputs**, even though it now sits in the
  same job. release-please is a label state
  machine, so on a re-run `releases_created` is false and `paths_released` empty; a workflow
  gated on them goes green having published nothing. Publishing instead converges against the
  registry, which is what makes re-running the whole workflow — and the nightly schedule —
  correct.
- **`self_upgrade` reuses one fixed branch** (`chore/artifact-pins`) and compares *trees*,
  not commits. Publishing runs on every push to `main` and nightly, so opening a fresh PR each
  time would accumulate them; instead there is always at most one, always describing the newest
  publish. Closing it unmerged is fine — the next run re-opens it.
- **The checksum is a values entry, not a literal in the Workspace.** `openbao-config` is a local
  Helm chart for exactly that reason: a `plugin_sha256` buried in the inline Terraform could only
  be changed by textual substitution, which is unsafe for both a human and Renovate.
- **Renovate tracks the plugin `version` but never the `sha256`.** It knows registry manifest
  digests, not the checksum of a file *inside* an image, so pointed at both it would move the tag
  and strand the checksum. Its manager here exists only to surface a published version that has
  not been pinned yet.
- **A new HAOS artifact RENAMES the image, and its predecessor is then kept forever.** A
  `VirtualMachineImage` has an immutable `spec.url`, so rewriting that under an unchanged
  `metadata.name` is an illegal patch rather than an upgrade, and that is what wedged the guest in
  `ErrApplied` for five days. `smarthome:self_upgrade` therefore derives `metadata.name` from the
  `url` and the `checksum`, so a new artifact arrives as a SIBLING and immutability is never
  tested. The superseded object carries `helm.sh/resource-policy: keep` because Longhorn answers
  `BackingImage is immutable` for the volume layered on it, and its only merge operation is an
  export into yet another backing image, so the old image has to outlive that volume and gets
  deleted by hand. Nothing moves a RUNNING guest onto the new image either: the annotation naming
  it is inert once the boot PVC exists, and Home Assistant OS updates itself over RAUC A/B slots.
  The pin describes the next cold start, which is why bumping it is a deliberate act and Renovate
  only ever touches `libs/haos-image/moon.yml`.
- **Changing a plugin's `src/` with no version bump publishes nothing.** Versions are
  immutable; the conventional-commit type is what ships a change. `renovate.json` types
  dependency updates in these two directories as `fix` for exactly this reason — otherwise an
  alpine CVE bump would change the image but produce no version, and the guard would then
  correctly refuse to re-push.

To check a config change before trusting it in CI:

```bash
bin/release-please release-pr --repo-url=vgijssel/setup --target-branch=<branch> \
  --token="$(gh auth token)" --dry-run
moon run release:test                 # bats over both bin/ scripts; no network, no docker
moon run release:self_upgrade_check   # assert the committed pins agree across both bundles
moon run smarthome:self_upgrade       # re-derive the HAOS image name from its url and checksum
bin/openbao-plugin-pin                # write the pins into both values files (no git)
SELF_UPGRADE_DRY_RUN=1 moon run release:self_upgrade   # commit locally, never push or call gh
printf 'feat(x): y' | bin/commitlint  # the same rules CI applies to a PR title
```

<!-- ADR-KIT CLAUDE START -->
## ADR Kit

Read `.adr-kit/ADR-guide.md` before architectural changes. Architecture decisions live in `docs/adr/`. Use `/adr-kit:context` before implementation, `/adr-kit:adr` for new decisions, and `/adr-kit:judge` before commit.
<!-- ADR-KIT CLAUDE END -->
