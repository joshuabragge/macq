// What the panel and the menu bar item show, worked out from a status. No views here.
import Foundation

enum Icon: String { case idle, busy, failed, error }

struct Hero: Equatable {
    let id, name, sub, big, bigNote, detail, tooltip: String
    /// How far through the usual time, nil when there is no usual time.
    let fraction: Double?
    let overdue: Bool
}

struct WaitRow: Equatable, Identifiable {
    let id: String
    let place: Int
    let name, sub: String
    /// Clock time and wait, both nil when the start is unknown.
    let at, wait: String?
    let tooltip: String
    var canFront: Bool { place > 1 }
}

struct RecentRow: Equatable, Identifiable {
    enum Mark: String { case passed = "✓", failed = "✕", other = "–" }
    let id: String
    let mark: Mark
    let name, project, meta, tooltip: String
}

struct Notice: Equatable {
    let title, detail: String
}

struct Presentation: Equatable {
    var icon: Icon = .idle
    var title = ""
    var tooltip = "Nothing running"
    var summary = "Idle"
    var progress = 0.0
    /// One card per running job, the one that started first first.
    var heroes: [Hero] = []
    var waiting: [WaitRow] = []
    var notice: Notice? = nil
    var outside: [String] = []
    var isClear = false
    var recent: [RecentRow] = []
    /// When macq took the status shown; failures up to then have been on screen once it is read.
    var asOf: Double? = nil
}

/// Whole minutes, rounded down.
func span(_ seconds: Double) -> String {
    let minutes = Int(seconds) / 60
    if minutes < 1 { return "<1m" }
    if minutes < 60 { return "\(minutes)m" }
    return String(format: "%dh%02dm", minutes / 60, minutes % 60)
}

/// The script or tool a command is about, for a narrow menu.
func programLabel(_ argv: [String]) -> String {
    var args = argv[...]
    if args.first.map({ ($0 as NSString).lastPathComponent }) == "env" {
        args = args.dropFirst().drop {
            $0.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
        }
    }
    guard let first = args.first else { return "command" }
    let name = (first as NSString).lastPathComponent
    let rest = args.dropFirst()
    if ["sh", "bash", "zsh", "dash"].contains(name) {
        for argument in rest {
            if !argument.hasPrefix("-") { return (argument as NSString).lastPathComponent }
            if !argument.hasPrefix("--") && argument.contains("c") { break }
        }
        return name
    }
    if name == "swift", rest.first == "test" { return "swift test" }
    if name == "xcodebuild" {
        let actions = ["build", "test", "archive", "build-for-testing", "test-without-building"]
        if let action = rest.first(where: actions.contains) { return "xcodebuild \(action)" }
    }
    if name == "python3", rest.first == "-m", let module = rest.dropFirst().first {
        return "python3 \(module)"
    }
    return name
}

func oneLine(_ text: String) -> String {
    text.components(separatedBy: .newlines).joined(separator: " ")
}

/// A name fit for a menu row: one line, at most 40 characters.
func short(_ name: String) -> String {
    let line = oneLine(name)
    return line.count <= 40 ? line : line.prefix(39) + "…"
}

/// The project and program, as under a job's name.
func subtitle(_ project: String, _ argv: [String]) -> String {
    "\(short(project)) · \(short(programLabel(argv)))"
}

func jobTooltip(_ argv: [String], _ cwd: String?) -> String {
    var command = oneLine(argv.joined(separator: " "))
    if command.count > 300 { command = command.prefix(299) + "…" }
    return cwd.map { "\(command) — \(oneLine($0))" } ?? command
}

/// The worktree or folder a job runs in: what tells apart jobs that run the same script.
func placeName(_ cwd: String?, _ project: String) -> String {
    guard let cwd else { return short(project) }
    let parts = (cwd as NSString).pathComponents
    if let at = parts.lastIndex(of: "worktrees"), at > 0, parts[at - 1] == ".claude",
       at + 1 < parts.count {
        return short(parts[at + 1])
    }
    return short(parts.last ?? project)
}

func clockTime(_ time: Double) -> String {
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "HH:mm"
    return clock.string(from: Date(timeIntervalSince1970: time))
}

/// Says when the status was read once it is older than two checks, so old data never passes as live.
func staleNote(asOf: Double?, now: Double) -> String? {
    guard let asOf, now - asOf > 20 else { return nil }
    return "Checked \(clockTime(asOf))"
}

private let failures: Set = ["failed", "timed_out", "lost"]
private let recentShown = 3

