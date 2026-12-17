---
description: Use when adding validation scripts, hooks, CI, Godot tests, fixtures, or generated-file checks.
triggers: test, ci, github actions, hook, pre-commit, lint, generated, fixture
category: Testing
---

# Testing And Automation

## Trigger

Use this skill for repository automation, generated files, hooks, CI workflows,
and future Godot test setup.

## Current Harness Checks

The LLM harness is validated with:

```powershell
pwsh -NoProfile -File scripts/generate-llm-index.ps1 -Check
pwsh -NoProfile -File scripts/lint-llm.ps1
pwsh -NoProfile -File scripts/test-llm-harness.ps1
```

Or run all three plus the staged-generated-files check via the single hook
entry point used by `.githooks/pre-commit` and CI:

```powershell
pwsh -NoProfile -File scripts/run-llm-hooks.ps1 -Mode Full
```

These checks enforce:

- `.llm` Markdown and known pointer file line counts at or below 300 lines.
- Metadata presence for `.llm` Markdown files except generated
  `.llm/index.md`.
- Vendor pointer files referencing `.llm/context.md`.
- Generated `.llm/index.md` and context index freshness.
- Frontmatter parsing edge cases (closed vs unclosed fences, quoted values,
  case-insensitive keys, blank lines, and UTF-8 BOMs) covered by
  `scripts/test-llm-harness.ps1`.
- Generator and linter both import the shared
  `scripts/lib/LlmHarness.psm1` module instead of redefining helpers.
- Pre-commit hook detects untracked generated files in addition to unstaged
  modifications, so a fresh-from-generator file cannot slip through; the
  porcelain index/worktree columns are parsed separately, so staged-only
  changes need no worktree staging while untracked or worktree-dirty do.
- Local hook entry points pass `-AutoFix`; CI and `agent-check.ps1` pass
  `-NoAutoFix`. `-SkipStagedCheck` means an outer wrapper validates content
  outside the local staging flow, not that Git lacks an index.
- `PreCommit` and `AgentFast` are fast modes: no behavioral subprocess tests,
  no generator/linter child `pwsh`, and staged-aware scoping for ordinary
  commits. Tooling changes use in-process PowerShell parse/static guards;
  `Full` and `CI` keep the exhaustive sandbox coverage.
