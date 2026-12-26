// macq menu bar app. Reads `macq status --json` and never touches the queue's files.
import AppKit
import Foundation
import ServiceManagement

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
    let generatedAt: Double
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
func performAction(_ action: Action, _ jobID: String) -> String? {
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
    /// Columns after the text: a start time, or a duration and a clock time.
    var trailing: [String] = []
    /// What to call the job when asking before cancelling it.
    var name: String? = nil
    var tooltip: String? = nil
    var jobID: String? = nil
    var canMoveFront = false
    var isHeader = false
    /// A second line about the row above it, drawn quieter.
    var isDetail = false
}

struct Presentation {
    let icon: Icon
    let title: String
    let tooltip: String
    let rows: [Row]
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
        rows.append(Row(text: short(job.project), tooltip: tip))
        rows.append(Row(text: "\(short(programLabel(job.argv))) · \(detail)", tooltip: tip, isDetail: true))
    }
    if queued > 0 {
        title = title.isEmpty ? "\(queued)" : "\(title) · \(queued)"
        rows.append(Row(text: "Waiting", isHeader: true))
        for job in status.waiting {
            let name = "\(short(job.project)) · \(short(programLabel(job.argv)))"
            var trailing: [String] = []
            if let wait = job.startsInSeconds { trailing = [wait < 1 ? "now" : "in \(span(wait))"] }
            rows.append(Row(text: "\(job.place)  \(name)", trailing: trailing, name: name,
                            tooltip: jobTooltip(job.argv, job.cwd), jobID: job.id,
                            canMoveFront: job.place > 1))
        }
    }
    if let outside = status.outside {
        if !outside.isEmpty { rows.append(Row(text: "Outside the queue", isHeader: true)) }
        for build in outside {
            let folder = build.cwd.map { ($0 as NSString).lastPathComponent } ?? "unknown folder"
            let blocking = queued > 0 ? " (queue is waiting on it)" : ""
            rows.append(Row(text: "\(short(build.name)) in \(short(folder))\(blocking)",
                            tooltip: build.cwd.map(oneLine)))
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
            text: "\(mark) \(short(job.project)) · \(short(programLabel(job.argv)))",
            trailing: [ran, at],
            tooltip: "\(outcome) — \(jobTooltip(job.argv, job.cwd))"))
    }
    let unseen = status.recent.contains { failures.contains($0.outcome) && $0.endedAt > seen }

    let outsideNames = status.outside?.map { short($0.name) } ?? []
    if status.running == nil {
        if status.outside == nil {
            tooltip = "could not list processes"
        } else if !outsideNames.isEmpty {
            tooltip = "\(outsideNames.joined(separator: ", ")) running outside the queue"
        }
    }
    let busy = status.running != nil || queued > 0 || !outsideNames.isEmpty
    return Presentation(icon: unseen ? .failed : busy ? .busy : .idle, title: title, tooltip: tooltip, rows: rows,
                        asOf: status.generatedAt)
}

// MARK: - text mode, for tests

func render(_ shown: Presentation) -> String {
    var lines = ["icon: \(shown.icon.rawValue)", "title: \(shown.title)",
                 "tooltip: \(shown.tooltip)"]
    if let asOf = shown.asOf { lines.append("as of: \(Int(asOf))") }
    lines.append("")
    for row in shown.rows {
        let text = ([row.text] + row.trailing).joined(separator: "  ")
        var line = row.isHeader ? text : "  " + text
        if row.jobID != nil { line += row.canMoveFront ? " [front]" : " [front off]" }
        lines.append(line)
        if let tip = row.tooltip { lines.append("    ? " + oneLine(tip)) }
    }
    return lines.joined(separator: "\n")
}

// MARK: - menu bar

