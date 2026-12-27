// The shared state: who is waiting, who is running, and how past runs went.
import Foundation

let defaultWatch = ["xcodebuild", "swift-test", "ci-local.sh"]
let keepDurations = 10
let keepRecent = 50, shownRecent = 5
let defaultLimit = 2 * 60 * 60  // several times the half hour a full CI run usually takes
let timedOutCode = 124, cancelledCode = 125
let maxCommands = 200
let shownID = 6, shortestID = 4  // long enough that an id is never mistaken for a place

let home: String = {
    var path = environmentValue("MACQ_HOME") ?? "~/.macq"
    if path == "~" || path.hasPrefix("~/") {
        let user = environmentValue("HOME") ?? String(cString: getpwuid(getuid())!.pointee.pw_dir)
        path = user + path.dropFirst()
    }
    return path
}()
let pollSeconds = environmentValue("MACQ_POLL").flatMap { Double($0) } ?? 1.0
let grace = environmentValue("MACQ_GRACE").flatMap { Double($0) } ?? 30.0  // TERM to KILL
let watched = environmentValue("MACQ_WATCH")?.components(separatedBy: ",") ?? defaultWatch

func say(_ message: String) {
    fputs("macq: \(message)\n", stderr)
}

func fail(_ message: String) -> Never {
    say(message)
    exit(1)
}

// MARK: - a job, as stored

typealias Job = Object

extension Object {
    var id: String { self["id"]?.string ?? "" }
    var shortID: String { String(id.prefix(shownID)) }
    var status: String { self["status"]?.string ?? "" }
    var seq: Int { self["seq"]?.int ?? 0 }
    var pid: pid_t { pid_t(self["pid"]?.int ?? 0) }
    var childPID: pid_t? { self["child_pid"]?.int.map { pid_t($0) } }
    var project: String { self["project"]?.string ?? "" }
    var cwd: String { self["cwd"]?.string ?? "" }
    var key: String { self["key"]?.string ?? "" }
    var argv: [String] { self["argv"]?.array?.compactMap(\.string) ?? [] }
    /// Seconds, or nil for no limit.
    var limit: Int? { self["limit"]?.int.flatMap { $0 > 0 ? $0 : nil } }
    var stopping: Tree {
        var tree = Tree()
        if let stored = self["stopping"]?.object {
            for key in stored.keys { if let pid = pid_t(key) { tree[pid] = stored[key]?.string } }
        }
        return tree
    }
}

// MARK: - the file

struct State {
    var root: Object

    var jobs: [Job] {
        get { root["jobs"]?.array?.compactMap(\.object) ?? [] }
        set { root["jobs"] = .array(newValue.map { .object($0) }) }
    }
    var history: Object {
        get { root["history"]?.object ?? Object() }
        set { root["history"] = .object(newValue) }
    }
    var recent: [Object] {
        get { root["recent"]?.array?.compactMap(\.object) ?? [] }
        set { root["recent"] = .array(newValue.map { .object($0) }) }
    }
    var nextSeq: Int {
        get { root["next_seq"]?.int ?? 1 }
        set { root["next_seq"] = .int(newValue) }
    }

    static var empty: State {
        State(root: Object([("next_seq", .int(1)), ("jobs", .array([])), ("history", .object(Object()))]))
    }

    var waiting: [Job] {
        jobs.filter { $0.status == "waiting" }.enumerated()
            .sorted { ($0.element.seq, $0.offset) < ($1.element.seq, $1.offset) }.map(\.element)
    }
    var running: Job? { jobs.first { $0.status == "running" } }

    mutating func update(_ id: String, _ change: (inout Job) -> Void) {
        var all = jobs
        guard let at = all.firstIndex(where: { $0.id == id }) else { return }
        change(&all[at])
        jobs = all
    }

    /// Drop jobs whose processes are gone. A running job lasts as long as its command does.
    mutating func prune() {
        let all = jobs
        if all.isEmpty { return }
        var pids = Set(all.map(\.pid))
        for job in all {
            if let child = job.childPID { pids.insert(child) }
            pids.formUnion(job.stopping.keys)
        }
        guard let alive = startTimes(pids) else { return }
        func same(_ pid: pid_t, _ started: String?) -> Bool { alive[pid] != nil && alive[pid] == started }
        func there(_ job: Job) -> Bool {
            same(job.pid, job["pid_start"]?.string)
                || job.childPID.map { same($0, job["child_start"]?.string) } == true
                || job.stopping.contains { same($0.key, $0.value) }
        }
        var kept: [Job] = [], gone: [Job] = []
        for job in all { if there(job) { kept.append(job) } else { gone.append(job) } }
        jobs = kept
        let recorded = Set(recent.map(\.id))
        // a running job that vanished without saying how it ended
        for job in gone where job.status == "running" && !recorded.contains(job.id) {
            if job["timed_out"]?.bool == true {
                remember(job, "timed_out", timedOutCode, awake() - (job["started_awake"]?.number ?? 0))
            } else {
                remember(job, "lost", nil)
            }
        }
    }

