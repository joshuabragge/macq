# macq

One shared queue for heavy builds and tests on a Mac.

If several terminals, scripts or coding agents build on the same machine,
they slow each other down and can collide over simulators and build folders.
Put `macq run --` in front of each command and they take turns.

```console
$ macq run -- swift test
macq: joined the queue: MyApp, 1a2b3c4d clean
macq: next, waiting for a run outside the queue: xcodebuild (pid 4242); expected start: unknown
macq: starting swift test
...
macq: finished, exit 0, ran 27s

$ macq status
Running: MyApp  1a2b3c4d clean  (/path/to/MyApp)
  swift test
  for 9s, usually 27s
Waiting: 1
  1. [9f3a1c] OtherApp  5e6f7a8b dirty  expected start: 14:05 (in about 18s)
     xcodebuild test -scheme OtherApp  (/path/to/OtherApp)
```

## Install

macOS only. A single Python 3 script with no dependencies (tested with
Python 3.9 and 3.12).

```sh
git clone https://github.com/joshuabragge/macq.git
mkdir -p ~/.local/bin
install -m 755 macq/macq ~/.local/bin/macq   # ~/.local/bin must be on your PATH
```

## Use

```sh
macq run -- <command> [args...]   # wait your turn, run here, return its exit code
macq status                       # running job, queue, expected starts
macq run --next -- <command>      # join at the front of the waiting jobs
macq next <id>                    # move a waiting job to the front
macq move <id> <place>            # move a waiting job to a place (1 is next)
macq --help
```

Waiting can outlast a session's command time limit, so start long waits detached:

```sh
LOG=$(mktemp -t macq)
nohup macq run -- <command> > "$LOG" 2>&1 &
macq status
tail "$LOG"     # the last line is "macq: finished, exit N" when done
```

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
marked `(moved)`. The running job is never moved or stopped: the front of the
queue means next, not now.

macq cannot tell who is typing, so this is a rule you give your agents rather
than a lock: they get in line unless you ask them to reorder.

## How it behaves

- One job at a time, first come first served unless reordered, for one user account.
- Nothing already running is stopped. A job also waits for any `xcodebuild`,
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
- A hung build blocks the queue. `macq status` shows what is being waited on.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `MACQ_HOME` | `~/.macq` | Where the queue state lives. Everyone sharing a queue needs the same value. |
| `MACQ_WATCH` | `xcodebuild,swift-test,ci-local.sh` | Outside processes to wait for. Replaces the default list; names ending in `.sh` match shell scripts. |
| `MACQ_POLL` | `1.0` | Seconds between checks. |

The state file records each job's command line and folder, so do not put
secrets in command arguments.

## Tell your coding agent

> Run every xcodebuild and swift test as `macq run -- <command>`. Start long
> waits detached with a log and check `macq status`. Get in line: use
> `--next`, `macq next` or `macq move` only when I ask you to. Never stop
> another session's run.

## Test

```sh
tests/run.sh    # fake jobs only; does not touch your real queue
```

## License

MIT. See [LICENSE](LICENSE).