/// The newest results; an unseen failure is never left out, or the icon's dot would go unexplained.
private func recentRows(_ recent: [Status.Recent], seen: Double) -> [RecentRow] {
    func unseen(_ job: Status.Recent) -> Bool {
        failures.contains(job.outcome) && job.endedAt > seen
    }
    var chosen = Array(recent.prefix(recentShown))
    if !chosen.contains(where: unseen), let missed = recent.first(where: unseen) {
        chosen[chosen.count - 1] = missed
    }
    var used: [String: Int] = [:]
    return chosen.map { job in
        let mark: RecentRow.Mark =
            job.outcome == "passed" ? .passed : failures.contains(job.outcome) ? .failed : .other
        let outcome = job.outcome.replacingOccurrences(of: "_", with: " ")
        let lead = mark == .passed ? job.ranSeconds.map(span) ?? outcome : outcome
        let base = "\(job.id ?? job.project) \(job.endedAt)"
        used[base, default: 0] += 1
        return RecentRow(
            id: "\(base) \(used[base]!)", mark: mark,
            name: placeName(job.cwd, job.project), project: short(job.project),
            meta: "\(lead) · \(clockTime(job.endedAt))",
            tooltip: "\(outcome) — \(jobTooltip(job.argv, job.cwd))")
    }
}

private func hero(_ job: Status.Running) -> Hero {
    let elapsed = span(job.runningSeconds)
    var big = elapsed, note = "so far", detail = "no usual time yet"
    var fraction: Double? = nil
    var overdue = false
    if let usual = job.usualSeconds, usual > 0 {
        fraction = min(1, job.runningSeconds / usual)
        if usual > job.runningSeconds {
            big = span(usual - job.runningSeconds)
            note = "left, usually"
            detail = "\(elapsed) so far · usual run \(span(usual))"
        } else {
            overdue = true
            detail = "past the usual time · usual run \(span(usual))"
        }
    }
    if job.ownerGone == true { detail += " (owner gone)" }
    return Hero(id: job.id, name: placeName(job.cwd, job.project),
                sub: ([subtitle(job.project, job.argv)]
                    + (job.using ?? []).map { oneLine("\($0.label)=\($0.choice)") })
                    .joined(separator: " · "),
                big: big, bigNote: note, detail: detail,
                tooltip: jobTooltip(job.argv, job.cwd), fraction: fraction, overdue: overdue)
}

func present(_ result: Result<Status, FetchError>, seen: Double) -> Presentation {
    var shown = Presentation()
    let status: Status
    switch result {
    case .success(let found):
        status = found
    case .failure(let error):
        let reason: String
        switch error {
        case .cannotRun(let path): reason = "Cannot run macq at \(path)"
        case .unreadable: reason = "Cannot read macq status"
        case .unsupported(let version): reason = "macq status version \(version) is not supported"
        }
        shown.icon = .error
        shown.tooltip = reason
        shown.summary = "Not connected"
        shown.notice = Notice(title: reason, detail: "Trying again every 10s.")
        return shown
    }

    let queued = status.waiting.count
    let running = status.runningAll ?? status.running.map { [$0] } ?? []
    shown.heroes = running.map(hero)
    /// Seconds a job probably has left: none once overdue, for ever without a usual time.
    func left(_ job: Status.Running) -> Double {
        guard let usual = job.usualSeconds, usual > 0 else { return .infinity }
        return max(0, usual - job.runningSeconds)
    }
    // the menu bar has room for one: the job closest to finishing
    if let job = running.min(by: { left($0) < left($1) }) {
        let card = hero(job)
        shown.progress = card.fraction ?? 0
        shown.title = card.overdue ? card.big + "+" : card.big
        shown.tooltip = card.bigNote == "so far" ? "\(card.big) so far" : "about \(card.big) left"
        shown.summary = running.count == 1 ? "Running" : "\(running.count) running"
    }
    shown.waiting = status.waiting.map { job in
        waitRow(job, generatedAt: status.generatedAt)
    }
    if queued > 0 {
        shown.title = shown.title.isEmpty ? "\(queued)" : "\(shown.title) · \(queued)"
        if let wait = status.waiting.last?.startsInSeconds {
            shown.summary = "Last starts about \(clockTime(status.generatedAt + wait))"
        } else {
            shown.summary = "\(queued) waiting"
        }
    }

    func folder(_ build: Status.Outside) -> String {
        short(build.cwd.map { ($0 as NSString).lastPathComponent } ?? "unknown folder")
    }
    let names = status.outside?.map { short($0.name) } ?? []
    if let outside = status.outside {
        if status.running == nil, queued > 0, let first = outside.first {
            let jobs = queued == 1 ? "1 job starts" : "\(queued) jobs start"
            shown.notice = Notice(
                title: "Waiting on \(short(first.name))",
                detail: "Started without macq in \(folder(first)). \(jobs) when it ends.")
        } else {
            shown.outside = outside.map { "\(short($0.name)) in \(folder($0))" }
        }
    } else {
        shown.notice = Notice(title: "Could not list processes",
                              detail: "Builds started without macq may not be shown.")
    }
    if status.running == nil {
        if status.outside == nil {
            shown.tooltip = "could not list processes"
        } else if !names.isEmpty {
            shown.tooltip = "\(names.joined(separator: ", ")) running outside the queue"
            if queued == 0 { shown.summary = "Outside the queue" }
        }
    }
    shown.isClear = status.running == nil && queued == 0 && status.outside?.isEmpty == true
    shown.recent = recentRows(status.recent, seen: seen)
    let unseen = status.recent.contains { failures.contains($0.outcome) && $0.endedAt > seen }
    let busy = status.running != nil || queued > 0 || !names.isEmpty
    shown.icon = unseen ? .failed : busy ? .busy : .idle
    shown.asOf = status.generatedAt
    return shown
}