    /// Add how a job ended to the recent results, oldest first.
    mutating func remember(_ job: Job, _ outcome: String, _ code: Int?, _ seconds: Double? = nil) {
        let ended = now()
        let started = job["started_at"]?.number
        var entry = Object()
        for name in ["id", "project", "argv", "cwd", "joined_at", "session"] { entry[name] = job[name] ?? .null }
        entry["commit"] = job["start_commit"] ?? job["commit"] ?? .null
        entry["dirty"] = job["start_dirty"] ?? job["dirty"] ?? .null
        entry["outcome"] = .string(outcome)
        entry["exit"] = JSON(code)
        entry["started_at"] = JSON(started)
        entry["ended_at"] = .double(ended)
        entry["waited_seconds"] = .double(hundredths((started ?? ended) - (job["joined_at"]?.number ?? ended)))
        entry["ran_seconds"] = JSON(seconds.map(hundredths))
        recent = Array((recent.filter { $0.id != job.id } + [entry]).suffix(keepRecent))
    }

    /// Put a waiting job at a 1-based place (past the end means last) and return where it is.
    /// The waiting jobs swap their seq numbers among themselves, so later joins still go last.
    mutating func move(_ id: String, to place: Int) -> Int {
        var queue = waiting
        var seqs = queue.map(\.seq)
        let was = queue.firstIndex { $0.id == id }!
        let job = queue.remove(at: was)
        let at = min(place - 1, queue.count)
        queue.insert(job, at: at)
        for i in seqs.indices.dropFirst() {  // jobs put back after a state reset can share a number
            seqs[i] = max(seqs[i], seqs[i - 1] + 1)
        }
        for (seq, other) in zip(seqs, queue) { update(other.id) { $0["seq"] = .int(seq) } }
        nextSeq = max(nextSeq, seqs.last! + 1)
        if at != was { update(id) { $0["moved"] = .bool(true) } }
        return at + 1
    }

    /// Put our record back if the state was reset under us.
    mutating func restore(_ job: Job) {
        if !jobs.contains(where: { $0.id == job.id }) {
            jobs.append(job)
            nextSeq = max(nextSeq, job.seq + 1)
        }
    }
}

func hundredths(_ value: Double) -> Double { (value * 100).rounded() / 100 }

private func makeFolder(_ path: String) {
    do {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    } catch { fail("cannot create \(path): \(error.localizedDescription)") }
}

/// Exclusive access to the state: read, change, atomically replace.
@discardableResult
func withState<T>(_ body: (inout State) -> T) -> T {
    makeFolder(home)
    let path = home + "/state.json"
    let lock = open(home + "/lock", O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o666)
    if lock < 0 { fail("cannot open \(home)/lock: \(String(cString: strerror(errno)))") }
    defer { close(lock) }
    while flock(lock, LOCK_EX) != 0 {
        if errno != EINTR { fail("cannot lock \(home)/lock: \(String(cString: strerror(errno)))") }
    }

    var state = State.empty
    var before: Data? = nil
    if let data = FileManager.default.contents(atPath: path) {
        if let root = JSON.parse(data)?.object {
            state = State(root: root)
            before = data
        } else {
            rename(path, path + ".corrupt")
            say("state file was unreadable; moved it to \(path).corrupt")
        }
    } else if access(path, F_OK) == 0 {
        fail("cannot read \(path)")
    }
    state.prune()
    let result = body(&state)
    let after = Data(JSON.object(state.root).text(indent: 1).utf8)
    if after != before {
        let temp = "\(path).\(getpid()).tmp"
        guard let file = fopen(temp, "w") else { fail("cannot write \(temp)") }
        let written = after.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, file) }
        let flushed = fflush(file) == 0 && fsync(fileno(file)) == 0
        if fclose(file) != 0 || written != after.count || !flushed || rename(temp, path) != 0 {
            unlink(temp)
            fail("cannot write \(path)")
        }
    }
    return result
}

// MARK: - git

func git(_ cwd: String, _ arguments: String...) -> String? {
    guard let done = capture(["git", "--no-optional-locks", "-C", cwd] + arguments, timeout: 60),
          done.code == 0 else { return nil }
    return done.out.trimmed
}

struct CodeState: Equatable {
    var commit: String?
    var dirty: Bool?

