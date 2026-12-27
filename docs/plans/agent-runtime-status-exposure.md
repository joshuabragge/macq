# Plan: Expose agent runtime/queue status as live widgets across agentic platforms

Status: DRAFT v2 — incorporates best-practice review feedback. Awaiting sign-off before any implementation.

## Goal

Let users (and agents themselves) see, live and everywhere, where a given run sits in the shared macq queue — which worktree, position, state (`enqueued → waiting → running → done`), and elapsed time. One source of truth, many thin adapters.

## Design principles (non-negotiable)

These follow established practice for runtime/status observability (k8s get+watch, OTel, Docker events):

1. **One source of truth; consumers are dumb readers.** Widgets, statuslines, and agents never cache or derive authoritative state. Stale renders are a consumer bug, never a fork of truth.
2. **Filesystem-first.** The atomically rewritten state file is the **canonical contract** — crash-safe, zero-dependency, inspectable by anything. The socket/SSE feed is an *accelerator* for live updates, not a dependency. Everything must work with the file alone.
3. **Both pull and push.** A pollable snapshot (`macq status --json`, state file) for cheap consumers; an event stream for live widgets. Push never replaces queryability.
4. **One schema, many views.** All renderers (`macq watch`, statuslines, badges) are views over the same versioned schema. No consumer-specific formats.
5. **Dual audience: humans and agents.** Status reaches agents via MCP so they consume the same truth as widgets. Status MCP tools are strictly **read-only**; any mutating operation (reorder, cancel) is a separate, permission-gated surface — deliberately out of scope for v1.
6. **Correlation stamps.** Every entry records caller identity so "where am I" is answerable, not just "where is everyone".
7. **Forward compatibility.** Consumers must tolerate unknown fields; breaking changes bump `schemaVersion` and are documented in the schema artifact.

## Architecture overview

macq stays the single state publisher. Every widget/integration is a read-only consumer of the same feed. No platform-specific state.

```
                 ┌──────────────────────────┐
   macq daemon ──┤ state.json (canonical)   ├──▶ SwiftBar menubar
                 │ macq status --json       ├──▶ macq watch (ANSI dashboard)
                 │ socket/SSE (accelerator) ├──▶ OpenCode statusline/plugin
                 └──────────────────────────┘        Paseo plugin (badge + panel)
                                                     Claude Code statusline/hook/MCP
```

## Phase 0 — Canonical state feed (prerequisite for everything else)

0. **Schema artifact first.** Define the queue-state schema as a standalone documented artifact (`docs/schemas/queue-state-v1.json` + a short human-readable spec) *before* any implementation. Includes: `schemaVersion`, monotonic `generation`, `updatedAt`, entries array (position, worktree, sessionId, pid, hostname, command, state, enqueuedAt, startedAt, finishedAt). Rule: consumers ignore unknown fields.
1. `macq status --json` emits exactly the schema artifact; a conformance test validates it against `docs/schemas/queue-state-v1.json`.
2. **Canonical state file:** daemon rewrites `~/.macq/state.json` via tmp+rename after every queue transition. Cheap pollers read this without touching the daemon; this file is the contract all adapters must work against.
3. **Accelerator feed:** read-only local endpoint (Unix socket preferred; loopback HTTP acceptable) serving `GET /queue` (same schema) and an SSE stream of `transition` events. A consumer must degrade gracefully to file-polling if the socket is absent — file alone is sufficient.
4. **Caller identity stamp:** every entry records who enqueued it — worktree path, session ID (e.g. `OPENCODE_SESSION_ID`), hostname+pid. This makes "where am I" answerable downstream.

Acceptance: state file and endpoint always agree; `jq .generation` increases monotonically; a crashed reader can never corrupt state; all Phase 1–4 adapters run green with the socket disabled (file-only mode).

## Phase 1 — Terminal + menubar (self-contained, no platform deps)

1. `macq watch`: ANSI dashboard refreshed every ~500ms; highlights the row for the current worktree/session.
2. OSC tab title: when a run starts, write OSC 9;/1337 status into the invoking terminal so the tab shows e.g. `macq ⏳ #3/5`.
3. SwiftBar/xbar script: menu-bar item `🔨 2 / ⏳ 3` with dropdown listing entries (worktree, position, state, age).

All three are pure views over the Phase 0 schema; no parsing of human-readable `macq status` output.

## Phase 2 — OpenCode integration

1. Statusline: small plugin/script shelling `macq status --json`, filtered to the current session/worktree, rendering `macq: #2 of 5 · running 41s`.
2. MCP server wrapping the feed with **read-only** status tools: `get_queue`, `my_position`, `wait_for_turn` (subscribes to transitions; must remain read-only with respect to queue ordering). Agents then know their own position and can tell the user unprompted.
3. Mutating MCP tools (cancel my entry, reorder) are explicitly **out of scope for v1**; if added later they go behind a separate permission-gated tool namespace, never mixed into status tools.

## Phase 3 — Paseo integration

1. Workspace-row badge: `⏳ #3` per workspace, resolved by matching workspace worktree path against queue entries.
2. Sidebar panel: full queue list with timestamps and states.
3. Optional notifications on `run starts yours` / `your run finished`.

## Phase 4 — Claude Code / Desktop

1. Custom statusLine script consuming the state feed.
2. PreToolUse/PostToolUse hook wrapper around `xcodebuild` invocations so enqueue/start/finish transitions appear inline in the transcript.
3. Same MCP server as Phase 2 (protocol is platform-neutral; read-only status tools only).

## Build order & sizing

| Phase | Deliverable | Est. |
|-------|-------------|------|
| 0     | Schema artifact + JSON conformance test + atomic state file + accelerator endpoint | 1–2 days |
| 1     | `macq watch` + OSC + SwiftBar | 1 day |
| 2     | OpenCode statusline + read-only MCP server | 1–2 days |
| 3     | Paseo plugin (badge + panel) | 1–2 days |
| 4     | Claude statusline + hooks | 1 day |

Each phase is independently shippable and reuses the Phase 0 feed.

## Risks / open questions

- Schema stability: mitigated by the standalone schema artifact (Phase 0.0) and the tolerate-unknown-fields rule; `schemaVersion` bumps are the only breaking-change path.
- Multi-host queues (future): feed is local-disk based today; cross-machine aggregation would need a different design — out of scope for now.
- `wait_for_turn` semantics: confirm it never mutates ordering and behaves sanely if the entry is cancelled while waiting.
- Paseo badge matching relies on worktree-path equality; confirm Paseo workspace paths match the cwd agents enqueue from.
- Accelerator/socket availability: verify file-only degraded mode is tested in CI, since filesystem-first is the stated guarantee.

## Changes in v2 (from best-practice review)

- State file promoted to canonical contract; socket/SSE demoted to accelerator; file-only degraded mode is an acceptance criterion.
- Schema defined up-front as a standalone artifact with a conformance test, rather than emergent from code.
- Added explicit design-principles section (single source of truth, pull+push, forward compatibility, dual audience).
- MCP status tools locked to read-only; mutating operations explicitly deferred and gated.
- Renderers required to be views over the machine-readable schema only (no parsing pretty output).
