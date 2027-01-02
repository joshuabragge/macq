// Starting processes, and finding out about the ones that are running.
import Foundation

func environmentValue(_ name: String) -> String? {
    guard let value = getenv(name), value.pointee != 0 else { return nil }
    return String(cString: value)
}

// MARK: - starting

/// posix_spawnp with our environment plus `extra`. Only stdin, stdout, stderr (or what
/// `outputs` puts there) are passed on. Returns the pid, or the error number.
func spawn(_ argv: [[CChar]], extra: [String: String] = [:],
           outputs: (out: Int32, err: Int32)? = nil) -> (pid: pid_t, error: Int32) {
    var environment: [String] = []
    var entry = environ
    while let value = entry.pointee {
        let text = String(cString: value)
        if !extra.keys.contains(where: { text.hasPrefix($0 + "=") }) { environment.append(text) }
        entry += 1
    }
    environment += extra.map { "\($0.key)=\($0.value)" }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addinherit_np(&actions, 0)
    if let outputs {
        posix_spawn_file_actions_adddup2(&actions, outputs.out, 1)
        posix_spawn_file_actions_adddup2(&actions, outputs.err, 2)
    } else {
        posix_spawn_file_actions_addinherit_np(&actions, 1)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
    }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGPIPE)  // macq ignores it; the command should not
    sigaddset(&defaults, SIGXFSZ)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))

    let arguments = argv.map { $0.withUnsafeBufferPointer { strdup($0.baseAddress!) } } + [nil]
    let variables = environment.map { strdup($0) } + [nil]
    defer { (arguments + variables).forEach { free($0) } }
    var pid: pid_t = 0
    let error = posix_spawnp(&pid, arguments[0]!, &actions, &attributes, arguments, variables)
    return (pid, error)
}

/// The exit code, negative for the signal that ended it, or nil while it is still running.
func poll(child pid: pid_t, wait: Bool = false) -> Int? {
    var status: Int32 = 0
    var result: pid_t
    repeat { result = waitpid(pid, &status, wait ? 0 : WNOHANG) } while result < 0 && errno == EINTR
    if result == 0 { return nil }
    if result < 0 { return 0 }
    let signal = status & 0x7f
    return signal == 0 ? Int((status >> 8) & 0xff) : -Int(signal)
}

/// Runs a helper and collects what it says. nil if it cannot be run or takes too long.
func capture(_ argv: [String], extra: [String: String] = [:],
             timeout: Double) -> (code: Int, out: String, err: String)? {
    var out: [Int32] = [0, 0], err: [Int32] = [0, 0]
    guard pipe(&out) == 0 else { return nil }
    guard pipe(&err) == 0 else { close(out[0]); close(out[1]); return nil }
    let child = spawn(argv.map { Array($0.utf8CString) }, extra: extra, outputs: (out[1], err[1]))
    close(out[1])
    close(err[1])
    defer { close(out[0]); close(err[0]) }
    guard child.error == 0 else { return nil }

    var collected = [Data(), Data()]
    var open = [pollfd(fd: out[0], events: Int16(POLLIN), revents: 0),
                pollfd(fd: err[0], events: Int16(POLLIN), revents: 0)]
    var buffer = [UInt8](repeating: 0, count: 65536)
    let deadline = monotonic() + timeout
    while open.contains(where: { $0.fd >= 0 }) {
        if monotonic() > deadline {
            kill(child.pid, SIGKILL)
            _ = poll(child: child.pid, wait: true)
            return nil
        }
        if Darwin.poll(&open, 2, 100) <= 0 { continue }
        for i in 0..<2 where open[i].fd >= 0 && open[i].revents != 0 {
            let count = read(open[i].fd, &buffer, buffer.count)
            if count > 0 { collected[i].append(contentsOf: buffer[0..<count]) }
            else if count == 0 || errno != EINTR { open[i].fd = -1 }
        }
    }
    let code = poll(child: child.pid, wait: true) ?? 0
    return (code, String(decoding: collected[0], as: UTF8.self),
            String(decoding: collected[1], as: UTF8.self))
}

// MARK: - clocks

func monotonic() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

/// Seconds this boot has been awake: one clock, shared by every macq on the Mac, that stands
/// still while it sleeps. Time limits are measured with it.
func awake() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_REALTIME)) / 1e9 }