- Where the full self-test suite runs, it runs as concurrent shards
  (issue #132): `-SkipBehavioralTests` (in-process tests) plus
  `-OnlyBehavioralTests` (pwsh-forking tests), which itself splits
  round-robin into two passes via `-BehavioralSubshard k
-BehavioralSubshardCount 2` (requires `-OnlyBehavioralTests`; the union
  of the passes is exactly the behavioral subset). The llm-harness
  workflow runs preflight and the core shard in one job, plus each
  behavioral pass in its own dedicated job (issue #145: fork-heavy tests
  saturate one runner); Mode Full runs the same three shards as concurrent
  child processes. The union of
  the shards is exactly the full suite; the behavioral flag wins over
  `LLM_HARNESS_SKIP_BEHAVIORAL_TESTS`
  so a shard can never pass vacuously. Recursion rule: the runner's
  self-tests stage treats `LLM_HARNESS_SKIP_BEHAVIORAL_TESTS=1` as the
  "I am a suite-spawned child" signature and then runs only the core shard,
  so a behavioral test exercising Mode Full cannot fork-bomb through the
  sharded stage. Keep suite temp trees under
  `[System.IO.Path]::GetTempPath()`, not the repo: devcontainer bind mounts
  make small-file-heavy tests an order of magnitude slower (the fake-npm
  migration matrix measured 36.6 s on the repo mount vs 3.4 s on tmp), and
  stray-creating tests must run against `New-HookBehaviorSandbox` copies so
  concurrent shards never observe each other's transients in the real tree.
- Stray artifact detection is single-sourced through
  `Get-LlmStagingArtifacts` (tracked + non-ignored) and
  `Get-LlmStrayWorkingTreeArtifacts` (includes gitignored junk like
  `*.tmp`, `*.swp`, `.DS_Store`); both default to `Get-LlmDefaultStrayPatterns`
  and the hook runner's `-AutoFix` uses the broader scan.
- Tracked shebang scripts are checked at byte level and by `git check-attr`
  so PowerShell hook/reference scripts that can run directly on Unix stay LF.
- POSIX hook bootstraps must create a private temp directory with `mktemp -d`
  and run a fixed `bootstrap.ps1` inside it. Do not use predictable `/tmp`
  fallback paths or BSD/macOS `mktemp -t ...ps1` patterns that can produce a
  non-`.ps1` suffix.
- `scripts/preflight.ps1` parse-checks itself first, then every tracked
  `.ps1`/`.psm1`/`.psd1`. `-AutoFix` recovers from the index/staged copy
  first, then falls back to `git checkout HEAD -- <path>` after writing
  backups below `git rev-parse --git-path preflight-recovery`. Worktree
  behavioral tests cover both worktree and staged/index backups so `.git` is
  never assumed to be a directory and HEAD fallback cannot silently discard
  staged WIP. `run-llm-hooks.ps1 -Mode Full`, CI, and `agent-check.ps1 -Full`
  execute it before downstream tools; fast modes use the in-process
  parse/static guards above instead of spawning preflight.
- `.claude/settings.json` runs `.claude/hooks/parse-check-powershell.ps1`
  on every PowerShell write/edit so a stale-buffer corruption surfaces
  in the agent's tool_result on the next turn (exit 2 + JSON reason),
  not at commit time; the `Stop` hook re-runs preflight.
- `scripts/validate-github-config.py` validates `.github/workflows/*.yml`
  and `.github/dependabot.yml` without network calls. It self-tests duplicate
  YAML-key rejection, preserves GitHub's `on:` key, rejects
  `gh api --slurp` with `--jq`, parses the Dependabot auto-merge
  Python script, rejects CRLF shebangs there, checks workflow-name/required-check
  drift, and rejects `groups` or `multi-ecosystem-group` under the
  `devcontainers` Dependabot updater because grouped scans have been
  unreliable for that ecosystem. In `PreCommit`, `run-llm-hooks.ps1` validates
  a staged-index snapshot so unstaged worktree fixes cannot mask bad staged
  GitHub config.

## Current Runtime Checks

Runtime protocol code is validated separately from the LLM harness:

```bash
python3 -E scripts/run-runtime-checks.py all
```

GitHub workflow and Dependabot policy checks are part of the LLM harness.
After editing `.github/**`, `scripts/dependabot-auto-merge.py`, or
`scripts/validate-github-config.py`, run:

```bash
python -m pip install -r requirements-automation.txt
python scripts/validate-github-config.py --self-test
python scripts/validate-github-config.py --repo-root .
```

`.github/workflows/ci.yml` is the runtime workflow. Keep Godot/protocol steps
there rather than in `llm-harness.yml` so the LLM fast-path budget remains
isolated.

Slow workflows stay off the fast gate: `web-export-smoke.yml` (import, export
the Web preset, assert `index.html`+`index.wasm`, browser checklist) and
`protocol-sync.yml` (fails when upstream moves past the pinned fixture SHAs)
run on a weekly cron + `workflow_dispatch` only - never on push/PR. Third-party
actions are pinned to commit SHAs; `actions/*` may stay on major tags. The
release flow is dispatch-only and documented in
`.llm/skills/asset-library-release.md`.

`scripts/run-runtime-checks.py` prepares `HOME` and `.venv-ci` for local and CI
checks. The shell launcher remains for existing callers. The dispatcher exposes
`private-helpers`, `format`, `lint`, `prettier`, `markdownlint`, `godot`,
`all`, `changed`, and `smoke` subcommands so CI can keep separate step names
without drifting from local reproduction commands. `all` runs the static
checks, the Prettier and markdownlint checks, and the godot suites
concurrently - the gate wall is the slower half, not the sum.
Opt-in Steam lanes, never part of `all`: `steam-ext` (issue #317) pins
Godot 4.4.1 + GodotSteam 4.21 GDExtension in fresh copies and runs the
groundwork plus every suite with it; `steam-drill` (issue #318) runs the
live-drill checklist loopback (#315), pending live without a Steam seat.
`run-runtime-godot.py native-ext LIBRARY` (issue #601) installs a built
zstd_stream GDExtension in fresh copies; `SF_EXPECT_NATIVE=1` fails a no-load.
`check-server-interop.py [--native LIBRARY]` (#600, #601): pinned 0.16.3 drill.
The `godot` subcommand accepts suite names (`protocol transport
client binary reconnect demo_boot p2p_boot`); one explicit suite runs warm
in-tree against the live `.godot` cache for fast local iteration, while
no-argument and multi-suite runs extract a tree archive built once per
invocation into fresh temporary projects and clone a warm `.godot` import
cache snapshot into each, so local boots skip the cold reimport (~1.3 s ->
~0.3 s). `SF_COLD=1` forces the CI-identical cold import - keep it honest
before pushing: a warm cache can mask cold-cache-only failures (global
`class_name` registration) that a clean CI checkout would surface; the
pre-push contract stays `all` with `SF_COLD` unset on machines that have a
warm cache. CI checkouts have no `.godot`, so CI boots are unchanged.

The `changed` subcommand is the agent fast loop (issue #117): it checks only
what the dirty tree can affect. Test `.gd` files map to the suites whose
runners transitively preload them (BFS over the runners' `res://` preload
strings - no hand-maintained map to drift), scoped static checks run over the
changed files only (the ~2 s analyzer self-test stays a CI/full-gate guard),
and production-side edits escalate to the full gate loudly. Prettier-covered
edits (`.md`, `.json`, `.yml`, ...) route to the shared Prettier check so the
fast loop catches the Prettier half of CI's Source formatting job
(issue #275); the suffix list imports from `scripts/check-source.py`, so the
checker owns the scope and the router cannot drift. Markdown and markdownlint config
edits route to the markdownlint check (issue #295) - CI's Docs Validation lint job with
the same `**/*.md` glob; the pin tracks the version bundled by `markdownlint-cli2-action`.
The full gate remains the pre-push contract; `changed` only narrows the inner loop.

Deletion rule (Bugbot round on PR #116): a path collected in one phase and
consumed in another must be re-validated at the consumption boundary - deletions and renames are the classic divergence. `changed` therefore still
maps deleted helpers to their suites (the runner's stale preload keeps the
suite honestly red) but drops them from the static file list, and an empty
static list is a no-op (never fall back to a whole-tree sweep). The same
class was checked and is already safe elsewhere: `run-runtime-godot.py` filters
deleted files out of the tar manifest, the analyzer reports missing paths
legibly (exit 2), the sh shim and pwsh predicates match names only, and the
cold-copy tar errors stay loud by design.

Scope-drift rule (Bugbot rounds on PR #133): when a CI job and a local fast
loop validate the same surface, the file scope must live in exactly one
place. `changed` only classifies whether docs changed; what gets scanned is
the checker's own scope, derived from git (`scripts/check-docs-style.py
--changed`). Re-encoding that scope in shell patterns produced three real
misses in one round: `llms.txt` skipped, untracked new docs skipped, and a
trigger file (the markdownlint config) handed to the scanner, which failed
on its own pre-existing characters. Related traps, same round: `git
ls-files`/`git diff` paths are relative to the invocation directory, so
anything deriving paths from git porcelain must pin `cwd` to the repo root
and ask for root-relative names (`-z --full-name`); and `-z` vs newline
termination is load-bearing - splitting newline output on NUL merges entries
and every suffix test fails.

Cache-stamp rule (same rounds): a cached skip-the-install decision must
carry the identity of what it certifies. The Playwright system-deps stamps
live in the shared composite action
(`.github/actions/playwright-chromium`, issue #137; consumed by
docs-validation.yml and web-export-smoke.yml). They store runner image +
Playwright version, live inside the cached directory they vouch for, and
are neither trusted nor written when the image version is unknown, so
self-hosted runners cannot pin stale state across image refreshes.

Docs policy checks (`scripts/check-docs-style.py`): tracked `*.md` plus
`llms.txt` must be ASCII with no contrast/filler prose patterns. Pattern
checks skip fenced code blocks; an inline `<!-- sf-allow:non-ascii -->`
marker suppresses every check on its own line. CI runs it arg-less (whole
tree) in the docs markdownlint job; the local `changed` loop runs it with
`--changed` (dirty docs only).

Link-check gate (issue #352): `docs-validation.yml` `link-check` runs lychee
with `fail: false` and a JSON report; `scripts/check-link-report.py` applies
the policy. A 5xx from github.com is indeterminate - warned and re-checked
on the next run - because the status says nothing about the URL; 4xx,
timeouts, network errors, and other hosts stay strict. Known residual: an
episode that also 5xxs other GitHub hosts (e.g. raw.githubusercontent.com)
still hard-fails; widen the host list only after such an episode is
measured. The script also replaces guarantees JSON mode loses: zero checked
links fails (the action's failIfEmpty grep matches markdown output only),
and per-file entries must reconcile with the summary totals so a lychee
schema change fails loudly.

A GDScript runtime error aborts only the running function - a green suite
whose test died mid-way is a vacuous pass (issue 104). Two nets close the
class: every test function ends with the owner's `_done()` and is driven
through `tests/completion_guard.gd` (`drive` flags a test that never
completed, `check_registration` flags a `_test_` method missing from the case
list, and `self_check` pins the mechanism in each SceneTree runner), and the
Godot runner fails any output containing `SCRIPT ERROR`, which also
covers helper aborts a test could survive. Keep wrong-type assignments and
dynamic calls on possibly-wrong object types out of test middles; assert the
object type (`is`) before driving it, and never let a helper construct a real
engine transport/socket inside a fake-only gate.

Cold copies use one archive over a NUL-delimited `git ls-files -z` manifest,
then extract into separate suite projects. `run-runtime-godot.py` filters
deleted paths before tarring, because tar can warn and continue after a
missing file. It trusts an archive or warm cache snapshot only after its
producer exits successfully; each worker falls back to its own copy when
archive preparation fails. Gate on exit status, not captured stderr text.

The `smoke` subcommand is opt-in (never part of `all`) and runs
`tests/smoke/run_websocket_smoke.gd`: a local RFC 6455 server
(`tests/smoke/ws_test_server.gd`) in a `SceneTree` `_process` loop exercising
the real `SFWebSocketTransport` open/echo/close paths and a refused dial;
timeouts plus a watchdog keep a broken phase loud instead of hanging.

`scripts/check-gdscript-private-helpers.py` uses gdtoolkit's parser and treats
public methods, constructors, Godot callbacks, and `_on_*` handlers as
reachability roots. It catches dead private helper chains such as leftover
wrapper scaffolding while keeping public addon APIs out of repo-local
dead-code pruning. It also rejects references to a script's own `class_name`
through `ClassName.` because ignored Godot global class caches can mask those
references locally and fail in fresh CI clones. Suppress an intentional
reflection-only private helper only with a local
`# gdscript-private-helper: allow _helper_name` comment on the helper
definition line or immediately above it. The check does not treat
`call_group`/`call_group_flags` as local reachability because group membership
is runtime state; use the local allow comment for intentional group-only
private handlers.

## Performance Guardrails

- CI measures the non-mutating fast path and fails if median runtime exceeds
  5000ms.
- Keep expensive sandbox tests tagged `-Behavioral` so fast modes can skip
  them deterministically.
- Any new broad Git scan or repeated full-file read in a pre-commit path needs
  a measured budget and a static self-test that prevents accidental drift.
- Devcontainer setup must not fork a subprocess per item (the measured
  fork tax made the seed-config test 15.1s and the npm installer test 6.9s);
  parse once per run and emit a report (`seed-mcp-config.py` `check_json_configs`,
  `install-agent-tools.py` `refresh_versions`, issue #145).
- `scripts/check-asset-archive.py` pins the Asset Library archive surface to an
  explicit allow-list via real `git archive HEAD` output (issue #158); extend
  `REQUIRED_ARCHIVE_ENTRIES` only for user-facing asset content.

## Generated Files

Never hand-edit `.llm/index.md` or the generated section in
`.llm/context.md`; regenerate after adding, deleting, or renaming any
`.llm/**/*.md` file (non-Markdown `.llm` files are not indexed).

## Godot Test Policy

Prefer small deterministic suites before broad integration tests: fixtures
pin upstream paths/commits (`.llm/research/protocol-fixtures.md`); fake
transports precede live network tests; the browser-export checklist covers
HTTPS, `wss://`, and `Origin`. Godot 3 tests stay deferred
(`.llm/research/godot-targets.md`).
