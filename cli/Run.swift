// `macq run`: wait for a turn, run the command, record how it went.
import Foundation

let forwarded: [Int32] = [SIGINT, SIGTERM, SIGHUP]

// Set by the signal handler, so plain memory that needs no locking.
private let arrived: UnsafeMutablePointer<sig_atomic_t> = {
    let memory = UnsafeMutablePointer<sig_atomic_t>.allocate(capacity: 32)
    memory.initialize(repeating: 0, count: 32)
    return memory
}()
private let firstSignal: UnsafeMutablePointer<sig_atomic_t> = {
    let memory = UnsafeMutablePointer<sig_atomic_t>.allocate(capacity: 1)
    memory.initialize(to: 0)
    return memory
}()

/// Note the stop signals, except any the caller asked us to ignore (nohup, `&`). Before the
/// command starts they take us out of the queue; afterwards they are passed on to it.
private func watchSignals() {
    _ = arrived
    _ = firstSignal
    for signum in forwarded {
        var old = sigaction()
        sigaction(signum, nil, &old)
        if unsafeBitCast(old.__sigaction_u.__sa_handler, to: Int.self) == 1 { continue }  // SIG_IGN
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { signum in
            if firstSignal.pointee == 0 { firstSignal.pointee = signum }
            arrived[Int(signum)] = 1
        }
        sigaction(signum, &action, nil)
    }
}

private var stopSignal: Int32? { firstSignal.pointee == 0 ? nil : firstSignal.pointee }

/// Sleeps, but wakes promptly for a stop signal.
private func pause(_ seconds: Double) {
    let end = monotonic() + seconds
    while stopSignal == nil {
        let left = end - monotonic()
        if left <= 0 { return }
        usleep(useconds_t(min(left, 0.05) * 1e6))
    }
}

/// Become the command. Returns an exit code only if that fails.
private func replaceWith(_ command: [[CChar]]) -> Int {
    signal(SIGPIPE, SIG_DFL)
    let arguments = command.map { $0.withUnsafeBufferPointer { strdup($0.baseAddress!) } } + [nil]
    execvp(arguments[0]!, arguments)
    return cannotStart(command, errno)
}

private func cannotStart(_ command: [[CChar]], _ error: Int32) -> Int {
    let name = command[0].withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    say("\(name): \(String(cString: strerror(error)))")
    return error == ENOENT ? 127 : 126
}

private func runAtOnce(_ command: [[CChar]], _ limit: Int?, _ needs: [Need], parent: Job?) -> Int {
    if (limit ?? 0) > 0 { say("--limit has no effect inside another run") }
    guard let picks = nestedPicks(needs, parent: parent, running: withState { $0.runningAll })
    else { return 2 }
    for (name, value) in useEnvironment(picks) { setenv(name, value, 1) }
    return replaceWith(command.map { substitute($0, picks) })
}

func run(_ command: [[CChar]], ahead: Bool, shared: Bool, needs: [Need],
         limit requested: Int?) -> Int {
    // macq inside a job that already holds the slot: waiting would deadlock
    if let token = environmentValue("MACQ_JOB"),
       let parent = withState({ $0.runningAll.first { $0.id == token } }) {
        if !parent.exclusive && !shared && needs.isEmpty && withState({ $0.slots }) > 1 {
            say("inside a job that shares the Mac, so this is not running alone")
        }
        return runAtOnce(command, requested, needs, parent: parent)
    }
    // queued jobs wait for an outside build, so queueing inside it could never finish
    if let outer = enclosingBuild() {
        say("already inside a \(outer) run started without macq; running now")
        return runAtOnce(command, requested, needs, parent: nil)
    }

    var limit = requested ?? defaultLimit
    if requested == nil, let setting = environmentValue("MACQ_LIMIT") {
        guard let parsed = parseLimit(setting) else {
            say("MACQ_LIMIT is '\(setting)'; use a time such as 30m or 1h30m, or none")
            return 2
        }
        limit = parsed
    }
    guard let folder = getcwd(nil, 0) else { fail("cannot read the current folder") }
    let cwd = String(cString: folder)
    free(folder)
    let argv = command.map { $0.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } }
    let code = CodeState(cwd)
    let (project, key, top) = projectAndKey(cwd, argv)
    guard let mine = startTimes([getpid()])?[getpid()] else {
        say("cannot read the process list, so cannot join the queue")
        return 1
    }
    var job = Job([
        ("id", .string(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())),
        ("seq", .null), ("pid", .int(Int(getpid()))), ("pid_start", .string(mine)),
        ("status", .string("waiting")), ("cwd", .string(cwd)), ("project", .string(project)),
        ("argv", .array(argv.map { .string($0) })), ("key", .string(key)),
        ("commit", JSON(code.commit)), ("dirty", JSON(code.dirty)),
        ("joined_at", .double(now())), ("limit", .int(limit)),
        ("session", JSON(environmentValue("OPENCODE_SESSION_ID"))),
        ("folder", .string(top)), ("shared", .bool(shared || !needs.isEmpty)), ("needs", stored(needs)), ("rules", .int(rulesVersion)),
    ])
    watchSignals()
    defer { withState { state in state.jobs = state.jobs.filter { $0.id != job.id } } }

    withState { state in
        // clock-based, so places keep rising even if the state file is lost
        let seq = max(state.nextSeq, Int(clock_gettime_nsec_np(CLOCK_REALTIME) / 1000))
        job["seq"] = .int(seq)
        state.nextSeq = seq + 1
        state.jobs.append(job)
        if ahead { _ = state.move(job.id, to: 1) }
    }
    say("joined the queue\(ahead ? " at the front" : ""): \(project), \(code.description) [\(job.shortID)]")

    switch waitAndStart(&job, command) {
    case .exit(let status): return status
    case .started(let child): return finish(job, child)
    case .stopped(let signum):
        say("stopped while waiting; left the queue")
        let status = 128 + Int(signum)
        withState { state in
            if state.jobs.contains(where: { $0.id == job.id && $0.status == "waiting" }) {
                state.remember(job, "stopped", status)
            }
        }
        return status
    }
}