// MARK: - the process list

/// Up to `count` leading fields split on white space, then whatever is left.
func fields(_ line: Substring, _ count: Int) -> [Substring] {
    var found: [Substring] = []
    var rest = line.drop(while: \.isWhitespace)
    while !rest.isEmpty && found.count < count {
        let word = rest.prefix { !$0.isWhitespace }
        found.append(word)
        rest = rest.dropFirst(word.count).drop(while: \.isWhitespace)
    }
    if !rest.isEmpty { found.append(rest) }
    return found
}

/// ps output lines, or nil when ps itself could not be trusted.
func ps(_ arguments: [String]) -> [Substring]? {
    // start times must compare equal across sessions
    guard let done = capture([environmentValue("MACQ_PS") ?? "/bin/ps"] + arguments,
                             extra: ["LC_ALL": "C", "TZ": "UTC"], timeout: 30) else { return nil }
    // exit 1 with no complaint just means "none of those pids exist"
    if done.code != 0 && (!done.err.trimmed.isEmpty || done.code != 1) { return nil }
    return done.out.split(whereSeparator: \.isNewline)
}

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

typealias Tree = [pid_t: String]  // {pid: start time}

/// {pid: start time} for the live (non-zombie) ones, or nil if unknown.
func startTimes<S: Sequence>(_ pids: S) -> Tree? where S.Element == pid_t {
    let list = pids.sorted().map(String.init).joined(separator: ",")
    guard let lines = ps(["-o", "pid=,stat=,lstart=", "-p", list]) else { return nil }
    var found = Tree()
    for line in lines {
        let parts = fields(line, 2)
        if parts.count == 3, !parts[1].hasPrefix("Z"), let pid = pid_t(parts[0]) {
            found[pid] = parts[2].trimmed
        }
    }
    return found
}

/// Those of the tree that are still the same processes, or nil if unknown.
func survivors(_ tree: Tree) -> [pid_t]? {
    if tree.isEmpty { return [] }
    guard let alive = startTimes(tree.keys) else { return nil }
    return tree.keys.filter { alive[$0] == tree[$0] }
}

func signalTree(_ tree: Tree, _ signal: Int32) {
    for pid in survivors(tree) ?? [] { kill(pid, signal) }  // never a process that took the number
}

let shells: Set<String> = ["sh", "bash", "zsh", "dash"]

