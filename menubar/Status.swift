// Reads `macq status --json` and never touches the queue's files.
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
        /// Absent from a macq older than parallel slots.
        let using: [Held]?
    }
    struct Held: Decodable {
        let label: String
        let choice: String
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
        let id: String?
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
    let runningAll: [Running]?
    let waiting: [Waiting]
    let outside: [Outside]?
}

enum FetchError: Error {
    case cannotRun(String)
    case unreadable
    case unsupported(Int)
}

var macqPath: String {
    ProcessInfo.processInfo.environment["MACQ_BIN"] ?? CommandLineTool.bundled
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

