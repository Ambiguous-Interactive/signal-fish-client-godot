---
description: Central AI context for Signal Fish Godot client work.
triggers: agent, llm, context, godot, signal fish, client, runtime client, SignalFishClient, connect, connection, Godot 3, Godot 4, browser export, protocol fixture
category: Core
---

# Signal Fish Godot Client AI Context

This repository contains Godot bindings for the Signal Fish protocol. Treat
this file as the canonical AI context; vendor-specific agent files should only
point here unless a tool requires a tiny wrapper format.

## Project Intent

- Build a GDScript-first Signal Fish client for Godot 4.x; Godot 3.6 is
  deferred (see `.llm/research/godot-targets.md`).
- Prioritize Godot 4 and web exports, where C# is not available.
- Keep protocol behavior aligned with:
  - <https://github.com/Ambiguous-Interactive/signal-fish-cloud>
  - <https://github.com/Ambiguous-Interactive/signal-fish-server>
  - <https://github.com/Ambiguous-Interactive/signal-fish-client-rust>
- Keep AI-facing context concise; split Markdown details into `.llm/skills`,
  `.llm/code-samples`, and `.llm/research`.

## Working Rules

- Read this file, then open only the matching skill or reference files.
- Keep `main` a pure mirror of `origin/main`: work on a branch, PR it, and
  after each squash merge resync with
  `git fetch origin && git reset --hard origin/main`. Squash merges rewrite
  history, so parked local commits force recurring merge conflicts.
- One milestone per session (about one hour): finish its PR, checks,
  progress log, merge, and main sync, then end. The green-PR merge contract
  (merge a fully green PR, then resync): `.llm/skills/architectural-planning.md`.
- Keep `.llm` Markdown files and known pointer files at or below 300 lines.
- Add `description`, `triggers`, and `category` frontmatter to every `.llm` Markdown file except generated `.llm/index.md`; update generated indexes after any add, remove, or rename.
- Prefer Godot-native APIs and GDScript examples over C# assumptions.
- Keep web export constraints visible in networking, crypto, threading, file-system decisions.
- Do not invent protocol details. Anchor concrete wire, auth, and reconnect
  semantics to upstream paths and commits before runtime implementation.
- Never file issues on, or comment on, GitHub repos outside the
  Ambiguous-Interactive org. Track upstream needs and findings in this
  repo's issues or `.llm` notes instead, with links.
- GitHub write boundaries (org-only repos, outside-people pause, explicit
  user authorization, LLM disclosure): `.llm/skills/github-boundary.md`.
- After editing any `.ps1`, `.psm1`, `.psd1`, or `.llm/**` file, run
  `pwsh -NoProfile -File scripts/agent-check.ps1` and resolve every reported
  issue before continuing or proposing a commit. This runs a fast subset of
  pre-commit and CI validation; local runs give fast in-loop feedback.
- Keep user-facing copy (commits, PRs, changelogs, docs, code comments)
  extremely short, simple, and to the point (STE style). Omit internal-only
  detail; changelogs list user-relevant changes only.
- Docs (tracked Markdown + `llms.txt`) stay ASCII-only; `scripts/check-docs-style.py` enforces this (CI + `changed`).
- Keep code comments minimal: only non-inferable rationale (upstream/issue
  citations, behavioral "why"); no internal-helper comments; `##` API docs.
- Keep `PLAN.md` going-forward only: in-progress items, next work, open
  questions, and the definition of done. When an item ships, record it in
  the local `progress/session-NNN-*.md` note (git-ignored) and delete it
  from `PLAN.md` in the same session. Durable rules and context belong in
  `.llm/skills` and `.llm/research`; `PLAN.md` links to them instead of
  copying. Never append session summaries or completed checklists to
  `PLAN.md` (see `.llm/skills/architectural-planning.md`, "Plan File Hygiene").

## Locked Decisions