/// A command whose own macq has died has nobody to time it, so the next in line does:
/// TERM, then KILL after the grace period. One step per call; the state holds the progress.
private func stopOrphan(_ holder: Job) {
    guard let owner = startTimes([holder.pid]) else { return }
    if owner[holder.pid] == holder["pid_start"]?.string { return }  // its own macq will stop it
    var tree = holder.stopping
    if tree.isEmpty, let child = holder.childPID, let started = holder["child_start"]?.string {
        tree = [child: started]
    }
    // nothing to stop, or ps failed: look again next time
    guard let left = survivors(tree), !left.isEmpty, let found = below(left) else { return }
    tree.merge(found) { _, new in new }
    let step: (first: Bool, kill: Bool)? = withState { state in
        guard var entry = state.jobs.first(where: { $0.id == holder.id }) else { return nil }
        let first = entry["term_at"] == nil
        entry["timed_out"] = .bool(true)
        entry["stopping"] = .object(Object(tree.map { (String($0.key), JSON.string($0.value)) }))
        if first { entry["term_at"] = .double(awake()) }
        state.update(holder.id) { $0 = entry }
        return (first, awake() - (entry["term_at"]?.number ?? 0) >= grace)
    }
    guard let step else { return }
    if step.first {
        say("the running job is past its time limit of \(prettySpan(Double(holder.limit ?? 0))) "
            + "and its macq is gone; stopping it: \(commandLine(holder.argv))")
    }
    if step.first || step.kill { signalTree(tree, step.kill ? SIGKILL : SIGTERM) }
}

private enum Outcome {
    case started(pid_t)
    case exit(Int)
    case stopped(Int32)
}

/// Wait for our turn, then start the command.
private func waitAndStart(_ job: inout Job, _ command: [[CChar]]) -> Outcome {
    var said: String? = nil
    while true {
        if let signum = stopSignal { return .stopped(signum) }
        let ours = job
        let look: (cancelled: Bool, entry: Job?, place: Int, holders: [Job], slots: Int) = withState { state in
            state.restore(ours)
            if state.jobs.contains(where: { $0.id == ours.id && $0.status == "cancelled" }) {
                return (true, nil, 0, [], 1)
            }
            let queue = state.waiting
            let at = queue.firstIndex { $0.id == ours.id }!
            return (false, queue[at], at + 1, state.runningAll, state.slots)
        }
        if look.cancelled {
            say("finished, exit \(cancelledCode), cancelled before it ran")
            return .exit(cancelledCode)
        }
        job = look.entry!  // someone may have moved us
        let place = look.place
        let myTurn = place == 1 && mayStart(job, running: look.holders, slots: look.slots)
        if place == 1 {
            for holder in look.holders {
                if let limit = holder.limit,
                   awake() - (holder["started_awake"]?.number ?? 0) > Double(limit) {
                    stopOrphan(holder)
                }
            }
        }
        var outside: [Build]? = nil
        if myTurn {
            outside = outsideBuilds(look.holders)
            if outside?.isEmpty == true {
                if let outcome = start(&job, command) { return outcome }
                continue
            }
        }
        let note: String
        if !myTurn { note = "waiting, place \(place)" }
        else if let outside {
            note = "next, waiting for a run outside the queue: "
                + outside.map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")
        } else { note = "cannot list processes; not starting until I can" }
        if note != said {
            if !myTurn {  // scan without the lock: every waiter does this on each handoff
                outside = outsideBuilds(withState { $0.runningAll })
            }
            let id = job.id
            let wait = withState { estimatedWaits($0, outside)[id] }
            say("\(note); expected start: \(prettyStart(wait))")
            said = note
        }
        // places further back check less often, to keep the lock and `ps` quiet
        pause(min(pollSeconds * Double(place), max(pollSeconds, 5)))
    }
}

