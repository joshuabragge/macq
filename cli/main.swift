// macq: one shared queue for heavy builds and tests on one Mac. See Help.swift for usage.
import Foundation

/// Everything status knows, as data. Both outputs are made from this.
func snapshot() -> Object {
    let holders = withState { $0.runningAll }
    let outside = outsideBuilds(holders)  // a full process scan: never while holding the lock
    let state = withState { $0 }  // read again: the queue may have moved during the scan
    let time = now()
    let shared = ["id", "project", "argv", "cwd", "joined_at", "session"]

    let running: [JSON] = state.runningAll.map { job in
        var entry = Object(shared.map { ($0, job[$0] ?? .null) })
        entry["shared"] = .bool(job.shared)
        entry["needs"] = stored(job.needs)
        entry["using"] = stored(job.using)
        let owner = startTimes([job.pid])
        entry["commit"] = job["start_commit"] ?? .null
        entry["dirty"] = job["start_dirty"] ?? .null
        entry["started_at"] = job["started_at"] ?? .null
        let ran = job["started_awake"]?.number.map { awake() - $0 }
            ?? time - (job["started_at"]?.number ?? time)
        entry["running_seconds"] = .double(hundredths(ran))
        entry["usual_seconds"] = JSON(expected(job.key, state.history))
        entry["limit_seconds"] = JSON(job.limit)
        entry["owner_gone"] = .bool(owner != nil && owner![job.pid] != job["pid_start"]?.string)
        return .object(entry)
    }
    let waits = estimatedWaits(state, outside)
    let queue: [JSON] = state.waiting.enumerated().map { index, job in
        var entry = Object((shared + ["commit", "dirty"]).map { ($0, job[$0] ?? .null) })
        entry["place"] = .int(index + 1)
        entry["shared"] = .bool(job.shared)
        entry["needs"] = stored(job.needs)
        entry["moved"] = .bool(job["moved"]?.bool ?? false)
        entry["starts_in_seconds"] = JSON(waits[job.id].map(hundredths))
        entry["limit_seconds"] = JSON(job.limit)
        return .object(entry)
    }
    let others: JSON = outside.map { builds in
        .array(builds.map { build in
            .object(Object([("pid", .int(Int(build.pid))), ("name", .string(build.name)),
                            ("cwd", JSON(folderOf(build.pid)))]))
        })
    } ?? .null
    return Object([("version", .int(1)), ("generated_at", .double(time)), ("slots", .int(state.slots)),
                   ("running", running.first ?? .null), ("running_all", .array(running)),
                   ("waiting", .array(queue)), ("outside", others),
                   ("recent", .array(state.recent.reversed().map { .object($0) }))])
}

func status(asJSON: Bool) -> Int {
    let data = snapshot()
    if asJSON {
        print(JSON.object(data).text(indent: 1))
        return 0
    }
    let outside = data["outside"]?.array?.compactMap(\.object)
    let slots = data["slots"]?.int ?? 1
    if slots > 1 { print("Slots: \(slots)") }
    let running = data["running_all"]?.array?.compactMap(\.object) ?? []
    for current in running {
        print("Running: \(current.project)  "
              + "\(CodeState(current["commit"], current["dirty"]).description)  (\(current.cwd))")
        print("  \(commandLine(current.argv))")
        let usual = current["usual_seconds"]?.number.map(prettySpan) ?? "unknown"
        let limit = current["limit_seconds"]?.number.map { "limit " + prettySpan($0) } ?? "no time limit"
        let gone = current["owner_gone"]?.bool == true
            ? ", its owner is gone but the command is still running" : ""
        print("  for \(prettySpan(current["running_seconds"]?.number ?? 0)), usually \(usual), \(limit)\(gone)")
        if !current.using.isEmpty {
            print("  using " + current.using.map { "\($0.label)=\($0.choice)" }.joined(separator: ", "))
        }
    }
    if !running.isEmpty {
    } else if outside == nil {
        print("Running: unknown (could not list processes)")
    } else if !outside!.isEmpty {
        print("Running: nothing from the queue")
    } else {
        print("Running: nothing")
    }
    for build in outside ?? [] {
        print("Outside the queue: \(build["name"]?.string ?? "") (pid \(build["pid"]?.int ?? 0)) "
              + "in \(build["cwd"]?.string ?? "unknown folder")")
    }
    let waiting = data["waiting"]?.array?.compactMap(\.object) ?? []
    print("Waiting: \(waiting.count)")
    for job in waiting {
        print("  \(job["place"]?.int ?? 0). [\(job.shortID)] \(job.project)  "
              + "\(CodeState(job["commit"], job["dirty"]).description)  "
              + "expected start: \(prettyStart(job["starts_in_seconds"]?.number))"
              + (job["moved"]?.bool == true ? "  (moved)" : ""))
        print("     \(commandLine(job.argv))  (\(job.cwd))")
        if !job.needs.isEmpty {
            print("     needs " + job.needs.map { "\($0.label)=\($0.choices.joined(separator: ","))" }
                .joined(separator: " and "))
        }
    }
    let recent = data["recent"]?.array?.compactMap(\.object) ?? []
    if !recent.isEmpty { print("Recent:") }
    for job in recent.prefix(shownRecent) {
        let ran = job["started_at"]?.number == nil ? "did not run"
            : job["ran_seconds"]?.number.map(prettySpan) ?? "time unknown"
        let outcome = (job["outcome"]?.string ?? "").replacingOccurrences(of: "_", with: " ")
        print("  \(clockTime(job["ended_at"]?.number ?? 0))  \(outcome), \(ran)  "
              + "\(job.project)  \(commandLine(job.argv))")
    }
    return 0
}

