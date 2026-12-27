# Queue state contract — schema v1

The machine-readable contract for macq queue state. Every widget, statusline, plugin or
agent integration is a view over this; nothing consumes the human-readable `macq status`
output, and nothing derives state of its own.

## Layers

- **Canonical store:** `~/.macq/state.json` (or `$MACQ_HOME/state.json`), rewritten
  atomically (tmp + fsync + rename) under `~/.macq/lock` after every queue change.
  Its internal shape may change without notice; it is not a contract.
- **Public view:** `macq status --json`. This output **is** the v1 contract below.
  Adapters poll it or subscribe to a live feed built on it; they never read
  `state.json` directly.

## Compatibility rules

1. Consumers MUST ignore fields they do not recognise. Producers MAY add fields at
   any time without bumping the version.
2. Removing, renaming, or retyping a documented field is a breaking change: the
   producer bumps `version` and this document is superseded.
3. Any field may be `null` when the value is unknown; `null` never means the field
   is absent.

## Top-level object

| Field | Type | Meaning |
|-------|------|---------|
| `version` | int | Schema version, currently `1`. |
| `generated_at` | number | Unix seconds when the snapshot was taken. |
| `running` | object\|null | The job holding the slot, or `null` when idle. |
| `waiting` | array | Queued jobs, front first. `waiting[i]["place"] == i + 1`. |
| `outside` | array\|null | Heavy builds detected outside the queue, or `null` if the process list could not be read. |
| `recent` | array | Finished jobs, newest first (bounded history). |

## Entry objects

Fields shared by `running` and `waiting` entries:

| Field | Type | Meaning |
|-------|------|---------|
| `id` | string | 32-char lowercase hex job id. |
| `project` | string | Repository project name (shared by all worktrees of a repo). |
| `argv` | string array | The queued command. |
| `cwd` | string | Absolute path the command was queued from (the worktree). |
| `joined_at` | number | Unix seconds when the job joined the queue. |
| `session` | string\|null | Caller identity stamp: the agent session that enqueued the job (`OPENCODE_SESSION_ID` or similar), or `null` when queued by hand. Lets a consumer answer "where am I", not just "where is everyone". |
| `commit` | string\|null | HEAD commit at join time, if in a git repo. |
| `dirty` | bool\|null | Whether the worktree was dirty at join time. |
| `limit_seconds` | int\|null | Time limit in seconds, or `null` for none. |

`running` additionally has:

| Field | Type | Meaning |
|-------|------|---------|
| `started_at` | number | Unix seconds when the command started. |
| `running_seconds` | number | Seconds elapsed so far. |
| `usual_seconds` | number\|null | Estimated duration from history (median of past runs of the same command signature); `null` when there is no history. |
| `owner_gone` | bool | True when the macq that owns the command is gone. |

`waiting` additionally has:

| Field | Type | Meaning |
|-------|------|---------|
| `place` | int | 1-based rank in the queue. |
| `moved` | bool | True when the job was moved ahead of its arrival order. |
| `starts_in_seconds` | number\|null | Estimated seconds until the job starts (sum of estimates ahead of it), or `null` when it cannot be estimated. |

`recent` entries carry `id`, `project`, `argv`, `cwd`, `session`, `commit`, `dirty`,
`outcome` (`passed`, `failed`, `stopped`, `timed_out`, `cancelled`, `lost`), `exit`
(int\|null), `started_at`, `ended_at`, `waited_seconds`, `ran_seconds` (number\|null;
`null` when the job never ran).

`outside` entries carry `pid` (int) and `name` (string).

## Etiquette for adapters

- Poll no faster than about once per second; each poll spawns a `macq status --json`
  process.
- Treat estimates (`usual_seconds`, `starts_in_seconds`) as labelled projections,
  never as deadlines. Degrade to rank-only display when they are `null`.
- Match "my" entry by `session` first, then by `cwd` being an ancestor-or-equal of
  the consumer's path.
