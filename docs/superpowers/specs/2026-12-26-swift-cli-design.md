# macq in Swift: design

## Why
To ship macq in a disk image. The command was a Python script, and a Mac without developer
tools has no `python3`.

## Approaches
* **Rewrite in Swift (chosen).** One self-contained binary, signed along with the app. The cost
  is porting locking, signal and process code.
* **Bundle Python.** No port, but a much bigger download, many binaries to sign and Python
  updates to carry.
* **Require Apple's command line tools.** Little work, but not self-contained.

## Decisions
* A port, not a redesign: same commands, output, exit codes, `status --json` and files.
* Old and new copies share `~/.macq`, so history keys are written byte for byte as before, and
  fields a copy does not know are kept.
* Processes are still read from `ps`, so start times compare equal across old and new copies.
* The app bundles the binary and runs that copy. Install command line tool links
  `~/.local/bin/macq` to it.
* The tests run macq as a command. `MACQ_PS` lets them stand in for `ps`.

## Not in this change
Universal app build, version number, icon, Developer ID signing, notarizing and the disk image.
`cli/build.sh --universal` exists for that work.
