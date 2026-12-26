let usage = #"""
macq: one shared queue for heavy builds and tests on one Mac.

usage:
  macq run -- <command> [args...]   join the queue, wait, run it here, return its exit code
  macq status [--json]              running, waiting, expected starts, recent results
  macq run --next -- <command>      join at the front of the waiting jobs
  macq run --limit 3h -- <command>  stop it if it runs longer than this (default 2h)
  macq cancel <id>                  drop a waiting job
  macq next <id>                    move a waiting job to the front
  macq move <id> <place>            move a waiting job to a place (1 is next)

Get in line by default. --next, next and move are for the owner of the Mac:
coding agents use them only when that person asks, and cancel only jobs they
queued themselves.

Waiting can outlast a session's command time limit. Start it detached and check back:

  LOG=$(mktemp -t macq)
  nohup macq run -- scripts/ci-local.sh > "$LOG" 2>&1 &
  macq status          # your place and expected start
  tail "$LOG"          # "macq: finished, exit N" is the last line when done

Notes:
  * One job at a time, first come first served unless reordered. Run from your own git worktree.
  * <id> is the code in [brackets] in "macq status"; 4 or more characters of it will do.
  * A job run by macq is stopped when it passes its time limit: 2h from when it
    starts, not counting the wait. It gets TERM, then KILL 30s later, and exits
    124. --limit takes 45s, 30m, 2h, 1h30m or none (or set MACQ_LIMIT). Nothing
    else running is ever stopped. cancel only drops waiting jobs (exit 125).
  * A job also waits for any xcodebuild, swift test or ci-local.sh that was
    started without macq.
  * If the commit or clean/dirty state changes while you wait, the output says
    CODE CHANGED. It does not notice new edits to a tree that was already dirty.
  * Expected start is the median of up to 10 successful runs of the same command
    in the same project, else "unknown".
  * Killing your own "macq run" leaves the queue, and passes the signal to your command
    and everything it started. The slot is freed once they have all gone.
  * Inside an xcodebuild, swift test or ci-local.sh started without macq, "macq run"
    runs at once rather than waiting on its own parent.
  * State is in ~/.macq/ (override: MACQ_HOME).

"""#
