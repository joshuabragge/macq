# Plan: Expose agent runtime/queue status as live widgets across agentic platforms

Status: DRAFT v3 — adds build-time estimates (ETA) and run ranking to every widget. Awaiting sign-off before any implementation.

## Goal

Let users (and agents themselves) see, live and everywhere, where a given run sits in the shared macq queue — which worktree, position/ranking, state (`enqueued → waiting → running → done`), elapsed time, and a **calibrated ETA for both queue wait and build completion**. One source of truth, many thin adapters.

## Design principles (non-negotiable)

These follow established practice for runtime/status observability (k8s get+watch, OTel, Docker events):

1. **One source of truth; consumers are dumb readers.** Widgets, statuslines, and agents never cache or derive authoritative state. Stale renders are a consumer bug, never a fork of truth.
2. **Filesystem-first.** The atomically rewritten state file is the **canonical contract** — crash-safe, zero-dependency, inspectable by anything. The socket/SSE feed is an *accelerator* for live updates, not a dependency. Everything must work with the file alone.
3. **Both pull and push.** A pollable snapshot (`macq status --json`, state file) for cheap consumers; an event stream for live widgets. Push never replaces queryability.
4. **One schema, many views.** All renderers (`macq watch`, statuslines, badges) are views over the same versioned schema. No consumer-specific formats.
5. **Dual audience: humans and agents.** Status reaches agents via MCP so they consume the same truth as widgets. Status MCP tools are strictly **read-only**; any mutating operation (reorder, cancel) is a separate, permission-gated surface — deliberately out of scope for v1.
6. **Correlation stamps.** Every entry records caller identity so "where am I" is answerable, not just "where is everyone".
7. **Forward compatibility.** Consumers must tolerate unknown fields; breaking changes bump `schemaVersion` and are documented in the schema artifact.
8. **Estimates are estimates, never promises.** ETAs are computed server-side, labelled as projections, expressed as ranges (p50–p90) where history is thin, and degrade gracefully to rank-only display when no history exists. Consumers and agents must not treat an ETA as a deadline.

## Architecture overview

macq stays the single state publisher. Every widget/integration is a read-only consumer of the same feed. No platform-specific state.

```
                 ┌──────────────────────────┐
   macq daemon ──┤ state.json (canonical)   ├──▶ SwiftBar menubar
                 │ macq status --json       ├──▶ macq watch (ANSI dashboard)
                 │ socket/SSE (accelerator) ├──▶ OpenCode statusline/plugin
                 │  + build-time estimator  ├──▶ Paseo plugin (badge + panel)
                 └──────────────────────────┘        Claude Code statusline/hook/MCP
```

## Phase 0 — Canonical state feed (prerequisite for everything else)

0. **Schema artifact first.** Define the queue-state schema as a standalone documented artifact (`docs/schemas/queue-state-v1.json` + a short human-readable spec) *before* any implementation. Includes: `schemaVersion`, monotonic `generation`, `updatedAt`, entries array (rank/position, worktree, sessionId, pid, hostname, `commandSignature`, command, state, enqueuedAt, startedAt, finishedAt, `estimatedDurationSec`, `estimatedDurationP90Sec`, `etaSeconds` — projected time until this entry starts **plus** its estimated run). Rule: consumers ignore unknown fields.
1. `macq status --json` emits exactly the schema artifact; a conformance test validates it against `docs/schemas/queue-state-v1.json`.
2. **Canonical state file:** daemon rewrites `~/.macq/state.json` via tmp+rename after every queue transition. Cheap pollers read this without touching the daemon; this file is the contract all adapters must work against.
3. **Accelerator feed:** read-only local endpoint (Unix socket preferred; loopback HTTP acceptable) serving `GET /queue` (same schema) and an SSE stream of `transition` events. A consumer must degrade gracefully to file-polling if the socket is absent — file alone is sufficient.
4. **Caller identity stamp:** every entry records who enqueued it — worktree path, session ID (e.g. `OPENCODE_SESSION_ID`), hostname+pid. This makes "where am I" answerable downstream.
5. **Build-time estimator (server-side, in the daemon):**
   - History store of completed runs keyed by a normalised `commandSignature` (for `xcodebuild`: scheme + destination + action; toolchain-major-version included in the key so Xcode upgrades reset expectations). Worktree-agnostic — history is shared across worktrees so a brand-new worktree still gets good estimates.
   - On enqueue: stamp the entry with `estimatedDurationSec` (p50) and `estimatedDurationP90Sec` from history; fall back to a coarse global average when the signature is unseen, and leave `etaSeconds` null-with-reason (`"estimateQuality": "cold"`) rather than guessing.
   - On every transition: recompute `etaSeconds` for all waiting entries = Σ estimated durations of entries ahead + own estimated duration.
   - On completion: record actual duration, fold into the signature's EWMA/percentiles (feedback loop), and include the actual in the `transition` event so widgets can show "ran 4m12s (est. 4m)".
   - Estimates belong to the daemon, not consumers — every widget shows the same numbers.

Acceptance: state file and endpoint always agree; `jq .generation` increases monotonically; a crashed reader can never corrupt state; all Phase 1–4 adapters run green with the socket disabled (file-only mode); estimator converges (estimates within p50±25% after ≥5 completed runs of a signature) and never produces a negative or nonsense ETA under concurrent enqueue/remove.