final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var latest: Result<Status, FetchError>?
    private var drawn: [String] = []
    private var drawnAsOf: Double = 0
    private var fetching = false
    private var again = false
    private var isOpen = false
    private let font = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)

    /// When the menu was last opened; failures after this mark the icon.
    private var seen: Double {
        get { UserDefaults.standard.double(forKey: "seen") }
        set { UserDefaults.standard.set(newValue, forKey: "seen") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: "seen") == nil { seen = Date().timeIntervalSince1970 }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.font = font
        item.button?.imagePosition = .imageLeading
        item.button?.image = image(.idle)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        rebuild([Row(text: "Loading…")])
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    private func refresh() {
        if fetching { return }
        fetching = true
        DispatchQueue.global().async {
            let result = fetch()
            DispatchQueue.main.async {
                self.fetching = false
                self.latest = result
                self.show()
                if self.again {
                    self.again = false
                    self.refresh()
                }
            }
        }
    }

    /// For after an action: a status already being read may predate it.
    private func refreshAgain() {
        if fetching { again = true } else { refresh() }
    }

    private func show() {
        guard let latest else { return }
        let shown = present(latest, seen: seen)
        item.button?.image = image(shown.icon)
        item.button?.appearsDisabled = shown.icon == .idle && shown.title.isEmpty
        item.button?.title = shown.title.isEmpty ? "" : " " + shown.title
        item.button?.toolTip = shown.tooltip
        if !isOpen {
            rebuild(shown.rows)
            drawnAsOf = shown.asOf ?? drawnAsOf
        } else if shape(shown.rows) == drawn {
            // same jobs in the same places: change the words, move nothing
            for (entry, title) in zip(menu.items, titles(shown.rows)) {
                if let title { entry.attributedTitle = title }
            }
            for (entry, row) in zip(menu.items, shown.rows) { entry.toolTip = row.tooltip }
            drawnAsOf = shown.asOf ?? drawnAsOf
            seen = max(seen, drawnAsOf)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        seen = max(seen, drawnAsOf)
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        // later, so the clicked item's action still finds its item
        DispatchQueue.main.async { self.show() }
    }

    private func shape(_ rows: [Row]) -> [String] {
        rows.map { "\($0.isHeader) \($0.jobID ?? "-") \($0.canMoveFront)" }
    }

    /// Titles with their trailing columns lined up. nil for headers, which keep their own style.
    private func titles(_ rows: [Row]) -> [NSAttributedString?] {
        func width(_ text: String) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        let columned = rows.filter { !$0.trailing.isEmpty }
        let count = columned.map(\.trailing.count).max() ?? 0
        var edge = columned.map { width($0.text) }.max() ?? 0
        var stops: [NSTextTab] = []
        for column in 0..<count {
            let widest = columned.compactMap {
                $0.trailing.count > column ? width($0.trailing[column]) : nil
            }.max() ?? 0
            edge += 20 + widest
            stops.append(NSTextTab(textAlignment: .right, location: edge))
        }
        let style = NSMutableParagraphStyle()
        style.tabStops = stops
        return rows.map { row in
            if row.isHeader { return nil }
            return NSAttributedString(
                string: ([row.text] + row.trailing).joined(separator: "\t"),
                attributes: [.font: font, .paragraphStyle: style,
                             .foregroundColor: row.isDetail ? NSColor.secondaryLabelColor
                                                            : NSColor.labelColor])
        }
    }

    private func rebuild(_ rows: [Row]) {
        menu.removeAllItems()
        for (row, title) in zip(rows, titles(rows)) {
            let entry = NSMenuItem(title: row.text, action: nil, keyEquivalent: "")
            if row.isHeader {
                if #available(macOS 14.0, *) {
                    menu.addItem(.sectionHeader(title: row.text))
                    continue
                }
                entry.isEnabled = false
            }
            entry.attributedTitle = title
            entry.toolTip = row.tooltip
            if let id = row.jobID {
                let actions = NSMenu()
                actions.autoenablesItems = false
                let front = command("Move to Front", #selector(moveToFront(_:)), [id])
                front.isEnabled = row.canMoveFront
                actions.addItem(front)
                actions.addItem(command("Cancel Job…", #selector(cancelJob(_:)),
                                        [id, row.name ?? row.text]))
                entry.submenu = actions
            }
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let login = command("Open at Login", #selector(toggleLogin), nil)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(command("Quit", #selector(quit), nil))
        drawn = shape(rows)
    }

    private func command(_ title: String, _ action: Selector, _ value: [String]?) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = value
        return entry
    }

    private func image(_ icon: Icon) -> NSImage? {
        let name = icon == .error ? "exclamationmark.triangle" : "hammer"
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: "macq")
        else { return nil }
        if icon != .failed {
            symbol.isTemplate = true
            return symbol
        }
        // a dot cut into the corner: a shape, so it reads without color
        let marked = NSImage(size: symbol.size, flipped: false) { frame in
            symbol.draw(in: frame)
            let dot = NSRect(x: frame.maxX - 7, y: frame.maxY - 7, width: 7, height: 7)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        marked.isTemplate = true
        marked.accessibilityDescription = "macq, a job failed"
        return marked
    }

    @objc private func moveToFront(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? [String] else { return }
        act(.next, value[0])
    }

    @objc private func cancelJob(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? [String] else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Cancel \(value[1])?"
        alert.informativeText = "It leaves the queue and its command does not run."
        alert.addButton(withTitle: "Keep")  // first, so Return keeps the job
        alert.addButton(withTitle: "Cancel Job")
        if alert.runModal() == .alertSecondButtonReturn { act(.cancel, value[0]) }
    }

    private func act(_ action: Action, _ jobID: String) {
        DispatchQueue.global().async {
            let problem = performAction(action, jobID)
            DispatchQueue.main.async {
                self.refreshAgain()
                guard let problem else { return }
                // from the run loop: a modal alert inside this block would stall the refreshes
                RunLoop.main.perform(inModes: [.common]) {
                    self.tell("macq did not do that", problem)
                }
            }
        }
    }

    private func tell(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    @objc private func toggleLogin() {
        let login = SMAppService.mainApp
        do {
            if login.status == .enabled {
                try login.unregister()
            } else {
                try login.register()
                if login.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            tell("Open at Login did not change", error.localizedDescription)
        }
        show()
    }

    @objc private func quit() { NSApp.terminate(nil) }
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
    if let problem = performAction(action, arguments[2]) {
        print(problem)
        exit(1)
    }
    exit(0)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = MenuBar()
application.delegate = delegate
application.run()
