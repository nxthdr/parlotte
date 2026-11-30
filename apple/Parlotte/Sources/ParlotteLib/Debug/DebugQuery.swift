#if DEBUG
import Foundation

/// Minimal path + predicate language over a `DebugJSON` snapshot, used by
/// `POST /wait` so callers block until the app reaches a state instead of
/// sleep-polling `/state`.
///
/// Path: dot-separated segments applied left to right.
///   - `key`     object field
///   - `3`, `-1` array index (negative counts from the end)
///   - `*`       map the rest of the path over every array element
///   - `#`       count of an array / object / string
///
///   `messages.-1.body`, `rooms.*.displayName`, `messages.#`, `recovery.state`
///
/// Operators: `eq`, `ne`, `contains`, `not_contains`, `gt`, `gte`, `lt`,
/// `lte`, `exists`, `missing`. `contains` is substring on strings and
/// element-membership on arrays (so `rooms.*.displayName contains General`).
enum DebugQuery {
    /// Sentinel for "path didn't resolve" — distinct from JSON null.
    struct Missing: CustomStringConvertible { var description: String { "<missing>" } }

    static func resolve(_ path: String, in root: Any) -> Any {
        let segments = path.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        return resolve(segments[...], in: root)
    }

    private static func resolve(_ segments: ArraySlice<String>, in value: Any) -> Any {
        guard let seg = segments.first else { return value }
        let rest = segments.dropFirst()
        switch seg {
        case "*":
            guard let arr = value as? [Any] else { return Missing() }
            return arr.map { resolve(rest, in: $0) }.filter { !($0 is Missing) }
        case "#":
            let count: Int
            if let a = value as? [Any] { count = a.count }
            else if let d = value as? [String: Any] { count = d.count }
            else if let s = value as? String { count = s.count }
            else { return Missing() }
            return resolve(rest, in: count)
        default:
            if let dict = value as? [String: Any] {
                guard let next = dict[seg] else { return Missing() }
                return resolve(rest, in: next)
            }
            if let arr = value as? [Any], let i = Int(seg) {
                let idx = i < 0 ? arr.count + i : i
                guard arr.indices.contains(idx) else { return Missing() }
                return resolve(rest, in: arr[idx])
            }
            return Missing()
        }
    }

    enum QueryError: Error, CustomStringConvertible {
        case unknownOperator(String)
        case missingValue(String)
        var description: String {
            switch self {
            case .unknownOperator(let op):
                return "unknown operator \"\(op)\" (eq, ne, contains, not_contains, gt, gte, lt, lte, exists, missing)"
            case .missingValue(let op): return "operator \"\(op)\" needs a \"value\""
            }
        }
    }

    static func evaluate(_ actual: Any, op: String, expected: Any?) throws -> Bool {
        let needsValue: Set<String> = ["eq", "ne", "contains", "not_contains", "gt", "gte", "lt", "lte"]
        if needsValue.contains(op), expected == nil { throw QueryError.missingValue(op) }
        switch op {
        case "exists": return !(actual is Missing)
        case "missing": return actual is Missing
        case "eq": return equal(actual, expected!)
        case "ne": return !(actual is Missing) && !equal(actual, expected!)
        case "contains": return contains(actual, expected!)
        case "not_contains": return !(actual is Missing) && !contains(actual, expected!)
        case "gt", "gte", "lt", "lte":
            guard let a = number(actual), let e = number(expected!) else { return false }
            switch op {
            case "gt": return a > e
            case "gte": return a >= e
            case "lt": return a < e
            default: return a <= e
            }
        default:
            throw QueryError.unknownOperator(op)
        }
    }

    private static func equal(_ a: Any, _ b: Any) -> Bool {
        if a is Missing { return false }
        if a is NSNull || b is NSNull { return a is NSNull && b is NSNull }
        if let x = a as? String, let y = b as? String { return x == y }
        if a is String || b is String { return false }
        // Booleans only equal booleans: `true` must not match `1`.
        if let x = bool(a), let y = bool(b) { return x == y }
        if bool(a) != nil || bool(b) != nil { return false }
        if let x = number(a), let y = number(b) { return x == y }
        return (a as AnyObject).isEqual(b)
    }

    /// Swift `Bool` and JSON `true`/`false` both bridge to `CFBoolean`; plain
    /// numbers don't. (Avoids `NSNumber(1) as? Bool` succeeding.)
    private static func bool(_ v: Any) -> Bool? {
        guard !(v is String), let n = (v as AnyObject) as? NSNumber,
              CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func contains(_ haystack: Any, _ needle: Any) -> Bool {
        if let s = haystack as? String, let n = needle as? String { return s.contains(n) }
        if let arr = haystack as? [Any] { return arr.contains { equal($0, needle) } }
        return false
    }

    private static func number(_ v: Any) -> Double? {
        guard !(v is String), let n = (v as AnyObject) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }
}
#endif
