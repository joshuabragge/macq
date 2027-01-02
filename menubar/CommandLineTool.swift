// Making the app's copy of macq available to shells and coding agents.
import Foundation

enum CommandLineTool {
    enum Status {
        case installed  // the link is ours
        case absent
        case taken  // something else is at that path
        case unavailable(String)  // why it cannot be installed
    }

    static var home: String { ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory() }
    static var link: String { home + "/.local/bin/macq" }
    static var bundled: String { Bundle.main.bundlePath + "/Contents/Resources/macq" }

    static var status: Status {
        let app = Bundle.main.bundlePath
        // a link into a disk image or a download folder would soon point at nothing
        guard app.hasPrefix("/Applications/") || app.hasPrefix(home + "/Applications/") else {
            return .unavailable("Move macq menu to the Applications folder first.")
        }
        let files = FileManager.default
        if (try? files.destinationOfSymbolicLink(atPath: link)) == bundled { return .installed }
        return (try? files.attributesOfItem(atPath: link)) == nil ? .absent : .taken
    }

    /// nil when done, otherwise why not. Something else at the path is only replaced when asked.
    static func install(replace: Bool) -> String? {
        switch status {
        case .installed: return nil
        case .unavailable(let why): return why
        case .taken where !replace: return "There is already a macq at \(link)."
        case .taken, .absent: break
        }
        let files = FileManager.default
        let temporary = "\(link).\(getpid())"
        do {
            try files.createDirectory(atPath: (link as NSString).deletingLastPathComponent,
                                      withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: temporary, withDestinationPath: bundled)
        } catch {
            return "Could not create \(link): \(error.localizedDescription)"
        }
        // one step, so no macq run finds the path empty; it will not replace a folder
        if rename(temporary, link) != 0 {
            let why = String(cString: strerror(errno))
            unlink(temporary)
            return "Could not replace \(link): \(why)"
        }
        return nil
    }
}

let agentInstructions = """
    Run every xcodebuild and swift test as `macq run -- <command>`. Start long waits detached \
    with a log and check `macq status`. Get in line: use `--next`, `macq next` or `macq move` only \
    when I ask you to. `macq cancel` only jobs you queued yourself, unless I ask. A job is stopped \
    after 2 hours; pass `--limit` if one really needs longer. Never stop another session's run. \
    If a job can run beside others, say what it needs: `--use sim=<UDID>,<UDID>` (macq picks a \
    free one and replaces `{sim}` in the command), or `--shared` if it needs nothing. List \
    everything it needs, or leave both off and it runs alone. Name simulators and devices by UDID, \
    ports by number, files and local databases by absolute path. Do not change `macq slots` unless \
    I ask.
    """
