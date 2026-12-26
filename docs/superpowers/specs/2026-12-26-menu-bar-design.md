# macq menu bar app: design

## Why
See at a glance whether something is building, how long it will take and what is next, and
change the order of waiting jobs without opening a terminal.

## Goals
* Glanceable state in the menu bar; detail in one click.
* Move a waiting job to the front, or cancel it.

## Not goals
Notifications, a stop button for the running job, history beyond
a few recent results. Nothing about how macq itself queues changes.

## Would count as failure
A guessed time shown as fact, a menu bar item that is wide or constantly changing, or an app
that slows the builds it is watching.

## Approaches
* **Native Swift app (chosen).** One source file built with `swiftc`. Full control of the
  menu, nothing else to install.
* **SwiftBar plugin.** Quicker to write, but needs SwiftBar and gives less control.

## Panel redesign
The first version used a standard menu. It was replaced by a custom SwiftUI panel, which
reverses the earlier "no custom panel" non-goal, to show progress, worktree names and
start times, and to animate changes. The cost: keyboard and VoiceOver behavior the menu
gave for free is now the app's job.

Principle: calm technology. Color only for what needs attention; motion only to show
what changed; nothing animates while the panel is closed or under Reduce Motion.

* Menu bar: a template glyph (progress bar over two queue lines) with `4m`, `4m · 2` or
  `31m+`; a dot for an unseen failure; a warning triangle if macq cannot be read.
* Panel, top to bottom: when the last job starts; a notice if the queue is held or macq
  cannot be read; the running job; waiting jobs with start times; outside builds; three
  results (an unseen failure is never left out); Open at login and Quit.
* Jobs are named for their worktree (`.claude/worktrees/<name>`), else their folder.
* Waiting rows offer Run next and cancel on hover, by right-click and as VoiceOver
  actions. Cancel confirms in place, and Return keeps the job.
* No finish time for the whole queue: `status --json` does not say how long the last job
  usually takes.
* Motion: panel opens 260ms from the icon, rows reorder on a 420ms spring, hover 150ms,
  result marks draw in 380ms, a slow light crosses the progress bar.

## How it works
* Reads `macq status --json` (version 1). Acts with `macq next <id>` and `macq cancel <id>`.
  It never reads or writes the state files itself.
* Runs `~/.local/bin/macq` (override: `MACQ_BIN`), since apps do not inherit the shell PATH.
* Refreshes about every 10s, and when the menu opens. Never two status calls at once.
* No Dock icon. Code and `install.sh` live in `menubar/`; the script builds an app bundle,
  signs it locally and puts it in `~/Applications`.

## Testing
The app has a mode that reads status JSON and prints the title and menu as text, so tests can
cover each state without a screen. Menu clicks and Open at Login are checked by hand. Builds
and tests run through `macq run`.

## Left to the builder
The exact symbols, spacing and column alignment.
