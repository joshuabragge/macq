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
- Changing it is for the owner of the Mac, under the same agent rule as `--next`.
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
  choices. One job never gets the same choice for two labels. Ties are settled in
  declaration order: the first label takes its earliest choice that still lets the rest be
  met, then the next.
- At join, needs are matched with nothing held. If that fails (`a=X b=X`), exit 2 without
  joining, since the job would block the queue for ever.
- The command gets each pick as `{label}` replaced inside its arguments and as
  `MACQ_USE_<LABEL>` (label upper-cased; labels must be unique ignoring case). Braces that
  do not name a declared label are left alone, as is `{label}` preceded by `$`. Replacement
  is one pass over every argument, program name included, on the raw bytes.

### When the job at the front starts

All of: fewer jobs running than slots; no running job from the same folder; either nothing
is running, or it and every running job are opted in; all its needs can be met; no build
outside the queue.

The folder is the git worktree root, or the working folder outside a repository.

Order is strict: if the front job cannot start, nobody behind it does.

### Builds started without macq

They declare nothing, so queued jobs wait for them, as today. A running job's whole
process tree, for every running job, is not an outside build: exclude each one's `pid`, `child_pid`
and recorded `stopping` processes and everything below them. At start, take that list from
the same locked state as the other checks. A build detached from its parents may still
look outside, which only costs waiting.

### Nested runs

A `macq run` inside any running job runs at once, as today. The parent token is compared
against every running job.

- Parent exclusive: its needs take first choices (matched as above).
- Parent opted in: each need is met only from the parent's picks, preferring the same
  label. If it cannot be, run nothing and exit 2, saying to declare it on the outer run.
  An unmarked nested run proceeds with a note that it is not running alone.
- Inside an outside build: choose from what no running job holds; if that is impossible,
  exit 2.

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
running, so waiting jobs stay safe. Nested runs do not: an older copy recognises only the
first running job as its parent, so inside another it queues behind its own parent until
the time limit. The README says to update every copy before setting slots above 1.

## Newer copies of macq on the same queue

Each job stores `rules: 1`. A copy that sees a higher number than it knows treats that job
as exclusive, so later kinds of restriction are safe beside this version.

## Status and apps

- `status --json` stays version 1. `running` is the running job that started first.
  Additive fields: top-level `slots` and `running_all` (by start time, includes `running`);
  per job `shared` (true when opted in by either flag, and stored that way) and `needs`
  (`[{"label","choices"}]`, in declaration order); on running jobs `using`
  (`[{"label","choice"}]`). `argv` is the command as queued, before substitution.
- `macq status` lists every running job, what it holds, and what waiting jobs need.
- Menu bar app: a card per running job. The icon's top bar shows the job closest to
  finishing; the text beside it follows the same job. An older app still shows one, and may
  list the others as outside the queue.
- Paseo badge: finds the workspace's job among all running jobs.
- App and badge treat the new fields as optional, falling back to `running` alone.
- In estimates, a job of unknown duration never ends: jobs that need it to end are
  `unknown`, as is everyone behind them.

## Telling agents

README, `--help` and agent instructions say: name simulators and devices by UDID, ports by
number, files and local databases by absolute path; and `--use` must list everything the
job needs, because naming only some gives up the protection of running alone.

## Approaches

1. **One line with N slots (chosen).** Nothing new to pick per job.
2. Separate named queues. More control, but every job must name one, and queues cannot see
   each other's resources.

For unmarked jobs: running alone (chosen) keeps existing habits safe; running in parallel
gives speed at once but risks confusing failures.

## Left to the builder

Wording of output, layout of the extra cards, code structure.
