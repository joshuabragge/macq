// --use: the named things a job needs, which choice it gets, and how its command is told.
import Foundation

/// One thing a job needs, and what would do for it.
struct Need {
    let label: String
    let choices: [String]
}

struct Pick {
    let label, choice: String
}

/// "sim=iPhone 16,iPhone 16 Pro", or nil when it is not of that form.
func parseNeed(_ text: String) -> Need? {
    guard let equals = text.firstIndex(of: "=") else { return nil }
    let label = String(text[..<equals])
    let choices = text[text.index(after: equals)...].split(separator: ",", omittingEmptySubsequences: false)
        .map(String.init)
    guard label.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression) != nil,
          !choices.contains("") else { return nil }
    return Need(label: label, choices: choices)
}

/// A different free choice for every need, or nil if there is none. Earlier needs get their
/// earliest choice that still lets the rest be met.
func assign(_ needs: [Need], held: Set<String>) -> [Pick]? {
    var used = held
    func place(_ at: Int) -> [Pick]? {
        if at == needs.count { return [] }
        for choice in needs[at].choices where !used.contains(choice) {
            used.insert(choice)
            if let rest = place(at + 1) { return [Pick(label: needs[at].label, choice: choice)] + rest }
            used.remove(choice)
        }
        return nil
    }
    return place(0)
}

/// Replaces {label} in one argument, in one pass and on the bytes as given. ${label} is the
/// shell's, so it stays.
func substitute(_ word: [CChar], _ picks: [Pick]) -> [CChar] {
    let tokens = picks.map { (Array("{\($0.label)}".utf8CString.dropLast()), $0.choice) }
    var out: [CChar] = [], at = 0
    while at < word.count {
        let shell = at > 0 && word[at - 1] == CChar(UInt8(ascii: "$"))
        if !shell, let (token, choice) = tokens.first(where: { word[at...].starts(with: $0.0) }) {
            out += choice.utf8CString.dropLast()
            at += token.count
        } else {
            out.append(word[at])
            at += 1
        }
    }
    return out
}

func useEnvironment(_ picks: [Pick]) -> [String: String] {
    Dictionary(picks.map { ("MACQ_USE_" + $0.label.uppercased(), $0.choice) }) { first, _ in first }
}

// MARK: - as stored

extension Object {
    var needs: [Need] {
        (self["needs"]?.array?.compactMap(\.object) ?? []).map { need in
            Need(label: need["label"]?.string ?? "",
                 choices: need["choices"]?.array?.compactMap(\.string) ?? [])
        }
    }
    var using: [Pick] {
        (self["using"]?.array?.compactMap(\.object) ?? []).map { pick in
            Pick(label: pick["label"]?.string ?? "", choice: pick["choice"]?.string ?? "")
        }
    }
}

func stored(_ needs: [Need]) -> JSON {
    .array(needs.map { need in
        .object(Object([("label", .string(need.label)),
                        ("choices", .array(need.choices.map { .string($0) }))]))
    })
}

func stored(_ picks: [Pick]) -> JSON {
    .array(picks.map { .object(Object([("label", .string($0.label)), ("choice", .string($0.choice))])) })
}

/// What the running jobs hold between them.
func held(_ running: [Job]) -> Set<String> {
    Set(running.flatMap { $0.using.map(\.choice) })
}

// MARK: - inside another run

/// The picks for a run inside another, which never waits: nil, having said why, if its needs
/// cannot be met. `parent` is nil inside a build started without macq.
func nestedPicks(_ needs: [Need], parent: Job?, running: [Job]) -> [Pick]? {
    var wanted = needs, taken = Set<String>()
    if let parent, !parent.exclusive {
        // only what the parent holds, its choice for the same label first
        wanted = needs.map { need in
            let mine = parent.using.sorted { a, _ in a.label == need.label }
            return Need(label: need.label,
                        choices: mine.map(\.choice).filter(need.choices.contains))
        }
    } else if parent == nil {
        taken = held(running)
    }
    if let picks = assign(wanted, held: taken) { return picks }
    say(parent == nil ? "--use: what this needs is held by a running job"
        : "--use: the outer run holds nothing that will do; declare this on the outer run")
    return nil
}