    init(_ cwd: String) {  // both nil outside a repository
        commit = git(cwd, "rev-parse", "HEAD")
        dirty = git(cwd, "status", "--porcelain").map { !$0.isEmpty }
    }
    init(_ commit: JSON?, _ dirty: JSON?) {
        self.commit = commit?.string
        self.dirty = dirty?.bool
    }

    var description: String {
        guard let commit, !commit.isEmpty else { return "no commit" }
        let state = dirty.map { $0 ? "dirty" : "clean" } ?? "state unknown"
        return "\(commit.prefix(8)) \(state)"
    }
}

private func resolved(_ path: String) -> String {
    guard let real = realpath(path, nil) else { return path }
    defer { free(real) }
    return String(cString: real)
}

/// Project name shared by all worktrees of a repo, and the history key for this command.
func projectAndKey(_ cwd: String, _ argv: [String]) -> (project: String, key: String) {
    let top = git(cwd, "rev-parse", "--show-toplevel")
    var root = cwd
    if let found = git(cwd, "rev-parse", "--git-common-dir"), !found.isEmpty {
        let common = resolved(found.hasPrefix("/") ? found : cwd + "/" + found)
        root = baseName(common) == ".git" ? (common as NSString).deletingLastPathComponent : common
    }
    let project = baseName(root).isEmpty ? "/" : baseName(root)
    var words = argv
    if let top, !top.isEmpty {  // the same command from two worktrees is the same command
        words = argv.map { $0.replacingOccurrences(of: top, with: ".", options: .literal) }
    }
    return (project, JSON.array([.string(project), .array(words.map { .string($0) })]).text())
}

// MARK: - estimates

func expected(_ key: String, _ history: Object) -> Double? {
    let durations = (history[key]?.array?.compactMap(\.number) ?? []).sorted()
    if durations.isEmpty { return nil }
    let middle = durations.count / 2
    return durations.count % 2 == 1 ? durations[middle] : (durations[middle - 1] + durations[middle]) / 2
}

func record(_ history: inout Object, _ key: String, _ seconds: Double) {
    var durations = history[key]?.array ?? []
    history[key] = nil  // re-inserted last: the keys stay in order of use
    durations.append(.double(hundredths(seconds)))
    history[key] = .array(Array(durations.suffix(keepDurations)))
    while history.count > maxCommands { history[history.firstKey!] = nil }
}

func prettySpan(_ value: Double) -> String {
    let seconds = Int(value.rounded(.toNearestOrEven))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return String(format: "%dm%02ds", seconds / 60, seconds % 60) }
    return String(format: "%dh%02dm", seconds / 3600, seconds / 60 % 60)
}

/// {job id: seconds until it starts} for every waiting job whose start can be estimated.
func estimatedWaits(_ state: State, _ outside: [Build]?) -> [String: Double] {
    var wait: Double? = 0
    if outside == nil || !outside!.isEmpty {
        wait = nil
    } else if let current = state.running {
        let typical = expected(current.key, state.history)
        let elapsed = now() - (current["started_at"]?.number ?? 0)
        wait = typical.flatMap { $0 > elapsed ? $0 - elapsed : nil }
    }
    var waits: [String: Double] = [:]
    for job in state.waiting {
        waits[job.id] = wait
        if let soFar = wait, let typical = expected(job.key, state.history) { wait = soFar + typical }
        else { wait = nil }
    }
    return waits
}

/// Seconds for "45s", "30m", "2h" or "1h30m", 0 for "none", nil for anything else.
func parseLimit(_ text: String) -> Int? {
    if text == "none" { return 0 }
    var total = 0, digits = "", units = "hms"[...]
    for character in text {
        if character.isASCII && character.isNumber { digits.append(character); continue }
        guard let unit = units.firstIndex(of: character), let count = Int(digits), count < 1_000_000_000
        else { return nil }
        total += count * (character == "h" ? 3600 : character == "m" ? 60 : 1)
        units = units[units.index(after: unit)...]  // each at most once, in this order
        digits = ""
    }
    return digits.isEmpty && total > 0 ? total : nil
}

func clockTime(_ time: Double) -> String {
    var seconds = time_t(time), parts = tm()
    localtime_r(&seconds, &parts)
    return String(format: "%02d:%02d", parts.tm_hour, parts.tm_min)
}

func prettyStart(_ wait: Double?) -> String {
    guard let wait else { return "unknown" }
    if wait < 1 { return "now" }
    return "\(clockTime(now() + wait)) (in about \(prettySpan(wait)))"
}

func commandLine(_ argv: [String]) -> String {
    let text = argv.joined(separator: " ").replacingOccurrences(of: "\n", with: " ", options: .literal)
    let scalars = text.unicodeScalars
    return scalars.count <= 100 ? text : String(String.UnicodeScalarView(scalars.prefix(97))) + "..."
}