/// The one live job whose id starts with this, or nil after saying why not.
func find(_ state: State, _ wanted: String) -> Job? {
    let hits = state.jobs.filter { $0.status != "cancelled" && $0.id.hasPrefix(wanted) }
    if hits.count == 1 { return hits[0] }
    say("\(hits.isEmpty ? "no" : "more than one") job has the id \(wanted); see macq status")
    return nil
}

func tooShort(_ wanted: String) -> Bool {
    if wanted.count >= shortestID { return false }
    say("\(wanted) is too short; use the id in [brackets] in macq status")
    return true
}

func reorder(_ wanted: String, to place: Int) -> Int {
    if tooShort(wanted) { return 1 }
    let moved: String? = withState { state in
        guard let job = find(state, wanted) else { return nil }
        if job.status == "running" {
            say("\(wanted) is already running; a running job is never moved")
            return nil
        }
        let got = state.move(job.id, to: place)
        return "[\(job.shortID)] \(job.project): now at place \(got) of \(state.waiting.count)  "
            + commandLine(job.argv)
    }
    guard let moved else { return 1 }
    print(moved)  // once it is saved, and without holding the lock
    return 0
}

/// Mark a waiting job; its own macq sees that and leaves. Removing it here would not do,
/// since a waiter puts back a record that goes missing.
func cancel(_ wanted: String) -> Int {
    if tooShort(wanted) { return 1 }
    let dropped: String? = withState { state in
        guard let job = find(state, wanted) else { return nil }
        if job.status == "running" {
            say("\(wanted) is already running; cancel only drops a waiting job")
            return nil
        }
        state.update(job.id) { $0["status"] = .string("cancelled") }
        var cancelled = job
        cancelled["status"] = .string("cancelled")
        state.remember(cancelled, "cancelled", cancelledCode)
        return "[\(job.shortID)] \(job.project): cancelled  \(commandLine(job.argv))"
    }
    guard let dropped else { return 1 }
    print(dropped)
    return 0
}

/// `macq slots`: how many jobs may run at once.
func slots(_ wanted: String?) -> Int {
    guard let wanted else {
        print(withState { $0.slots })
        return 0
    }
    guard !wanted.isEmpty, wanted.allSatisfy({ "0123456789".contains($0) }),
          let count = Int(wanted), count > 0 else {
        say("slots '\(wanted)': use a whole number, 1 or more")
        return 2
    }
    withState { $0.slots = count }
    print(count)
    return 0
}

/// `macq run`: the options, then "--", then the command.
func parseRun(_ args: [String], _ raw: [[CChar]]) -> Int? {
    var ahead = false, shared = false, needs: [Need] = [], limit: Int? = nil, at = 0
    while at < args.count && args[at] != "--" {
        if args[at] == "--next" {
            ahead = true
            at += 1
        } else if args[at] == "--shared" {
            shared = true
            at += 1
        } else if args[at] == "--use" && at + 1 < args.count {
            guard let need = parseNeed(args[at + 1]) else {
                say("--use '\(args[at + 1])': use label=choice or label=choice,choice; "
                    + "a label is letters, digits and _")
                return 2
            }
            if needs.contains(where: { $0.label.lowercased() == need.label.lowercased() }) {
                say("--use \(need.label): each label once; list its choices with commas")
                return 2
            }
            needs.append(need)
            at += 2
        } else if args[at] == "--limit" && at + 1 < args.count {
            guard let parsed = parseLimit(args[at + 1]) else {
                say("--limit '\(args[at + 1])': use a time such as 45s, 30m or 1h30m, or none")
                return 2
            }
            limit = parsed
            at += 2
        } else {
            return nil
        }
    }
    if args.count - at < 2 { return nil }
    if assign(needs, held: []) == nil {
        say("--use: these can never all be met, as one choice cannot serve two labels")
        return 2
    }
    return run(Array(raw[(at + 1)...]), ahead: ahead, shared: shared, needs: needs,
               limit: limit)
}

func main() -> Int {
    signal(SIGPIPE, SIG_IGN)  // a closed pipe must not stop us before we leave the queue
    setvbuf(stderr, nil, _IOLBF, 0)
    // the bytes as given, so the command gets exactly what we got
    let raw: [[CChar]] = (1..<Int(CommandLine.argc)).map { index in
        let pointer = CommandLine.unsafeArgv[index]!
        return Array(UnsafeBufferPointer(start: pointer, count: strlen(pointer) + 1))
    }
    let args = raw.map { $0.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } }

    switch args.first {
    case "status" where args == ["status"] || args == ["status", "--json"]:
        return status(asJSON: args.count == 2)
    case "run":
        if let code = parseRun(Array(args.dropFirst()), Array(raw.dropFirst())) { return code }
    case "slots" where args.count <= 2:
        return slots(args.count == 2 ? args[1] : nil)
    case "cancel" where args.count == 2:
        return cancel(args[1])
    case "next" where args.count == 2:
        return reorder(args[1], to: 1)
    case "move" where args.count == 3 && !args[2].isEmpty && args[2].allSatisfy({ "0123456789".contains($0) })
        && args[2].contains(where: { $0 != "0" }):
        return reorder(args[1], to: Int(args[2]) ?? Int.max)
    case "-h" where args.count == 1, "--help" where args.count == 1, "help" where args.count == 1:
        print(usage)
        return 0
    default:
        break
    }
    fputs(usage + "\n", stderr)
    return 2
}

exit(Int32(main()))
