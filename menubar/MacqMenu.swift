// macq menu bar app. Reads `macq status --json` and never touches the queue's files.
import AppKit
import Foundation

// MARK: - status from macq

struct Status: Decodable {
    struct Running: Decodable {
        let id: String
        let project: String
        let argv: [String]
        let cwd: String?
        let runningSeconds: Double
        let usualSeconds: Double?
        let ownerGone: Bool?
    }
    struct Waiting: Decodable {
        let id: String
        let place: Int
        let project: String
        let argv: [String]
        let cwd: String?
        let startsInSeconds: Double?
    }
    struct Outside: Decodable {
        let name: String
        let cwd: String?
    }
    struct Recent: Decodable {
        let project: String
        let argv: [String]
        let cwd: String?
        let outcome: String
        let startedAt: Double?
        let endedAt: Double
        let ranSeconds: Double?
    }
    let recent: [Recent]
    let running: Running?
    let waiting: [Waiting]
    let outside: [Outside]?
}

enum FetchError: Error {
    case cannotRun(String)
    case unreadable
    case unsupported(Int)
}

var macqPath: String {
    ProcessInfo.processInfo.environment["MACQ_BIN"]
        ?? NSString(string: "~/.local/bin/macq").expandingTildeInPath
}

/// Runs macq and waits for it, stopping it if it hangs. nil when it cannot be started.
func runMacq(_ arguments: [String]) -> (code: Int32, out: Data, err: Data)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: macqPath)
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do { try process.run() } catch { return nil }
    let stop = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: stop)
    var errors = Data()
    let drained = DispatchGroup()
    DispatchQueue.global().async(group: drained) {
        errors = err.fileHandleForReading.readDataToEndOfFile()
    }
    let output = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    drained.wait()
    stop.cancel()
    return (process.terminationStatus, output, errors)
}

func fetch() -> Result<Status, FetchError> {
    struct Version: Decodable { let version: Int }
    guard let done = runMacq(["status", "--json"]) else { return .failure(.cannotRun(macqPath)) }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard done.code == 0, let found = try? decoder.decode(Version.self, from: done.out) else {
        return .failure(.unreadable)
    }
    guard found.version == 1 else { return .failure(.unsupported(found.version)) }
    guard let status = try? decoder.decode(Status.self, from: done.out) else {
        return .failure(.unreadable)
    }
    return .success(status)
}

enum Action: String { case next, cancel }

