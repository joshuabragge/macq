# Parallel Slots and Named Resources Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Let macq run 2 or more jobs at once, with jobs declaring the named resources they need.

**Architecture:** Pure logic in two new files (`cli/Needs.swift`: parse, match, substitute; `cli/Schedule.swift`: may-start rule and estimates). `Run.swift`, `Queue.swift` and `main.swift` switch from one running job to a list. The app and badge read the new additive JSON fields.

**Tech Stack:** Swift 5 via `swiftc`, Python `unittest`, TypeScript (Paseo plugin).

**Spec:** docs/superpowers/specs/2027-01-02-parallel-slots-design.md

## Global Constraints

- Default slot count 1 behaves exactly as today; existing tests pass unchanged.
- `status --json` stays `version` 1; new fields are additive.
- macOS 13, no new dependencies. Tests use their own `MACQ_HOME`, never `~/.macq`.

## Review Focus

- A job in the state without the new fields (older macq): exclusive.
- A running job that vanishes (`lost`) frees its choices.
- Slots lowered below the number running: nothing stops, nothing starts.
- Labels differing only in case (`a=`, `A=`): exit 2.
- A front job that is cancelled stops blocking those behind it.

### Task 1: Slots, `--shared`, and several running jobs

**Files:** Create `cli/Schedule.swift`; modify `cli/{build.sh,Queue,Run,Processes,main}.swift`; test `tests/test_macq.py` (class `Parallel`).

**Produces:** `State.slots: Int`, `State.runningAll: [Job]` (by `started_at`), `Job.shared`, `Job.folder`, `Job.exclusive`, `mayStart(_ job, running: [Job], slots: Int) -> Bool`, `outsideBuilds(_ jobs: [Job])`, command `macq slots [n]`, job field `rules: 1`.

- [ ] Tests: `test_slots_default_is_one_and_is_saved`, `test_bad_slot_counts_change_nothing`, `test_shared_jobs_run_together_up_to_the_slots`, `test_unmarked_job_runs_alone`, `test_same_folder_never_runs_together`, `test_order_is_strict_behind_a_blocked_job`, `test_job_without_new_fields_is_exclusive`, `test_higher_rules_number_is_exclusive`, `test_lowering_slots_stops_nothing`, `test_outside_build_blocks_shared_jobs`, `test_status_json_lists_all_running`, `test_nested_run_in_the_second_job_does_not_queue`, `test_cancelled_front_job_stops_blocking`, `test_estimates_with_two_slots`.
- [ ] Run: `python3 -m unittest tests.test_macq.Parallel` — FAIL.
- [ ] Implement. Estimates replay the queue in order over a simulated running set; unknown duration means never ending.
- [ ] Run `tests/run.sh` — all pass. Commit.

### Task 2: `--use`

**Files:** Create `cli/Needs.swift`; modify `cli/{build.sh,Run,Schedule,main}.swift`; test class `Needs`.

**Produces:** `struct Need {label; choices}`, `struct Pick {label; choice}`, `parseNeed(String) -> Need?`, `assign([Need], held: Set<String>) -> [Pick]?` (backtracking, declaration order), `substitute([CChar], [Pick]) -> [CChar]`, job fields `needs`, `using`.

- [ ] Tests: substitution and `MACQ_USE_SIM`; `${port}` and unknown braces untouched; non-UTF-8 argument kept; two jobs get different choices; waiting until a choice frees; clash across labels; all-or-nothing; backtracking (`a=X,Y b=X` gives a=Y); impossible and malformed needs exit 2 without joining; case-duplicate labels; lost job frees choices; nested under opted-in parent (reuse, refuse), exclusive parent (first), unmarked nested note.
- [ ] Run — FAIL. Implement. Run `tests/run.sh` — pass. Commit.

### Task 3: Menu bar app

**Files:** `menubar/{Status,Model,Panel,main}.swift`; `tests/test_menubar.py`.

**Produces:** `Status.runningAll: [Running]?`, `Presentation.heroes: [Hero]`.

- [ ] Tests: two cards in start order; title and glyph follow the job with least time left (overdue counts as none, unknown last); held choices shown; old status without `running_all` unchanged.
- [ ] Run `python3 -m unittest tests.test_menubar` — FAIL. Implement. Pass. Commit.

### Task 4: Paseo badge

**Files:** `paseo-plugin/{shared,server}/queue.ts`, `paseo-plugin/client/badge.tsx`.

- [ ] `running` becomes an array, from `running_all ?? [running]`; the badge picks this workspace's job with least time left.
- [ ] Run `npm ci && npx tsc --noEmit` in `paseo-plugin/` — no errors. Commit.

### Task 5: Docs

**Files:** `README.md`, `cli/Help.swift`, `docs/schemas/queue-state-v1.md`, `CHANGELOG.md`, the app's agent-instructions text.

- [ ] Document commands, the naming convention, "`--use` must list everything", owner-only `slots`, update-every-copy warning, new JSON fields.
- [ ] Run all three test modules — pass. Commit.