## Phase 1 — Terminal + menubar (self-contained, no platform deps)

1. `macq watch`: ANSI dashboard refreshed every ~500ms; highlights the row for the current worktree/session; columns: `rank`, `state`, `elapsed`, `ETA` (e.g. `#3/5 ⏳ ETA ~6m`).
2. OSC tab title: when a run starts or the queue shifts, write OSC 9;/1337 status into the invoking terminal so the tab shows e.g. `macq ⏳ #3/5 · ~6m`.
3. SwiftBar/xbar script: menu-bar item `🔨 2 / ⏳ 3` with dropdown listing entries (worktree, rank, state, age, ETA).

All three are pure views over the Phase 0 schema; no parsing of human-readable `macq status` output, and no local ETA math.

## Phase 2 — OpenCode integration

1. Statusline: small plugin/script shelling `macq status --json`, filtered to the current session/worktree, rendering `macq: #2 of 5 · running 41s · ~3m left` (waiting: `#2 of 5 · starts ~4m`).
2. MCP server wrapping the feed with **read-only** status tools: `get_queue` (full ranked list with ETAs), `my_position` (own rank + `etaSeconds` + estimate quality), `wait_for_turn` (subscribes to transitions; must remain read-only with respect to queue ordering). Agents then know their own position and projected timing and can tell the user unprompted ("you're 3rd in line, ~6 min out"). Estimates are returned as labelled projections with quality (`calibrated`/`cold`), never as deadlines.
3. Mutating MCP tools (cancel my entry, reorder) are explicitly **out of scope for v1**; if added later they go behind a separate permission-gated tool namespace, never mixed into status tools.

## Phase 3 — Paseo integration

1. Workspace-row badge: `⏳ #3 · ~6m` per workspace, resolved by matching workspace worktree path against queue entries.
2. Sidebar panel: full queue list with ranks, timestamps, states, and ETAs; completed entries show estimated vs. actual.
3. Optional notifications on `run starts yours` / `your run finished` (including estimated-vs-actual).

## Phase 4 — Claude Code / Desktop

1. Custom statusLine script consuming the state feed (rank + ETA for the current worktree).
2. PreToolUse/PostToolUse hook wrapper around `xcodebuild` invocations so enqueue/start/finish transitions — including ETA at enqueue and estimated-vs-actual at completion — appear inline in the transcript.
3. Same MCP server as Phase 2 (protocol is platform-neutral; read-only status tools only).

## Build order & sizing

| Phase | Deliverable | Est. |
|-------|-------------|------|
| 0     | Schema artifact + JSON conformance test + atomic state file + accelerator endpoint + estimator | 2–3 days |
| 1     | `macq watch` + OSC + SwiftBar | 1 day |
| 2     | OpenCode statusline + read-only MCP server | 1–2 days |
| 3     | Paseo plugin (badge + panel) | 1–2 days |
| 4     | Claude statusline + hooks | 1 day |

Each phase is independently shippable and reuses the Phase 0 feed.

## Risks / open questions

- Estimate quality: cold-start signatures and rare commands have no history — mitigated by `estimateQuality` labelling and rank-only degradation. Reviewers should weigh in on the global-average fallback vs. null-only.
- Toolchain drift: an Xcode update can shift build durations; the signature includes toolchain-major-version so old history doesn't poison new estimates.
- Schema stability: mitigated by the standalone schema artifact (Phase 0.0) and the tolerate-unknown-fields rule; `schemaVersion` bumps are the only breaking-change path.
- Multi-host queues (future): feed is local-disk based today; cross-machine aggregation would need a different design — out of scope for now.
- `wait_for_turn` semantics: confirm it never mutates ordering and behaves sanely if the entry is cancelled while waiting.
- Paseo badge matching relies on worktree-path equality; confirm Paseo workspace paths match the cwd agents enqueue from.
- Accelerator/socket availability: verify file-only degraded mode is tested in CI, since filesystem-first is the stated guarantee.

## Changes in v3 (build-widget refinement)

- Added build-time estimator to the daemon: per-`commandSignature` duration history (EWMA/p50/p90), ETAs stamped at enqueue, recomputed on every transition, refined by an actual-vs-estimate feedback loop. Shared across worktrees; toolchain version in the key.
- Schema gains `commandSignature`, `estimatedDurationSec`, `estimatedDurationP90Sec`, `etaSeconds`, and `estimateQuality`.
- Every widget surface (watch, OSC, SwiftBar, statuslines, Paseo badge, Claude hooks) now displays **rank + ETA**, not just position.
- New principle 8: estimates are labelled projections with graceful rank-only degradation; agents receive them as such via MCP.
- Estimator acceptance criteria added (convergence threshold, no nonsense ETAs under concurrency).

## Changes in v2 (from best-practice review)

- State file promoted to canonical contract; socket/SSE demoted to accelerator; file-only degraded mode is an acceptance criterion.
- Schema defined up-front as a standalone artifact with a conformance test, rather than emergent from code.
- Added explicit design-principles section (single source of truth, pull+push, forward compatibility, dual audience).
- MCP status tools locked to read-only; mutating operations explicitly deferred and gated.
- Renderers required to be views over the machine-readable schema only (no parsing pretty output).