/// nil when macq did it, otherwise why not, in macq's words.
func perform(_ action: Action, _ jobID: String) -> String? {
    guard let done = runMacq([action.rawValue, jobID]) else { return "Cannot run macq at \(macqPath)" }
    if done.code == 0 { return nil }
    let said = String(decoding: done.err, as: UTF8.self)
        .replacingOccurrences(of: "macq: ", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return said.isEmpty ? "macq exited with \(done.code)" : said
}

// MARK: - what to show

enum Icon: String { case idle, busy, failed, error }

struct Row {
    let text: String
    var tooltip: String? = nil
    var jobID: String? = nil
    var canMoveFront = false
    var isHeader = false
}

struct Presentation {
    let icon: Icon
    let title: String
    let tooltip: String
    let rows: [Row]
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

func shortName(_ project: String) -> String {
    project.count <= 40 ? project : project.prefix(39) + "…"
}

func jobTooltip(_ argv: [String], _ cwd: String?) -> String {
    var command = oneLine(argv.joined(separator: " "))
    if command.count > 300 { command = command.prefix(299) + "…" }
    return cwd.map { "\(command) — \(oneLine($0))" } ?? command
}

func present(_ result: Result<Status, FetchError>, seen: Double) -> Presentation {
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
        return Presentation(icon: .error, title: "", tooltip: reason, rows: [Row(text: reason)])
    }

    var rows: [Row] = []
    var title = "", tooltip = "Nothing running"
    let queued = status.waiting.count

    if let job = status.running {
        let elapsed = span(job.runningSeconds)
        var detail = "\(elapsed) so far"
        title = elapsed
        tooltip = detail
        if let usual = job.usualSeconds {
            if usual > job.runningSeconds {
                title = span(usual - job.runningSeconds)
                tooltip = "about \(title) left"
                detail = "\(elapsed) of about \(span(usual))"
            } else {
                detail += ", usually \(span(usual))"
            }
        }
        if job.ownerGone == true { detail += " (owner gone)" }
        let tip = jobTooltip(job.argv, job.cwd)
        rows.append(Row(text: "Running", isHeader: true))
        rows.append(Row(text: shortName(job.project), tooltip: tip))
        rows.append(Row(text: "\(programLabel(job.argv)) · \(detail)", tooltip: tip))
    }
    if queued > 0 {
        title = title.isEmpty ? "\(queued)" : "\(title) · \(queued)"
        rows.append(Row(text: "Waiting", isHeader: true))
        for job in status.waiting {
            var text = "\(job.place)  \(shortName(job.project)) · \(programLabel(job.argv))"
            if let wait = job.startsInSeconds {
                text += wait < 1 ? "  now" : "  in \(span(wait))"
            }
            rows.append(Row(text: text, tooltip: jobTooltip(job.argv, job.cwd), jobID: job.id,
                            canMoveFront: job.place > 1))
        }
    }
    if let outside = status.outside {
        if !outside.isEmpty { rows.append(Row(text: "Outside the queue", isHeader: true)) }
        for build in outside {
            let folder = build.cwd.map { ($0 as NSString).lastPathComponent } ?? "unknown folder"
            let blocking = queued > 0 ? " (queue is waiting on it)" : ""
            rows.append(Row(text: "\(build.name) in \(folder)\(blocking)", tooltip: build.cwd))
        }
    } else {
        rows.append(Row(text: "Outside the queue", isHeader: true))
        rows.append(Row(text: "could not list processes"))
    }
    if status.running == nil && queued == 0 && status.outside?.isEmpty == true {
        rows.append(Row(text: "Nothing running"))
    }

    let failures: Set = ["failed", "timed_out", "lost"]
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "HH:mm"
    if !status.recent.isEmpty { rows.append(Row(text: "Recent", isHeader: true)) }
    for job in status.recent.prefix(5) {
        let mark = job.outcome == "passed" ? "✓" : failures.contains(job.outcome) ? "✕" : "–"
        let ran = job.ranSeconds.map(span)
            ?? (job.startedAt == nil ? "did not run" : "time unknown")
        let at = clock.string(from: Date(timeIntervalSince1970: job.endedAt))
        let outcome = job.outcome.replacingOccurrences(of: "_", with: " ")
        rows.append(Row(
            text: "\(mark) \(shortName(job.project)) · \(programLabel(job.argv))  \(ran)  \(at)",
            tooltip: "\(outcome) — \(jobTooltip(job.argv, job.cwd))"))
    }
    let unseen = status.recent.contains { failures.contains($0.outcome) && $0.endedAt > seen }

    let busy = status.running != nil || queued > 0
    return Presentation(icon: unseen ? .failed : busy ? .busy : .idle, title: title, tooltip: tooltip, rows: rows)
}

// MARK: - text mode, for tests

func render(_ shown: Presentation) -> String {
    var lines = ["icon: \(shown.icon.rawValue)", "title: \(shown.title)",
                 "tooltip: \(shown.tooltip)", ""]
    for row in shown.rows {
        var line = row.isHeader ? row.text : "  " + row.text
        if row.jobID != nil { line += row.canMoveFront ? " [front]" : " [front off]" }
        lines.append(line)
        if let tip = row.tooltip { lines.append("    ? " + oneLine(tip)) }
    }
    return lines.joined(separator: "\n")
}

// MARK: - entry

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--render" {
    var seen = 0.0
    if arguments.count == 3, arguments[1] == "--seen" { seen = Double(arguments[2]) ?? 0 }
    print(render(present(fetch(), seen: seen)))
    exit(0)
}
if arguments.first == "--act", arguments.count == 3, let action = Action(rawValue: arguments[1]) {
    if let problem = perform(action, arguments[2]) {
        print(problem)
        exit(1)
    }
    exit(0)
}