private func waitRow(_ job: Status.Waiting, generatedAt: Double) -> WaitRow {
    WaitRow(id: job.id, place: job.place, name: placeName(job.cwd, job.project),
            sub: subtitle(job.project, job.argv),
            at: job.startsInSeconds.map { clockTime(generatedAt + $0) },
            wait: job.startsInSeconds.map { $0 < 1 ? "now" : "in \(span($0))" },
            tooltip: jobTooltip(job.argv, job.cwd))
}

// MARK: - notifications

enum Notify: String, CaseIterable { case off, failures, all }

struct Banner: Equatable {
    let id, title, body: String
    let sound: Bool
}

/// The banners a status calls for, oldest first, and the new mark: the end of the newest result
/// handled, announced or not, so changing the choice replays nothing. With no mark yet, as at
/// launch, everything is caught up silently.
func announcements(_ status: Status, _ notify: Notify, through: Double?)
    -> (banners: [Banner], through: Double) {
    let newest = status.recent.map(\.endedAt).max() ?? 0
    guard let through else { return ([], newest) }
    let due = status.recent.filter { job in
        job.endedAt > through
            && (notify == .all || notify == .failures && failures.contains(job.outcome))
    }
    let banners = due.sorted { $0.endedAt < $1.endedAt }.map { job in
        Banner(id: "\(job.id ?? job.project) \(job.endedAt)",
               title: "\(placeName(job.cwd, job.project)): "
                   + job.outcome.replacingOccurrences(of: "_", with: " "),
               body: subtitle(job.project, job.argv), sound: failures.contains(job.outcome))
    }
    return (banners, max(through, newest))
}

// MARK: - text mode, for tests

func render(_ shown: Presentation, now: Double? = nil) -> String {
    var lines = ["icon: \(shown.icon.rawValue)", "title: \(shown.title)",
                 "tooltip: \(shown.tooltip)", "summary: \(shown.summary)",
                 String(format: "glyph: %.2f %d", shown.progress, shown.waiting.count)]
    if let asOf = shown.asOf { lines.append("as of: \(Int(asOf))") }
    if let now, let note = staleNote(asOf: shown.asOf, now: now) { lines.append("header: \(note)") }
    lines.append("")
    func tip(_ text: String) { lines.append("    ? " + oneLine(text)) }
    if let notice = shown.notice {
        lines += ["Notice: \(notice.title)", "  \(notice.detail)"]
    }
    if !shown.heroes.isEmpty { lines.append("Running") }
    for job in shown.heroes {
        lines += ["  \(job.name)  ·  \(job.big) \(job.bigNote)", "  \(job.sub)", "  \(job.detail)"]
        tip(job.tooltip)
    }
    if shown.isClear { lines.append("Queue is clear") }
    if !shown.waiting.isEmpty { lines.append("Waiting") }
    for row in shown.waiting {
        let start = [row.at, row.wait].compactMap { $0 }.map { "  " + $0 }.joined()
        lines.append("  \(row.place)  \(row.name) — \(row.sub)\(start)"
                     + (row.canFront ? " [front]" : " [front off]"))
        tip(row.tooltip)
    }
    if !shown.outside.isEmpty { lines.append("Outside the queue") }
    lines += shown.outside.map { "  " + $0 }
    if !shown.recent.isEmpty { lines.append("Recent") }
    for row in shown.recent {
        lines.append("  \(row.mark.rawValue) \(row.name) — \(row.project)  \(row.meta)")
        tip(row.tooltip)
    }
    return lines.joined(separator: "\n")
}
