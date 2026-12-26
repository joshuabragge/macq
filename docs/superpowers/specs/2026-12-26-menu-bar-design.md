# macq menu bar app: design

## Why
See at a glance whether something is building, how long it will take and what is next, and
change the order of waiting jobs without opening a terminal.

## Goals
* Glanceable state in the menu bar; detail in one click.
* Move a waiting job to the front, or cancel it.

## Not goals
Notifications, a stop button for the running job, a custom panel or window, history beyond
a few recent results. Nothing about how macq itself queues changes.

## Would count as failure
A guessed time shown as fact, a menu bar item that is wide or constantly changing, or an app
that slows the builds it is watching.

## Approaches
* **Native Swift app (chosen).** One source file built with `swiftc`. Full control of the
  menu, nothing else to install.
* **SwiftBar plugin.** Quicker to write, but needs SwiftBar and gives less control.

## Menu bar item
A template symbol, so it follows light and dark menu bars.

| State | Shows |
|---|---|
| Idle | dimmed symbol |
| Running | symbol and `4m` |
| Running with jobs waiting | symbol and `4m · 2` |
| A job failed, timed out or was lost since the menu was last opened | marked symbol |
| `macq` cannot be run or read | warning symbol; the menu says why |

The time is time left when the usual duration is known and not yet passed, otherwise time
elapsed. Whole minutes (`<1m` under a minute). The menu says which it is:
`4m of about 26m`, `4m so far`, or `31m so far, usually 26m`; the item's tooltip says
`about 22m left` or `4m so far`. A run outside the queue with jobs waiting shows the count.

## Menu
    Running
      <project>
      <program> · 4m of about 26m
    Waiting
      1  <project> · <program>      in 22m  >   Move to Front / Cancel Job...
    Outside the queue
      <program> in <folder> (queue is waiting on it)
    Recent
      ✓ <project> · <program>       1m    12:32
    ---
    Open at Login
    Quit

* Sections with nothing in them are left out. With nothing running or waiting: `Nothing running`.
* `<program>` is the script or tool name (`ci-local.sh`, `swift test`, `xcodebuild build`).
  The full command and folder are in the tooltip.
* No known start time: no estimate is shown.
* Every waiting job is listed; Recent shows five, each with a symbol and a word for the outcome
  in its tooltip.
* `Move to Front` is disabled for the job already first. `Cancel Job...` asks to confirm,
  naming the project and command.
* If macq refuses (the job already started or left), show its message and refresh.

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
