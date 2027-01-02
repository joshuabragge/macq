# Parallel slots and named resources

## Intent

macq runs one job at a time. The owner wants to allow 2 or more, so short jobs do not sit
behind long ones and spare capacity is used, without parallel jobs colliding over
simulators, ports, databases, devices or anything else. It must stay generic: new kinds of
constraint must not need a redesign.

## Goals

- A saved, machine-wide slot count. Default 1, which behaves exactly as today.
- Jobs declare what they need by name; macq picks free choices and passes them on.
- A job that declares nothing runs alone.
- Agents learn this from the README, `macq --help` and "Copy agent instructions".

## Non-goals

- Separate named queues.
- Creating, starting, resetting or cleaning resources.
- Weighing CPU or memory.
- Guessing resources from a command line.
- Saved resource groups (`macq pool ...`). Could be added later on top of `--use`.
- Noticing new kinds of outside build.

## Behaviour

### Slots

- `macq slots` prints the count; `macq slots <n>` sets it (whole number, 1 or more).
- It is stored with the queue state in `MACQ_HOME`, not in an environment variable, so
  every session sees the same number. Losing the state falls back to 1.
- Lowering it stops nothing; running jobs finish.

### What a job declares

- `--use <label>=<choice>[,<choice>...]`, repeatable. Each `--use` is one thing the job
  needs; the commas list acceptable choices. Labels are `[A-Za-z][A-Za-z0-9_]*`, unique
  within a job. Choices are non-empty plain text without commas.
- `--shared`: needs nothing named, safe beside other jobs.
- Neither: the job is exclusive and runs only when nothing else is running.
  `--use` and `--shared` jobs are "opted in". `--shared` with `--use` means the same as
  `--use` alone.
- A choice is held by at most one running job. Clashes compare the choice text exactly,
  across all labels and projects: `port=5432` and `db=5432` clash. A false clash only
  costs waiting; a missed one breaks a test run.
- All of a job's needs are granted together when it starts, never piecemeal. Needs are
  matched so that a valid assignment is found whenever one exists, preferring earlier
  choices. One job never gets the same choice for two labels.
- The command gets each pick as `{label}` replaced inside its arguments and as
  `MACQ_USE_<LABEL>` (label upper-cased; labels must be unique ignoring case). Braces that
  do not name a declared label are left alone.

### When the job at the front starts

All of: fewer jobs running than slots; no running job from the same folder; either nothing
is running, or it and every running job are opted in; all its needs can be met; no build
outside the queue.

The folder is the git worktree root, or the working folder outside a repository.

Order is strict: if the front job cannot start, nobody behind it does.

### Builds started without macq

They declare nothing, so queued jobs wait for them, as today. A running job's whole
process tree, for every running job, must never be counted as an outside build.

### Nested runs

A `macq run` inside any running job runs at once, as today. Its `--use` is ignored with a
note; `{label}` and `MACQ_USE_<LABEL>` take the first choice.

### Unchanged per job

Time limits, orphan stopping, signals, cancel, move, `--next`. Orphan stopping must apply
to any running job past its limit, not only the first. History and estimates are keyed on
the command before substitution.

### Estimates

Expected start simulates the queue forward with the slot, folder, opt-in and resource
rules above. It is `unknown` when it depends on a job with no usual time or one past it,
or on an outside build.

### Older copies of macq on the same queue

A job without the new fields is exclusive. An older copy starts only when nothing is
running, so mixing versions is safe but not parallel.

## Status and apps

- `status --json` stays version 1. `running` keeps its meaning as the longest-running job.
  New fields, all additive: top-level `slots` and `running_all` (oldest first, includes
  `running`); per job `shared`, `needs` (label to choices), and on running jobs `using`
  (label to pick).
- `macq status` lists every running job, what it holds, and what waiting jobs need.
- Menu bar app: a card per running job. The icon's top bar shows the job closest to
  finishing; the text beside it follows the same job. An older app still shows one.
- Paseo badge: finds the workspace's job among all running jobs.

## Approaches

1. **One line with N slots (chosen).** Nothing new to pick per job.
2. Separate named queues. More control, but every job must name one, and queues cannot see
   each other's resources.

For unmarked jobs: running alone (chosen) keeps existing habits safe; running in parallel
gives speed at once but risks confusing failures.

## Left to the builder

Wording of output, layout of the extra cards, code structure.
