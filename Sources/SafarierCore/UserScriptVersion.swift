import Foundation

/// Compares `@version` values the way Tampermonkey documents it: parts are separated by dots, a missing part is 0, and
/// each part is read as number, text, number, text. A part without text is newer than the same number with text, so
/// `1.10` > `1.9` and `1.1` > `1.1a`.
public enum UserScriptVersion {
    public static func compare(_ left: String, _ right: String) -> ComparisonResult {
        let a = parts(left), b = parts(right)
        for index in 0..<max(a.count, b.count) {
            let result = compare(part: index < a.count ? a[index] : "", index < b.count ? b[index] : "")
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than installed: String) -> Bool {
        compare(candidate, installed) == .orderedDescending
    }

    private static func parts(_ version: String) -> [Substring] {
        version.trimmingCharacters(in: .whitespacesAndNewlines)[...].split(separator: ".", omittingEmptySubsequences: false)
    }

    private static func compare(part left: Substring, _ right: Substring) -> ComparisonResult {
        var a = left, b = right
        var result = compareNumbers(takeNumber(&a), takeNumber(&b))
        if result == .orderedSame { result = compareTexts(takeText(&a), takeText(&b)) }
        if result == .orderedSame { result = compareNumbers(takeNumber(&a), takeNumber(&b)) }
        // Everything after the second number is one text: `2023-08-17` < `2023-08-17_14-04`.
        return result == .orderedSame ? compareTexts(a, b) : result
    }

    /// Digits as text: dates used as versions can be longer than any integer type.
    private static func takeNumber(_ text: inout Substring) -> (negative: Bool, digits: Substring) {
        var rest = text
        let negative = rest.first == "-" && rest.dropFirst().first?.isASCIIDigit == true
        if negative { rest.removeFirst() }
        let digits = rest.prefix { $0.isASCIIDigit }
        // Only a whole part such as `-1` is a negative number; in `2023-08` the hyphen is text.
        guard !negative || digits.count == rest.count else { return (false, "") }
        text = rest.dropFirst(digits.count)
        return (negative, digits.drop { $0 == "0" })
    }

    private static func takeText(_ text: inout Substring) -> Substring {
        let result = text.prefix { !$0.isASCIIDigit }
        text = text.dropFirst(result.count)
        return result
    }

    private static func compareNumbers(_ a: (negative: Bool, digits: Substring), _ b: (negative: Bool, digits: Substring)) -> ComparisonResult {
        let aNegative = a.negative && !a.digits.isEmpty, bNegative = b.negative && !b.digits.isEmpty
        if aNegative != bNegative { return aNegative ? .orderedAscending : .orderedDescending }
        var result: ComparisonResult = a.digits == b.digits ? .orderedSame : .orderedAscending
        if a.digits.count != b.digits.count {
            result = a.digits.count < b.digits.count ? .orderedAscending : .orderedDescending
        } else if a.digits > b.digits {
            result = .orderedDescending
        }
        guard aNegative, result != .orderedSame else { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    private static func compareTexts(_ a: Substring, _ b: Substring) -> ComparisonResult {
        if a.isEmpty || b.isEmpty { return a.isEmpty == b.isEmpty ? .orderedSame : (a.isEmpty ? .orderedDescending : .orderedAscending) }
        return String(a).compare(String(b), options: .numeric, range: nil, locale: Locale(identifier: "en_US"))
    }
}

private extension Character {
    var isASCIIDigit: Bool { "0" <= self && self <= "9" }
}