func baseName(_ path: String) -> String {
    String(path.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
}

private func processName(_ comm: String) -> String {
    String(baseName(comm).drop(while: { $0 == "-" }))
}

/// Splits at the first space: what is before it and what is after.
private func cut(_ text: String) -> (String, String) {
    guard let space = text.unicodeScalars.firstIndex(of: " ") else { return (text, "") }
    let after = text.unicodeScalars.index(after: space)
    return (String(text.unicodeScalars[..<space]), String(text.unicodeScalars[after...]))
}

/// The watched build a process is, or nil. comm is its executable, command its argv.
func watchedName(_ comm: String, _ command: String, _ watch: [String]) -> String? {
    let name = processName(comm)
    let args = command.utf8.starts(with: comm.utf8)
        ? String(decoding: command.utf8.dropFirst(comm.utf8.count), as: UTF8.self).trimmed
        : cut(command).1
    if watch.contains(name) { return name }
    if (name == "swift" || name == "swift-driver") && watch.contains("swift-test")
        && args.split(whereSeparator: \.isWhitespace).first == "test" {
        return "swift test"
    }
    guard shells.contains(name), let script = scriptOf(args) else { return nil }
    for wanted in watch where wanted.hasSuffix(".sh") {
        let pattern = "^(.*?/)?\(NSRegularExpression.escapedPattern(for: wanted))(?:\\s|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let hit = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script))
        else { continue }
        let folder = Range(hit.range(at: 1), in: script).map { String(script[$0]) } ?? ""
        // ps does not quote, so a space is only believed inside one absolute path;
        // anything else is another script's argument
        if !folder.contains(" ") || (folder.hasPrefix("/") &&
            folder.range(of: " [/-]|\\.\\w+ ", options: .regularExpression) == nil) {
            return wanted
        }
    }
    return nil
}

/// A shell's arguments from the script onwards, or nil if it was given -c.
func scriptOf(_ arguments: String) -> String? {
    var args = arguments
    func skipSpaces(_ text: String) -> String { String(text.drop(while: \.isWhitespace)) }
    while args.hasPrefix("-") || args.hasPrefix("+") {
        let (option, rest) = cut(args)
        args = skipSpaces(rest)
        if option.hasPrefix("--") {
            if option == "--rcfile" || option == "--init-file" { args = skipSpaces(cut(args).1) }
        } else {
            if option.contains("c") { return nil }  // a -c string only mentions the script
            if option.hasSuffix("o") || option.hasSuffix("O") { args = skipSpaces(cut(args).1) }
        }
    }
    return args
}

struct ProcessTable {
    var parents: [pid_t: pid_t] = [:]
    var builds: [pid_t: String] = [:]  // {pid: watched name}

    func ancestors(_ start: pid_t) -> [pid_t] {
        var pid = start, seen = Set<pid_t>(), found: [pid_t] = []
        while let parent = parents[pid], !seen.contains(parent) {
            pid = parent
            seen.insert(pid)
            found.append(pid)
        }
        return found
    }
}

/// The live processes, or nil if ps failed.
func processTable() -> ProcessTable? {
    guard let lines = ps(["-axww", "-o", "pid=,ppid=,stat=,comm="]) else { return nil }
    var table = ProcessTable()
    var candidates: [pid_t: String] = [:]
    for line in lines {
        let parts = fields(line, 3)
        guard parts.count == 4, let pid = pid_t(parts[0]), let parent = pid_t(parts[1]) else { continue }
        table.parents[pid] = parent
        let comm = String(parts[3])
        let name = processName(comm)
        if !parts[2].hasPrefix("Z") && (watched.contains(name) || shells.contains(name)
                                        || name == "swift" || name == "swift-driver") {
            candidates[pid] = comm
        }
    }
    if !candidates.isEmpty {  // full command lines only for the processes that could be a build
        let list = candidates.keys.map(String.init).joined(separator: ",")
        guard let commands = ps(["-ww", "-o", "pid=,command=", "-p", list]) else { return nil }
        for line in commands {
            let (first, command) = cut(line.trimmed)
            guard let pid = pid_t(first), let comm = candidates[pid] else { continue }
            table.builds[pid] = watchedName(comm, command.trimmed, watched)
        }
    }
    return table
}

/// {pid: start time} for everything below any of these processes, or nil if unknown.
func below(_ roots: [pid_t]) -> Tree? {
    if roots.isEmpty { return [:] }
    guard let table = processTable() else { return nil }
    let wanted = Set(roots)
    let found = table.parents.keys.filter { table.ancestors($0).contains(where: wanted.contains) }
    return found.isEmpty ? [:] : startTimes(found)
}

struct Build {
    let pid: pid_t
    let name: String
}

/// Watched processes, outermost only, leaving out the running jobs' own trees. nil if ps failed.
func outsideBuilds(_ jobs: [Job] = []) -> [Build]? {
    guard let table = processTable() else { return nil }
    let ours = Set(jobs.flatMap { job in
        [job["pid"]?.int, job["child_pid"]?.int].compactMap { $0.map { pid_t($0) } }
            + Array(job.stopping.keys)
    })
    return table.builds.keys.sorted().compactMap { pid in
        if ours.contains(pid) || table.ancestors(pid).contains(where: {
            ours.contains($0) || table.builds[$0] != nil
        }) { return nil }
        return Build(pid: pid, name: table.builds[pid]!)
    }
}

/// Name of a watched build this macq was started from, if any.
func enclosingBuild() -> String? {
    guard let table = processTable() else { return nil }
    return table.ancestors(getpid()).lazy.compactMap { table.builds[$0] }.first
}

func folderOf(_ pid: pid_t) -> String? {
    guard let done = capture(["/usr/sbin/lsof", "-a", "-p", String(pid), "-d", "cwd", "-Fn"],
                             timeout: 10) else { return nil }
    return done.out.split(whereSeparator: \.isNewline).first { $0.hasPrefix("n") }
        .map { String($0.dropFirst()) }
}
