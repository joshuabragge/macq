# Changelog

All notable changes to macq are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are tagged `v<major.minor>`.

## [Unreleased]

### Added

- `macq slots <n>` lets several jobs run at once. A job runs beside others only if it says
  `--shared` or `--use`. Update every copy of macq before raising it above 1.
- `--use label=choice,choice` names what a job needs (simulators, ports, databases,
  devices); macq picks a free one and passes it to the command.
- The menu bar app and Paseo badge show every running job. `status --json` adds `slots`,
  `running_all`, `shared`, `needs` and `using`.
- `macq status --json` is now a versioned public contract (queue-state schema v1,
  `docs/schemas/queue-state-v1.md`), with compatibility rules for consumers and adapter
  etiquette for widgets and agents. (#4)
- Every queue entry carries a `session` identity stamp (from `OPENCODE_SESSION_ID` or
  similar), so widgets and agents can answer "where am I", not just "where is everyone". (#4)
- A Paseo plugin (`paseo-plugin/`) shows live queue status as a workspace row badge in the
  Paseo sidebar: rank and ETA for queued jobs, time remaining for running builds, styled to
  match the menu bar glyph. (#7)

## [1.1] — 2026-12-26

### Added

- Settings in the menu bar app: notification choice and polling.

### Changed

- Reworked the settings after review: one notification choice; dropped Pause, interval and
  Check now. (#3)
- README points at the v1.1 download.

## [1.0] — 2026-12-26

- First tagged release: the shared build and test queue (`macq`), queue reordering and
  cancelling, `status --json`, and the menu bar app with the animated panel.
