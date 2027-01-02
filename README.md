# macq

One shared queue for heavy builds and tests on a Mac.

If several terminals, scripts or coding agents build on the same machine,
they slow each other down and can collide over simulators and build folders.
Put `macq run --` in front of each command and they take turns.

```console
$ macq run -- swift test
macq: joined the queue: MyApp, 1a2b3c4d clean [2b7e10]
macq: next, waiting for a run outside the queue: xcodebuild (pid 4242); expected start: unknown
macq: starting swift test
...
macq: finished, exit 0, ran 27s

$ macq status
Running: MyApp  1a2b3c4d clean  (/path/to/MyApp)
  swift test
  for 9s, usually 27s, limit 2h00m
Waiting: 1
  1. [9f3a1c] OtherApp  5e6f7a8b dirty  expected start: 14:05 (in about 18s)
     xcodebuild test -scheme OtherApp  (/path/to/OtherApp)
Recent:
  13:48  passed, 27s  MyApp  swift test
```

## Install

macOS 13 or later.

Easiest is the signed disk image from the [v1.1 release](https://github.com/joshuabragge/macq/releases/tag/v1.1):
[macq-1.1.dmg](https://github.com/joshuabragge/macq/releases/download/v1.1/macq-1.1.dmg) holds the menu bar app for Apple silicon and Intel, with
its own copy of `macq` inside.

To build from source instead, you need the Swift compiler from Xcode or its
command line tools:

```sh
git clone https://github.com/joshuabragge/macq.git
macq/cli/build.sh --install   # puts it in ~/.local/bin, which must be on your PATH
```

Coming from the Python version: install either way to replace it. Both use the
same files in `~/.macq`, so jobs already queued or running are not disturbed, and
old and new copies take turns on one queue.

## Use

```sh
macq run -- <command> [args...]   # wait your turn, run here, return its exit code
macq status                       # running job, queue, expected starts, recent results
macq status --json                # the same as data
macq run --next -- <command>      # join at the front of the waiting jobs
macq run --shared -- <command>    # may run beside other jobs
macq run --use sim=A,B -- <cmd>   # needs one of these; see below
macq slots [n]                    # how many jobs may run at once
macq next <id>                    # move a waiting job to the front
macq move <id> <place>            # move a waiting job to a place (1 is next)
macq cancel <id>                  # drop a waiting job
macq run --limit 3h -- <command>  # allow this one longer than the 2h default
macq --help
```

Waiting can outlast a session's command time limit, so start long waits detached:

```sh
LOG=$(mktemp -t macq)
nohup macq run -- <command> > "$LOG" 2>&1 &
macq status
tail "$LOG"     # the last line is "macq: finished, exit N" when done
```

## Running more than one job at once

macq runs one job at a time unless you allow more:

```sh
macq slots 2    # saved for every session on this Mac; `macq slots` prints it
```

**Update every copy of macq first** (the command and the menu bar app). An older
copy run inside a second job does not recognise its parent and waits behind it
until the time limit.

A job that says nothing still runs alone. Jobs opt in:

```sh
macq run --shared -- swift test                 # needs nothing named
macq run --use sim=<UDID>,<UDID> -- \
  xcodebuild test -scheme MyApp -destination 'id={sim}'
macq run --use sim=<UDID> --use db=test1,test2 -- scripts/ci.sh
```

* Each `--use label=choice,choice` is one thing the job needs. It starts only when
  it can have all of them, and no two running jobs hold the same choice. The text
  is what counts, across labels and projects: `port=5432` and `db=5432` clash.
* The command gets each pick as `{label}` in its arguments (`${label}` is left to
  the shell) and as `MACQ_USE_<LABEL>`.
* Name simulators and devices by UDID, ports by number, files and local databases
  by absolute path, so that two projects mean the same thing by the same name.
* `--use` must list everything the job needs: naming only some gives up the
  protection of running alone.
* Jobs from one worktree or folder never run together.
* The queue stays in order: while the front job waits, so do those behind it.
* A build started without macq still holds everyone back.
* A `macq run` inside a job runs at once. Inside a job that shares the Mac it may
  only use what that job holds, so declare needs on the outer run.

macq only hands out turns. It does not create or reset databases or simulators,
or measure CPU and memory.

## Jumping the queue

Jobs get in line by default. When something quick has to go next, or
priorities change:

```console
$ macq run --next -- swift test      # join at the front

$ macq next 9f3a1c                   # move a waiting job to the front
[9f3a1c] OtherApp: now at place 1 of 3  xcodebuild test -scheme OtherApp

$ macq move 9f3a1c 3                 # or to any place
```

The id is the code in brackets in `macq status`, and jobs that were moved are
marked `(moved)`. Reordering never touches the running job: the front of the
queue means next, not now.

macq cannot tell who is typing, so this is a rule you give your agents rather
than a lock: they get in line unless you ask them to reorder.

## Cancelling a waiting job

```console
$ macq cancel 9f3a1c
[9f3a1c] OtherApp: cancelled  xcodebuild test -scheme OtherApp
```

The job's own `macq run` notices within a few seconds, ends with
`macq: finished, exit 125, cancelled before it ran`, and its command never
starts. The id is in `macq status` and in the job's `joined the queue` line.
A running job cannot be cancelled.

## Time limit

So that a hung job cannot block everyone behind it, **macq stops a job that runs
longer than its limit: 2 hours unless you say otherwise**, counted from when the
command starts, not including the wait or time the Mac is asleep.

```sh
macq run --limit 3h -- <command>    # 45s, 30m, 2h, 1h30m
macq run --limit none -- <command>  # no limit
MACQ_LIMIT=45m                      # a different default for this session
```

At the limit the command and everything it started get `TERM`, and `KILL` 30
seconds later if they are still there. `macq run` then exits 124 and the next
job starts. If the job's own `macq` has died and left the command running, the
next job in line stops it at the limit. A process macq is not allowed to signal
(one started with `sudo`) keeps the slot until it ends by itself.

This is the only time macq stops a running job, and it only stops jobs it
started. The limit does not apply to builds started without macq, or to a
`macq run` nested inside one of those or inside another job.

## Status as data

`macq status --json` prints one object, for dashboards and scripts:

| Field | Contents |
|---|---|
| `version` | `1` |
| `slots` | how many jobs may run at once |
| `running_all` | every running job, the one that started first first; `running` is the first of them |
| `generated_at` | Unix time |
| `running` | the running job or `null`: `id`, `project`, `argv`, `cwd`, `commit`, `dirty`, `joined_at`, `started_at`, `running_seconds`, `usual_seconds`, `limit_seconds`, `owner_gone` |
| `waiting` | in order: `place`, `id`, `project`, `argv`, `cwd`, `commit`, `dirty`, `joined_at`, `moved`, `starts_in_seconds`, `limit_seconds` |
| `outside` | builds started without macq: `pid`, `name`, `cwd`. `null` if processes could not be listed |
| `recent` | up to 50 results, newest first: `id`, `project`, `argv`, `cwd`, `commit`, `dirty`, `joined_at`, `started_at`, `ended_at`, `waited_seconds`, `ran_seconds`, `exit`, `outcome` |

Unknown values are `null`. `outcome` is `passed`, `failed`, `timed_out`,
`cancelled`, `stopped` (its `macq run` was signalled) or `lost` (it vanished
without saying how it ended). `macq status` lists the last five.

## Menu bar app

A small app that shows the queue in the menu bar.

```sh
menubar/install.sh    # builds it, puts it in ~/Applications and opens it
```

The icon is the queue in miniature: its top bar fills as the running job goes, and
the two lines below light up for waiting jobs. Beside it is the time left, or the
time so far when macq has no past runs to go by (`31m+` once a job passes its
usual time), then how many jobs wait: `4m · 2`. A dot means a job failed, timed
out or was lost since you last opened the panel.

Click it for the panel: the running job, what is up next and when each job should
start, builds started without macq, and the last three results. Jobs are named for
their worktree or folder, so several runs of one script can be told apart. Point at
a waiting job (or right-click it) to run it next or cancel it. If the status on screen
is more than 20 seconds old, the header says when it was checked. Animations stop under
Reduce Motion.

**Settings**, at the foot of the panel, holds what you set once:

* **Notifications**: `Off` (the default), `Failures` (failed, timed out or lost) or
  `All` results. A banner names the worktree, then the project and program; click it to
  open the panel. Only jobs that end while the app is running, after you turn this on,
  are announced. With several agents queuing, `All` is a lot of banners. macOS asks for
  permission the first time.
* **Open at login** keeps the app after a restart.
* **Install command line tool** links `~/.local/bin/macq` to the copy inside the
  app, so the two are updated together. It asks before replacing another `macq`,
  and works only once the app is in an Applications folder.
* **Copy agent instructions** copies the text under
  [Tell your coding agent](#tell-your-coding-agent), for your `CLAUDE.md` or
  `AGENTS.md`.

The app runs its own copy of `macq`; set `MACQ_BIN` to use another. To remove
it, turn off Open at login, choose Quit, delete `~/Applications/macq menu.app`,
and delete `~/.local/bin/macq` if it links into the app.

## Release a disk image

Needs a "Developer ID Application" certificate in your keychain and, once:

```sh
xcrun notarytool store-credentials macq --apple-id <Apple ID> --team-id <team ID>
```

Then:

```sh
./release.sh 1.1              # dist/macq-1.1.dmg, signed, notarized and stapled
./release.sh --unsigned 1.1   # to try the build without a certificate
```

The image holds the app for Apple silicon and Intel. macOS asks for your
keychain password while signing: click **Allow**, not **Always Allow**, or
anything on the Mac can sign as you.

## How it behaves

- One job at a time unless you raise `macq slots`, first come first served unless
  reordered, for one user account.
- A running job is stopped only at its time limit (or when you kill its own
  `macq run`). A job also waits for any `xcodebuild`,
  `swift test` or `ci-local.sh` (a conventional name for a local CI script)
  that was started without macq. It cannot hold back one that starts while a
  queued job is already running.
- Inside one of those outside builds, `macq run` runs at once, so a script
  never waits on its own parent. Nested `macq run` calls do the same.
- A job whose owner has died is dropped, so a crash does not block the queue.
  If its command is still running, the slot stays taken until it exits.
- If the git commit or clean/dirty state changes while you wait, the output
  says `CODE CHANGED`. New edits to an already dirty tree are not detected.
  Give each session its own git worktree.
- Expected start is the median of up to 10 successful runs of the same command
  in the same project, otherwise `unknown`.
- `kill <macq pid>` stops your command and everything it started. In a
  foreground terminal use Ctrl-C or plain `kill`, not `kill -INT`.
- A hung job blocks the queue until its time limit. A hung build started without
  macq blocks it until you deal with it; `macq status` shows what is being
  waited on.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `MACQ_HOME` | `~/.macq` | Where the queue state lives. Everyone sharing a queue needs the same value. |
| `MACQ_WATCH` | `xcodebuild,swift-test,ci-local.sh` | Outside processes to wait for. Replaces the default list; names ending in `.sh` match shell scripts. |
| `MACQ_POLL` | `1.0` | Seconds between checks. |
| `MACQ_LIMIT` | `2h` | Time limit for jobs that do not pass `--limit`; `none` turns it off. |
| `MACQ_GRACE` | `30` | Seconds between `TERM` and `KILL` at the limit. |

The state file records each job's command line and folder, so do not put
secrets in command arguments.

## Tell your coding agent

> Run every xcodebuild and swift test as `macq run -- <command>`. Start long
> waits detached with a log and check `macq status`. Get in line: use
> `--next`, `macq next` or `macq move` only when I ask you to. `macq cancel`
> only jobs you queued yourself, unless I ask. A job is stopped after 2 hours;
> pass `--limit` if one really needs longer. Never stop another session's run.
> If a job can run beside others, say what it needs: `--use sim=<UDID>,<UDID>`
> (macq picks a free one and replaces `{sim}` in the command), or `--shared` if it
> needs nothing. List everything it needs, or leave both off and it runs alone.
> Name simulators and devices by UDID, ports by number, files and local databases
> by absolute path. Do not change `macq slots` unless I ask.

## Test

```sh
tests/run.sh    # builds macq, then fake jobs only; does not touch your real queue
python3 -m unittest tests.test_menubar    # the menu bar app, against a fake macq
python3 -m unittest tests.test_release    # release.sh; builds an unsigned disk image
```

## License

MIT. See [LICENSE](LICENSE).
