// Which waiting job may start beside the running ones, and when each is likely to.
import Foundation

/// The newest rules this copy understands. A job saying more is treated as running alone.
let rulesVersion = 1

extension Object {
    /// Opted in to running beside others. Jobs from older copies of macq say nothing.
    var shared: Bool { self["shared"]?.bool == true }
    var exclusive: Bool { !shared || (self["rules"]?.int ?? 0) > rulesVersion }
    /// The worktree, or outside a repository the working folder.
    var folder: String { self["folder"]?.string ?? cwd }
}

func mayStart(_ job: Job, running: [Job], slots: Int) -> Bool {
    if running.isEmpty { return true }  // its needs could all be met: checked when it joined
    return running.count < slots && !job.exclusive
        && !running.contains { $0.exclusive || $0.folder == job.folder }
        && assign(job.needs, held: held(running)) != nil
}

/// {job id: seconds until it starts} for every waiting job whose start can be estimated: the
/// queue played forward, where a job with no usual time, or past it, never ends.
func estimatedWaits(_ state: State, _ outside: [Build]?) -> [String: Double] {
    guard let outside, outside.isEmpty else { return [:] }
    var active: [(job: Job, end: Double)] = state.runningAll.map { job in
        let elapsed = now() - (job["started_at"]?.number ?? 0)
        let typical = expected(job.key, state.history)
        return (job, typical.flatMap { $0 > elapsed ? $0 - elapsed : nil } ?? .infinity)
    }
    var clock = 0.0
    var waits: [String: Double] = [:]
    for job in state.waiting {
        while !mayStart(job, running: active.map(\.job), slots: state.slots) {
            guard let next = active.map(\.end).min(), next.isFinite else { return waits }
            clock = next
            active.removeAll { $0.end <= next }
        }
        waits[job.id] = clock
        var started = job
        started["using"] = stored(assign(job.needs, held: held(active.map(\.job))) ?? [])
        active.append((started, expected(job.key, state.history).map { clock + $0 } ?? .infinity))
    }
    return waits
}
