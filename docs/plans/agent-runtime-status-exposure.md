# Plan: Expose agent runtime/queue status as live widgets across agentic platforms

Status: DRAFT — awaiting review and sign-off before any implementation.

## Goal

Let users (and agents themselves) see, live and everywhere, where a given run sits in the shared macq queue — which worktree, position, state (`enqueued → waiting → running → done`), and elapsed time. One source of truth, many thin adapters.

## Architecture overview

macq stays the single state publisher. Every widget/integration is a read-only consumer of the same feed. No platform-specific state.

```
                 ┌────────────────────┐
   macq daemon ──┤  state feed (JSON) ├──▶ SwiftBar menubar
                 │  /queue endpoint   ├──▶ macq watch (ANSI dashboard)
                 │  state.json        ├──▶ OpenCode statusline/plugin
                 │  SSE events (opt.) ├──▶ Paseo plugin (badge + panel)
                 └────────────────────┘        Claude Code statusline/hook/MCP
```

## Phase 0 — Canonical state feed (prerequisite for everything else)

1. `macq status --json`: extend to a stable, versioned schema (`schemaVersion`, `generation` monotonic counter, `updatedAt`).
2. Atomic state file: daemon rewrites `~/.macq/state.json` via tmp+rename after every queue transition. Cheap pollers can read this without touching the daemon.
3. Optional live feed: read-only local endpoint (Unix socket preferred; loopback HTTP acceptable) serving `GET /queue` and an SSE stream emitting `transition` events. Read-only — no mutation over the feed.
4. Caller identity stamp: every queue entry records who enqueued it — worktree path, session ID (e.g. `OPENCODE_SESSION_ID`), hostname+pid. This is what makes "where am I" answerable downstream.

Acceptance: state file and endpoint always agree; `jq .generation` increases monotonically; a crashed reader can never corrupt state.

## Phase 1 — Terminal + menubar (self-contained, no platform deps)

1. `macq watch`: ANSI dashboard refreshed every ~500ms; highlights the row for the current worktree/session.
2. OSC tab title: when a run starts, write OSC 9;/1337 status into the invoking terminal so the tab shows e.g. `macq ⏳ #3/5`.
3. SwiftBar/xbar script: menu-bar item `🔨 2 / ⏳ 3` with dropdown listing entries (worktree, position, state, age).

## Phase 2 — OpenCode integration

1. Statusline: small plugin/script shelling `macq status --json`, filtered to the current session/worktree, rendering `macq: #2 of 5 · running 41s`.
2. MCP server wrapping the feed with tools: `get_queue`, `my_position`, `wait_for_turn` (wait_for_turn subscribes to transitions; must remain read-only with respect to queue ordering). Agents then know their own position and can tell the user unprompted.

## Phase 3 — Paseo integration

1. Workspace-row badge: `⏳ #3` per workspace, resolved by matching workspace worktree path against queue entries.
2. Sidebar panel: full queue list with timestamps and states.
3. Optional notifications on `run starts yours` / `your run finished`.

## Phase 4 — Claude Code / Desktop

1. Custom statusLine script consuming the state feed.
2. PreToolUse/PostToolUse hook wrapper around `xcodebuild` invocations so enqueue/start/finish transitions appear inline in the transcript.
3. Same MCP server as Phase 2 (protocol is platform-neutral).

## Build order & sizing

| Phase | Deliverable | Est. |
|-------|-------------|------|
| 0     | JSON schema + atomic state file + endpoint | 1–2 days |
| 1     | `macq watch` + OSC + SwiftBar | 1 day |
| 2     | OpenCode statusline + MCP server | 1–2 days |
| 3     | Paseo plugin (badge + panel) | 1–2 days |
| 4     | Claude statusline + hooks | 1 day |

Each phase is independently shippable and reuses the Phase 0 feed.

## Risks / open questions

- Schema stability: consumers should tolerate unknown fields; bump `schemaVersion` on breaking changes.
- Multi-host queues (future): feed is local-disk based today; cross-machine aggregation would need a different design — out of scope for now.
- `wait_for_turn` semantics: confirm it never mutates ordering and behaves sanely if the entry is cancelled while waiting.
- Paseo badge matching relies on worktree-path equality; confirm Paseo workspace paths match the cwd agents enqueue from.