/// Take the slot and launch. nil if someone else got there.
private func start(_ job: inout Job, _ command: [[CChar]]) -> Outcome? {
    let code = CodeState(job.cwd)
    let ours = job
    let result: (Outcome?, Job?) = withState { state in
        let queue = state.waiting
        guard let entry = queue.first, entry.id == ours.id,
              mayStart(entry, running: state.runningAll, slots: state.slots),
              outsideBuilds(state.runningAll)?.isEmpty == true else { return (nil, nil) }
        let joined = CodeState(ours["commit"], ours["dirty"])
        if code != joined {
            say("CODE CHANGED while waiting: joined at commit \(joined.description), "
                + "starting at commit \(code.description)")
        }
        // a signal from here on belongs to the command
        if let signum = stopSignal { return (.stopped(signum), nil) }
        say("starting \(commandLine(ours.argv))")
        // mayStart has just found this possible
        let picks = assign(entry.needs, held: held(state.runningAll)) ?? []
        for pick in picks { say("using \(pick.label)=\(pick.choice)") }
        let words = command.map { substitute($0, picks) }
        var extra = useEnvironment(picks)
        extra["MACQ_JOB"] = ours.id
        let child = spawn(words, extra: extra)
        if child.error != 0 {
            let status = cannotStart(words, child.error)
            state.remember(entry, "failed", status)
            return (.exit(status), nil)
        }
        let started = startTimes([child.pid])?[child.pid]
        state.update(ours.id) { entry in
            entry["status"] = .string("running")
            entry["using"] = stored(picks)
            entry["started_at"] = .double(now())
            entry["started_awake"] = .double(awake())
            entry["start_commit"] = JSON(code.commit)
            entry["start_dirty"] = JSON(code.dirty)
            entry["child_pid"] = .int(Int(child.pid))
            entry["child_start"] = JSON(started)
        }
        return (.started(child.pid), state.jobs.first { $0.id == ours.id })
    }
    if let entry = result.1 { job = entry }
    return result.0
}

/// Ctrl-C reaches the whole foreground group by itself; do not deliver it twice.
private func terminalAlreadySent(_ signum: Int32) -> Bool {
    signum == SIGINT && tcgetpgrp(STDIN_FILENO) == getpgrp()
}

/// Wait for our command, pass it our stop signals, hold it to its time limit, and record
/// how it ended.
private func finish(_ job: Job, _ child: pid_t) -> Int {
    let began = monotonic()
    var signalled = Tree()  // everything we asked to stop
    var checked = monotonic()
    let deadline = job.limit.map { awake() + Double($0) }
    var timedOut = false, killAt = 0.0
    var status: Int? = nil  // negative for the signal that ended the command
    var got = false
    while true {
        for signum in forwarded where arrived[Int(signum)] != 0 {
            arrived[Int(signum)] = 0
            got = true
            let tree = status == nil ? below([child]) ?? [:] : signalled
            signalled.merge(tree) { _, new in new }
            if !terminalAlreadySent(signum) {
                for pid in tree.keys { kill(pid, signum) }
                if status == nil { kill(child, signum) }
            }
        }
        if status == nil { status = poll(child: child) }
        if status != nil {
            // after a stop, the slot stays ours until the whole tree has gone
            if signalled.isEmpty { break }
            if let alive = startTimes(signalled.keys),
               !signalled.contains(where: { alive[$0.key] == $0.value }) { break }
        }
        if timedOut || deadline.map({ awake() >= $0 }) == true {
            // keep looking while it stops: a process started now must not outlive its parent
            let left = survivors(signalled) ?? []
            // if ps failed, nothing is stopped until it has worked
            if let found = below(left + (status == nil ? [child] : [])) {
                signalled.merge(found) { _, new in new }
                var stop: Int32? = nil
                if !timedOut {
                    (timedOut, killAt) = (true, awake() + grace)
                    say("time limit of \(prettySpan(Double(job.limit!))) reached; stopping the command")
                    stop = SIGTERM
                } else if awake() >= killAt {
                    killAt = awake() + grace
                    stop = SIGKILL
                }
                if let stop {
                    signalTree(signalled, stop)
                    // a command run through sudo may refuse: then we wait
                    if status == nil { kill(child, stop) }
                }
            }
        }
        if monotonic() - checked >= pollSeconds * 5 {
            withState { $0.restore(job) }
            checked = monotonic()
        }
        usleep(useconds_t(min(pollSeconds, 0.2) * 1e6))
    }
    let seconds = monotonic() - began
    var code = status!
    if code < 0 { code = 128 - code }
    else if got && code == 0 { code = 128 + Int(stopSignal!) }
    if timedOut { code = timedOutCode }
    let outcome = timedOut ? "timed_out" : got ? "stopped" : code == 0 ? "passed" : "failed"
    withState { state in
        if outcome == "passed" {
            var history = state.history
            record(&history, job.key, seconds)
            state.history = history
        }
        state.remember(job, outcome, code, seconds)
    }
    say("finished, exit \(code), ran \(prettySpan(seconds))\(timedOut ? ", stopped at the time limit" : "")")
    return code
}
