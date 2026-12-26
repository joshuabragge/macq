// JSON that keeps the order of keys and every field, as the state file needs: history is kept
// in order of use, and other copies of macq may write fields this one does not know. Output is
// byte for byte what Python's json.dumps wrote, so history keys from earlier versions match.
import Foundation

struct Object {
    private(set) var keys: [String] = []
    private var values: [String: JSON] = [:]

    init() {}
    init(_ pairs: [(String, JSON)]) { for (key, value) in pairs { self[key] = value } }

    var count: Int { keys.count }
    var firstKey: String? { keys.first }

    subscript(key: String) -> JSON? {
        get { values[key] }
        set {
            if let value = newValue {
                if values.updateValue(value, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }
}

enum JSON {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object(Object)

    var int: Int? {
        if case .int(let v) = self { return v }
        if case .double(let v) = self { return Int(exactly: v.rounded(.towardZero)) }
        return nil
    }
    var number: Double? {
        if case .int(let v) = self { return Double(v) }
        if case .double(let v) = self { return v }
        return nil
    }
    var string: String? { if case .string(let v) = self { return v }; return nil }
    var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
    var array: [JSON]? { if case .array(let v) = self { return v }; return nil }
    var object: Object? { if case .object(let v) = self { return v }; return nil }

    init(_ value: String?) { self = value.map { .string($0) } ?? .null }
    init(_ value: Int?) { self = value.map { .int($0) } ?? .null }
    init(_ value: Double?) { self = value.map { .double($0) } ?? .null }
    init(_ value: Bool?) { self = value.map { .bool($0) } ?? .null }

    // MARK: writing

    /// Compact when indent is nil, as json.dumps(x); otherwise as json.dumps(x, indent: n).
    func text(indent: Int? = nil) -> String {
        var out = ""
        write(&out, indent, 0)
        return out
    }

    private func write(_ out: inout String, _ indent: Int?, _ depth: Int) {
        func group(_ open: String, _ close: String, _ count: Int,
                   _ item: (Int, inout String) -> Void) {
            out += open
            for i in 0..<count {
                if i > 0 { out += indent == nil ? ", " : "," }
                if let n = indent { out += "\n" + String(repeating: " ", count: n * (depth + 1)) }
                item(i, &out)
            }
            if let n = indent, count > 0 { out += "\n" + String(repeating: " ", count: n * depth) }
            out += close
        }
        switch self {
        case .null: out += "null"
        case .bool(let v): out += v ? "true" : "false"
        case .int(let v): out += String(v)
        case .double(let v): out += String(v)
        case .string(let v): JSON.quote(v, &out)
        case .array(let v):
            group("[", "]", v.count) { i, out in v[i].write(&out, indent, depth + 1) }
        case .object(let v):
            group("{", "}", v.count) { i, out in
                JSON.quote(v.keys[i], &out)
                out += ": "
                v[v.keys[i]]!.write(&out, indent, depth + 1)
            }
        }
    }

    private static func quote(_ text: String, _ out: inout String) {
        out += "\""
        for unit in text.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            default: out += String(format: "\\u%04x", unit)
            }
        }
        out += "\""
    }

    // MARK: reading

    static func parse(_ data: Data) -> JSON? {
        var parser = Parser(bytes: [UInt8](data))
        guard let value = parser.value(0) else { return nil }
        parser.space()
        return parser.at == parser.bytes.count ? value : nil
    }

    private struct Parser {
        let bytes: [UInt8]
        var at = 0

        mutating func space() {
            while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
        }

        mutating func take(_ word: String) -> Bool {
            space()
            guard bytes[at...].starts(with: word.utf8) else { return false }
            at += word.utf8.count
            return true
        }

        mutating func value(_ depth: Int) -> JSON? {
            space()
            guard at < bytes.count, depth < 64 else { return nil }
            if take("null") { return .null }
            if take("true") { return .bool(true) }
            if take("false") { return .bool(false) }
            if bytes[at] == UInt8(ascii: "\"") { return string().map { .string($0) } }
            if take("[") {
                var items: [JSON] = []
                if take("]") { return .array(items) }
                repeat {
                    guard let item = value(depth + 1) else { return nil }
                    items.append(item)
                } while take(",")
                return take("]") ? .array(items) : nil
            }
            if take("{") {
                var object = Object()
                if take("}") { return .object(object) }
                repeat {
                    space()
                    guard let key = string(), take(":"), let item = value(depth + 1) else { return nil }
                    object[key] = item
                } while take(",")
                return take("}") ? .object(object) : nil
            }
            let start = at
            while at < bytes.count, "+-.eE0123456789".utf8.contains(bytes[at]) { at += 1 }
            let text = String(decoding: bytes[start..<at], as: UTF8.self)
            if let v = Int(text) { return .int(v) }
            return Double(text).map { .double($0) }
        }

        mutating func string() -> String? {
            guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { return nil }
            at += 1
            var units: [UInt16] = []
            var plain = at
            func flush(_ end: Int) {
                units += Array(String(decoding: bytes[plain..<end], as: UTF8.self).utf16)
            }
            while at < bytes.count {
                if bytes[at] == UInt8(ascii: "\"") {
                    flush(at)
                    at += 1
                    return String(decoding: units, as: UTF16.self)
                }
                if bytes[at] != UInt8(ascii: "\\") { at += 1; continue }
                flush(at)
                guard at + 1 < bytes.count else { return nil }
                let escape = bytes[at + 1]
                at += 2
                switch escape {
                case UInt8(ascii: "b"): units.append(0x08)
                case UInt8(ascii: "t"): units.append(0x09)
                case UInt8(ascii: "n"): units.append(0x0A)
                case UInt8(ascii: "f"): units.append(0x0C)
                case UInt8(ascii: "r"): units.append(0x0D)
                case UInt8(ascii: "u"):
                    guard at + 4 <= bytes.count,
                          let unit = UInt16(String(decoding: bytes[at..<at + 4], as: UTF8.self),
                                            radix: 16) else { return nil }
                    units.append(unit)
                    at += 4
                default: units.append(UInt16(escape))
                }
                plain = at
            }
            return nil
        }
    }
}
