import Foundation

/// A subscription is text from a server that nobody checked. These bounds are far above real ones.
enum SubscriptionLimits {
    static let bytes = 8 * 1_024 * 1_024
    /// Entries of any kind, not only usable nodes.
    static let entries = 10_000
    static let nameLength = 128

    static func check(entries count: Int) throws {
        guard count <= entries else { throw SubscriptionParseError.tooManyNodes(entries) }
    }

    /// A name for menus, tables and the terminal: on one line, not endless, and without the marks that change the direction
    /// of the text or hide in it. Joiners stay, because emoji and some scripts need them.
    static func displayName(_ text: String, length: Int = nameLength) -> String {
        var result = String.UnicodeScalarView()
        // One character can consist of any number of scalars.
        let scalars = text.unicodeScalars.prefix(length * 4)
        for scalar in scalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                if let last = result.last, last != " " { result.append(" ") }
            default:
                if !isHidden(scalar.value) { result.append(scalar) }
            }
        }
        let name = String(result)
        guard name.count > length || scalars.endIndex != text.unicodeScalars.endIndex else { return name }
        return String(name.prefix(length)) + "…"
    }

    private static func isHidden(_ value: UInt32) -> Bool {
        switch value {
        case 0xAD, 0x61C, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFEFF: return true
        default: return false
        }
    }
}