| # | Decision | Choice |
|---|---|---|
| 1 | Implementation | The addon stays pure GDScript and fully works without native code, and an OPTIONAL Rust GDExtension (`native/`) adds native zstd_stream; owner decision 2026-12-15 (signal-fish-server #2051). No C#. The Rust client is the behavioral reference; the wire protocol is re-implemented in GDScript (zero compilation, web-export + drag-drop Asset Library friendly for the base addon). |
| 2 | Public API | Rich, typed, idiomatic API mirroring the Rust client: per-message methods + one snake_case signal per event, typed payload objects - not a thin `send_message(Dictionary)`. |
| 3 | v1 scope | Everything: core + authority + spectators + reconnection/replay + MessagePack binary game data + an optional WebRTC P2P helper. |
| 4 | Test framework | Deterministic custom `SceneTree` runners (`godot --headless --script`) with byte-pinned fixtures, injected clocks, and fake transports; no gdUnit4 (extra dependency + async harness without added coverage). |
| 5 | Engine target | Godot 4 only. Godot 3.6 evaluated and deferred (2026-10-06, `.llm/research/godot-targets.md`). |

Hard constraint: the `.llm/` + PowerShell harness and `llm-harness.yml` CI
stay green and untouched; runtime code lives outside the harness's path scope
(`.llm/skills/agent-harness.md`).

## Runtime Implementation Checklist

Before coding the first runtime client:

- Start with `.llm/skills/architectural-planning.md` for public API, state,
  boundaries, and verification shape.
- Use `.llm/skills/signal-fish-protocol.md` before defining wire messages,
  auth, reconnect, close, or error semantics.
- Use `.llm/skills/godot-gdscript.md` for `SignalFishClient`, signals, addon
  layout, and GDScript API shape.
- Use `.llm/skills/godot-transport.md` for `WebSocketPeer`, polling, close
  handling, backpressure, and transport adapter boundaries.
- Use `.llm/skills/web-export.md` for browser export, `Origin`, mixed-content,
  storage, and TLS constraints.
- Use `.llm/skills/testing-automation.md` for protocol fixtures, fake transport
  tests, smoke checks, generated files, and CI.
- Use `.llm/skills/security-privacy.md` before handling tokens, secrets, logs,
  persistence, or browser-visible identifiers.

MVP rule: Godot 4 only (2026-10-06 deferral; data and revisit triggers:
`.llm/research/godot-targets.md`).

Definition of done for the first usable client:

- Protocol fixtures are pinned to upstream Signal Fish paths and commits.
- Fake transport tests cover connect, receive, send, close, error, reconnect,
  and backpressure behavior before live network tests.
- Close codes, close reasons, failures, and cleanup are surfaced through the
  documented Godot API.
- Godot 4 smoke test passes with the `WebSocketPeer` adapter.
- Browser export manual check covers HTTPS hosting, `wss://`, WebSocket
  `Origin`, mixed-content rejection, and no native-only socket assumptions.

## Repository Layout

- `.llm/context.md`: this canonical context file.
- `.llm/index.md`: generated inventory of AI context Markdown files.
- `.llm/skills`: task-triggered guidance with metadata.
- `.llm/code-samples`: compact implementation examples.
- `.llm/research`: curated notes and upstream links.
- `scripts/generate-llm-index.ps1`: thin wrapper around shared generator
  functions that regenerate `.llm/index.md` and this file's generated section.
- `scripts/lint-llm.ps1`: thin wrapper around shared linter functions that
  enforce line limits, metadata, pointers, index freshness.
- `scripts/run-llm-hooks.ps1`: single entry point invoked by the installed
  pre-commit shim (from `git rev-parse --git-path hooks`) and by CI. Modes are
  `PreCommit` (staged-aware fast path with AutoFix), `AgentFast`
  (non-mutating fast path), `Full` (structural plus behavioral self-tests), and
  `CI` (`Full` plus loud generated diff verification); fast modes use
  in-process parse/static guards, `Full` and `CI` run `preflight.ps1`. Use
  `-Profile` when changing hook performance.
- `scripts/install-git-hooks.ps1`: materializes a portable POSIX-sh shim
  (`#!/usr/bin/env sh`) into the hook directory resolved by `git rev-parse
  --git-path hooks` (usually `.git/hooks/pre-commit`). Sh is available on
  Linux, macOS, and Windows (Git for Windows bundles `sh.exe`); a pwsh shebang
  would break on Windows because `pwsh -File` refuses extensionless files. The
  shim evaluates the staged-path predicate in sh: commits touching none of
  the harness predicates skip the pwsh boot (~0.1 s vs ~2.7 s; issue #112),
  with parity pinned by a `test-llm-harness.ps1` self-test. Committed
  `.githooks/pre-commit*` files are reference templates; the live hook lives
  in the resolved hooks directory after install.
  The installer clears legacy `core.hooksPath` values that normalize to
  `.githooks`, including trailing slash or backslash variants, and warns before
  leaving foreign hook paths in place unless `-Force` is used.
- `scripts/agent-check.ps1`: fast post-edit validator; invokes
  `run-llm-hooks.ps1 -Mode AgentFast -SkipStagedCheck -NoAutoFix` in-process.
- `scripts/check-gdscript-private-helpers.py`: gdtoolkit-parser static guard
  for unreachable private GDScript helper chains and cold-cache-fragile
  self-`class_name` references; CI runs it with `--self-test` before fixtures.
- `scripts/check-gdscript-warning-pins.py`: keeps the `project.godot` `[debug]`
  warning pins complete for every `ci.yml` matrix engine (fixture-pinned to
  upstream warning codes); `gdscript-static` runs it with `--self-test`.
- `scripts/run-runtime-checks.py`: runtime dispatcher used by CI and local
  checks. It sets a writable `HOME` for tool caches, activates `.venv-ci`
  when present, and runs Godot through Python from fresh per-suite project
  copies; local copies clone a warm `.godot` import cache so boots skip the
  cold reimport (`SF_COLD=1` forces the CI-identical cold import).
  Subcommands are `all`, `static`, `gdscript-static`, `python-types`,
  `private-helpers`, `warning-pins`, `format`, `lint`, `prettier`, `markdownlint`, and `godot`, plus opt-in
  `smoke` (real `WebSocketPeer` round-trip; never part of `all`), `steam-ext` (real GodotSteam GDExtension groundwork; never part of `all`), and `changed` (dirty-tree fast loop; issue #117).
- `scripts/validate-github-config.py`: deterministic local validator for
  GitHub workflows and Dependabot config. It rejects duplicate YAML keys,
  `gh api --slurp` combined with `--jq`, unsafe workflow triggers or
  permissions, drift between required auto-merge workflows and actual
  workflow names, CRLF shebangs in the auto-merge script, and grouped
  `devcontainers` Dependabot updates.
- `scripts/preflight.ps1`: self-healing bootstrap. Parse-checks itself
  first, then every tracked `.ps1`/`.psm1`/`.psd1`. `-AutoFix` recovers
  corrupted sources via the index/staged copy first, falling back to
  `git checkout HEAD -- <path>`, and backs up the corrupt working-tree copy
  plus any staged/index copy under `git rev-parse --git-path
  preflight-recovery` first (most recent 20 retained). See
  `.llm/skills/agent-harness.md` "Recovery From AutoFix" for the full backup
  naming scheme and the restore recipe. `run-llm-hooks.ps1 -Mode Full`, CI,
  `agent-check.ps1 -Full`, and the Claude Code `Stop` hook run it before
  downstream validation; fast modes use in-process parse/static guards instead
  of spawning preflight.
- `scripts/test-llm-harness.ps1`: dependency-free self-tests for the shared
  harness library and hook wiring.
- `scripts/lib/LlmHarness.psm1`: shared module (frontmatter parsing, cached
  Markdown inventory, generated content, linter checks, path helpers, and
  staging-artifact discovery) imported by the generator, linter, hook runner,
  and tests.
- `.claude/settings.json` + `.claude/hooks/*.ps1`: agentic guardrails.
  `PostToolUse` parse-checks every `.ps1`/`.psm1`/`.psd1` write/edit and
  runs a fast per-file `.llm` structural validator after `.llm/**` edits;
  `Stop` runs preflight; `SessionStart` emits a one-shot reminder.
  Tracked scripts with shebangs are forced to LF by `.gitattributes` and a
  byte-level self-test so Unix execution cannot resolve an interpreter name
  ending in `\r`.
  `.claude/settings.local.json` is intentionally gitignored for local Claude
  Code permission overrides.

## Required Checks

Prerequisite: PowerShell 7+ (`pwsh`) on PATH. Windows users should
install from <https://aka.ms/powershell>. The pre-commit shim, hooks,
and CI all hard-require `pwsh`; bare `powershell.exe` is not supported
(the shim detects it only to emit a clear error). GitHub config validation
also needs Python 3 with `requirements-automation.txt` installed.

Primary entry point (invoked by the installed git hooks-path pre-commit shim
and CI):

```powershell
pwsh -NoProfile -File scripts/run-llm-hooks.ps1 -Mode Full
```

This regenerates `.llm/index.md` and `.llm/context.md`, runs the linter,
self-tests, and generated-file checks.

Install the pre-commit hook once per checkout:

```powershell
pwsh -NoProfile -File scripts/install-git-hooks.ps1
```

Granular alternatives when iterating:

```powershell
pwsh -NoProfile -File scripts/generate-llm-index.ps1
pwsh -NoProfile -File scripts/lint-llm.ps1
pwsh -NoProfile -File scripts/test-llm-harness.ps1
pwsh -NoProfile -File scripts/agent-check.ps1
python -m pip install -r requirements-automation.txt
python scripts/validate-github-config.py --self-test
python scripts/validate-github-config.py --repo-root .
```

Agent fast loop for runtime code (dirty-tree scoped; full gate stays the
pre-push contract):

```bash
python3 -E scripts/run-runtime-checks.py changed
```

Use `-Check` in CI to validate generated files without modifying them:

```powershell
pwsh -NoProfile -File scripts/generate-llm-index.ps1 -Check
```

Runtime protocol checks are separate from the LLM harness:

```bash
python3 -E scripts/run-runtime-checks.py all
```

## Generated LLM Index

Do not edit the section below manually. Regenerate it with
`pwsh -NoProfile -File scripts/generate-llm-index.ps1`.

<!-- LLM-INDEX:START -->
## Skills

- [Adversarial Verification](skills/adversarial-verification.md) (`Quality`) - Use when hardening plans, implementations, tests, or reviews with independent adversarial checks.
  Triggers: adversarial, red team, green team, zero knowledge, handoff, verification, deterministic, quality gate
- [Agent Harness](skills/agent-harness.md) (`Core`) - Use when changing AI context, vendor pointer files, indexes, hooks, or LLM automation.
  Triggers: agent harness, llm, context, skills, index, hooks, ci, automation
- [Architectural Planning](skills/architectural-planning.md) (`Planning`) - Use when planning runtime architecture, protocol boundaries, state machines, or multi-file features.
  Triggers: planning, architecture, design doc, state machine, data flow, feature plan, technical plan
- [Asset Library Release](skills/asset-library-release.md) (`Release`) - Use when releasing to the Godot Asset Library, configuring its secrets, or changing the store submission automation or template.
  Triggers: asset library, asset store, publish, release, store submission, moderation, godot-asset-lib-action, asset-template, plugin.cfg, icon
- [Dev Container Tooling](skills/devcontainer-tooling.md) (`Tooling`) - Use when changing the VS Code dev container, installed tools, MCP servers, shell profiles, or post-create/post-start setup.
  Triggers: devcontainer, container, codex, opencode, nanocoder, claude, agent cli, cli, post-create, postcreate, post-start, poststart, powershell profile, pwsh profile, PSReadLine, toolchain, mcp, mcp servers, godot-mcp, playwright-mcp, github-mcp-server, context7, deepwiki, env file, secrets
- [GitHub Boundary](skills/github-boundary.md) (`Core`) - Use before any GitHub write - org-only repos, outside-people pause, explicit user authorization, and required LLM disclosure.
  Triggers: github, issue, comment, pr, review, release, upstream, disclosure, outside, authorization, boundary
- [Godot GDScript Bindings](skills/godot-gdscript.md) (`Godot`) - Use when writing or reviewing Godot addon code, GDScript APIs, scenes, resources, or exports.
  Triggers: godot, gdscript, addon, plugin, scene, resource, export, api
- [Godot Transport Adapters](skills/godot-transport.md) (`Godot`) - Use when implementing or reviewing Godot transport adapters for WebSocket, WebRTC, polling, reconnect, or multiplayer APIs.
  Triggers: godot transport, client, runtime client, connect, connection, websocketpeer, WebSocketPeer, WebSocketClient, websocketmultiplayerpeer, browser export, Godot 3, Godot 4, webrtc, poll, reconnect, networking, protocol fixture
- [Reconnection And Replay](skills/reconnection-replay.md) (`Protocol`) - Use when implementing, reviewing, or testing Signal Fish reconnection, replay, reconnection tokens, or auto-reconnect backoff.
  Triggers: reconnection, reconnect, replay, missed_events, reconnection_token, auth_token, auto-reconnect, backoff, reconnection-replay, retry
- [Review And Debugging](skills/review-debugging.md) (`Quality`) - Use when reviewing code, investigating bugs, or validating fixes before merge.
  Triggers: review, code review, debug, investigate, root cause, bug, regression, production risk
- [Runtime Architecture](skills/runtime-architecture.md) (`Core`) - Use when planning or reviewing the runtime addon architecture, layer boundaries, state machines, polling model, or decode policy.
  Triggers: runtime architecture, layers, state machine, polling, transport seam, decode, backpressure, cleanup, addon layout, web-safe
- [Security And Privacy](skills/security-privacy.md) (`Protocol`) - Use when handling tokens, user identifiers, logs, persistence, networking, or dependency decisions.
  Triggers: security, privacy, token, secret, logging, storage, tls, dependency
- [Signal Fish Protocol](skills/signal-fish-protocol.md) (`Protocol`) - Use when implementing protocol messages, transports, sessions, auth, or compatibility with upstream Signal Fish projects.
  Triggers: signal fish, protocol, websocket, session, auth, message, rust client, server
- [Testing And Automation](skills/testing-automation.md) (`Testing`) - Use when adding validation scripts, hooks, CI, Godot tests, fixtures, or generated-file checks.
  Triggers: test, ci, github actions, hook, pre-commit, lint, generated, fixture
- [Godot Web Export Constraints](skills/web-export.md) (`Godot`) - Use when code may run in browser exports, WebSocket or WebRTC transport, storage, crypto, or platform-specific Godot behavior.
  Triggers: web export, browser export, html5, browser, websocket, WebSocketPeer, WebSocketClient, client, runtime client, connect, connection, webrtc, cors, origin, mixed content, tls, storage, crypto, Godot 4

## Other LLM Files

- [GDScript Client Shape](code-samples/gdscript-client-shape.md) - Map of the shipped GDScript-facing Signal Fish client API (mirrors the runtime addon).
- [LLM Context Organization](README.md) - Organization guide for repo-specific AI context files.
- [GDScript Typing Boundaries](research/gdscript-typing-boundaries.md) - Why Signal Fish wire and event boundaries retain dynamic GDScript values on Godot 4.3.
- [Godot Editor Import Shutdown Crash](research/godot-editor-shutdown-crash.md) - Symbolized Godot 4.7.2 editor import shutdown crash from a null DocTools pointer in the deferred extension-doc callback (issue #447).
- [Godot Networking And Web Notes](research/godot-networking-web.md) - Source-backed notes for Godot WebSocket, WebRTC, browser export, and cross-platform networking decisions.
- [Godot Target Notes](research/godot-targets.md) - Godot 4.x target notes for the GDScript Signal Fish addon, with the recorded Godot 3.6 compatibility deferral.
- [Godot WebSocketPeer Receive Defects](research/godot-websocket-receive-defects.md) - Godot WebSocketPeer receive defects, root causes, pinned repairs, and reproductions kept in-repo (upstream reports closed).
- [GStack Adaptation Notes](research/gstack-adaptations.md) - Practical gstack practices adapted for this repo's lightweight LLM harness.
- [Hot-Path Audit Verdicts (issue #161)](research/hot-path-audit.md) - Measured verdicts for issue #161 hot-path audit ideas (allocations, value-typed cursor decoders, float wire-text memo) so no session repeats them without new engine capabilities.
- [Signal Fish Protocol Fixtures](research/protocol-fixtures.md) - Pinned upstream sources used to build Signal Fish protocol fixtures for the Godot client.
- [Signal Fish Upstream References](research/protocol-links.md) - Curated upstream references for Signal Fish protocol and client compatibility work.
- [Steam Identity Bootstrap Notes (issue #312)](research/steam-identity.md) - GodotSteam P2P facts behind the SFSteamIdentityBootstrap design (versions, singleton access, callback pumping, wire keys).
- [Steam Post-Deprecation P2P Surface Notes (issue #320)](research/steam-p2p-surface.md) - Verdict and source-anchored facts for moving off the deprecated classic Steam P2P API to Networking Messages (issue #320).
<!-- LLM-INDEX:END -->
