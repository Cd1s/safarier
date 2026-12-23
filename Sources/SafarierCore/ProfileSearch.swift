import Foundation

/// Finds environments by what people remember of them: name, group, notes, exit, startup address.
/// Pure and prepared once: folding and pinyin are computed when the index is built, so that a query only compares numbers.
///
/// Every word of the query has to match somewhere. Results are ordered by where the words match (name, group, notes,
/// exit, address), then by how well (`MatchKind`), and otherwise keep the order of the items.
public struct ProfileSearch: Sendable {
    public enum Field: Int, CaseIterable, Sendable {
        case name, group, notes, proxy, node, subscription, url

        /// Exits count alike: people do not know which of the three their environment uses.
        var tier: Int {
            switch self {
            case .name: return 0
            case .group: return 1
            case .notes: return 2
            case .proxy, .node, .subscription: return 3
            case .url: return 4
            }
        }
    }

    /// From best to worst.
    public enum MatchKind: Int, Comparable, Sendable {
        /// The whole field.
        case exact
        /// The beginning of the field.
        case prefix
        /// A whole word further on.
        case word
        /// The beginning of a word.
        case wordStart
        case substring
        /// Chinese by its pronunciation, written in full (the last syllable may be unfinished).
        case pinyin
        /// Chinese by its initials, or a mix of initials and syllables.
        case initials
        /// The letters in this order with others in between.
        case scattered

        public static func < (lhs: MatchKind, rhs: MatchKind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct FieldValue: Equatable, Sendable {
        public let field: Field
        public let text: String

        public init(_ field: Field, _ text: String) {
            self.field = field
            // The scheme is the same nearly everywhere: "http" would find every environment.
            self.text = field == .url ? ProfileSearch.withoutScheme(text) : text
        }
    }

    public struct Item: Equatable, Sendable {
        public let id: UUID
        public let values: [FieldValue]

        public init(id: UUID, values: [FieldValue]) {
            self.id = id
            self.values = values.filter { !$0.text.isEmpty }
        }
    }

    /// Where in one field the query was found.
    public struct Match: Equatable, Sendable {
        public let field: Field
        public let text: String
        public let ranges: [Range<String.Index>]

        /// One line around the first hit; notes can be pages long.
        public func excerpt(maxLength: Int = 48) -> (text: String, ranges: [Range<String.Index>]) {
            let characters = Array(text)
            var offsets = ranges.map { range -> Range<Int> in
                let start = text.distance(from: text.startIndex, to: range.lowerBound)
                return start..<(start + text.distance(from: range.lowerBound, to: range.upperBound))
            }
            var start = 0
            var end = characters.count
            if characters.count > maxLength, let first = offsets.first {
                // Some context before the hit, more after it.
                start = max(0, min(first.lowerBound - maxLength / 4, characters.count - maxLength))
                end = min(characters.count, max(start + maxLength, first.upperBound))
            }
            var line: [Character] = characters[start..<end].map { $0.isNewline ? " " : $0 }
            if start > 0 { line.insert("…", at: 0) }
            if end < characters.count { line.append("…") }
            let shift = start - (start > 0 ? 1 : 0)
            offsets = offsets.compactMap {
                let clamped = $0.clamped(to: start..<end)
                return clamped.isEmpty ? nil : (clamped.lowerBound - shift)..<(clamped.upperBound - shift)
            }
            let result = String(line)
            return (result, offsets.map {
                result.index(result.startIndex, offsetBy: $0.lowerBound)..<result.index(result.startIndex, offsetBy: $0.upperBound)
            })
        }
    }

    public struct Result: Equatable, Identifiable, Sendable {
        public let id: UUID
        /// Parts of the name that matched.
        public let nameRanges: [Range<String.Index>]
        /// Matches outside the name: they explain why this environment is in the list.
        public let otherMatches: [Match]
    }

    /// Scattered letters are a guess. They are offered only when nothing else was found, and only a few.
    public static let maximumScatteredResults = 8

    private let entries: [Entry]

    /// `previous` lends its prepared texts for items that did not change.
    public init(items: [Item], reusing previous: ProfileSearch? = nil) {
        let known = Dictionary((previous?.entries ?? []).map { ($0.item.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pinyin = Pinyin()
        entries = items.map { item in
            if let entry = known[item.id], entry.item == item { return entry }
            return Entry(item: item, texts: item.values.map { PreparedText($0.text, pinyin: &pinyin) })
        }
    }

    /// True when the query contains nothing to search for; `search` returns every item then.
    public static func isBlank(_ query: String) -> Bool { tokens(in: query).isEmpty }

    public func search(_ query: String) -> [Result] {
        let tokens = Self.tokens(in: query)
        guard !tokens.isEmpty else {
            return entries.map { Result(id: $0.item.id, nameRanges: [], otherMatches: []) }
        }
        let phrase = Token(Array(tokens.map(\.scalars).joined(separator: [0x20])))

        var hits: [(entry: Entry, hits: [Hit], score: Score)] = []
        for (position, entry) in entries.enumerated() {
            var found: [Hit] = []
            for token in tokens {
                guard let hit = entry.bestHit(for: token) else { break }
                found.append(hit)
            }
            guard found.count == tokens.count else { continue }
            hits.append((entry, found, Score(
                scattered: found.contains { $0.kind == .scattered },
                cost: found.reduce(0) { $0 + $1.cost },
                phrase: entry.phraseRank(phrase),
                position: position
            )))
        }
        if hits.contains(where: { !$0.score.scattered }) {
            hits.removeAll { $0.score.scattered }
        }
        hits.sort { $0.score < $1.score }
        if hits.first?.score.scattered == true { hits = Array(hits.prefix(Self.maximumScatteredResults)) }
        return hits.map { $0.entry.result(for: $0.hits) }
    }

    // MARK: - Query

    struct Token {
        let scalars: [UInt32]
        let isNumberStart: Bool
        let isNumberEnd: Bool
        /// Pinyin may be mixed with Chinese characters and digits, but needs at least one letter.
        let hasLatinLetter: Bool
        let isAllLetters: Bool

        init(_ scalars: [UInt32]) {
            self.scalars = scalars
            isNumberStart = scalars.first.map(CharacterClass.isDigit) ?? false
            isNumberEnd = scalars.last.map(CharacterClass.isDigit) ?? false
            hasLatinLetter = scalars.contains { (0x61...0x7A).contains($0) }
            isAllLetters = scalars.allSatisfy { CharacterClass($0) == .letter }
        }
    }

    static func tokens(in query: String) -> [Token] {
        query.split { $0.isWhitespace || ",，、;；".contains($0) }
            .map { Token(Folding.scalars(of: withoutScheme(String($0)))) }
            .filter { !$0.scalars.isEmpty }
    }

    private static func withoutScheme(_ text: String) -> String {
        for scheme in ["https://", "http://"] where text.lowercased().hasPrefix(scheme) {
            return String(text.dropFirst(scheme.count))
        }
        return text
    }

    // MARK: - Ranking

    private struct Score: Comparable {
        let scattered: Bool
        let cost: Int
        let phrase: Int
        let position: Int

        static func < (lhs: Score, rhs: Score) -> Bool {
            if lhs.scattered != rhs.scattered { return rhs.scattered }
            if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
            if lhs.phrase != rhs.phrase { return lhs.phrase < rhs.phrase }
            return lhs.position < rhs.position
        }
    }

    private struct Hit {
        let valueIndex: Int
        let field: Field
        let kind: MatchKind
        /// Character offsets in the original text.
        let ranges: [Range<Int>]

        /// The field decides first; there are fewer kinds than the step between two tiers.
        var cost: Int { kind == .scattered ? 1000 : field.tier * 16 + kind.rawValue }
    }

    private struct Entry: Sendable {
        let item: Item
        let texts: [PreparedText]

        func bestHit(for token: Token) -> Hit? {
            var best: Hit?
            for (index, text) in texts.enumerated() {
                let field = item.values[index].field
                // A real match cannot be beaten by a less important field, scattered letters by any real match.
                if let best, best.kind != .scattered, field.tier > best.field.tier { continue }
                guard let match = text.bestMatch(for: token, in: field) else { continue }
                let hit = Hit(valueIndex: index, field: field, kind: match.kind, ranges: match.ranges)
                if best == nil || hit.cost < best!.cost { best = hit }
            }
            return best
        }

        /// Separates results whose words match equally well: the query as typed, in one piece, comes first.
        func phraseRank(_ phrase: Token) -> Int {
            guard let index = item.values.firstIndex(where: { $0.field == .name }),
                  let match = texts[index].literalMatch(for: phrase) else { return 4 }
            switch match.kind {
            case .exact: return 0
            case .prefix: return 1
            case .word, .wordStart: return 2
            default: return 3
            }
        }

        func result(for hits: [Hit]) -> Result {
            var ranges: [Int: [Range<Int>]] = [:]
            for hit in hits { ranges[hit.valueIndex, default: []] += hit.ranges }
            var nameRanges: [Range<String.Index>] = []
            var others: [Match] = []
            for index in ranges.keys.sorted() {
                let value = item.values[index]
                let converted = Self.merged(ranges[index] ?? []).map { range -> Range<String.Index> in
                    let start = value.text.index(value.text.startIndex, offsetBy: range.lowerBound)
                    return start..<value.text.index(start, offsetBy: range.count)
                }
                if value.field == .name {
                    nameRanges = converted
                } else {
                    others.append(Match(field: value.field, text: value.text, ranges: converted))
                }
            }
            return Result(id: item.id, nameRanges: nameRanges, otherMatches: others)
        }

        private static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
            var out: [Range<Int>] = []
            for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = out.last, range.lowerBound <= last.upperBound {
                    out[out.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                } else {
                    out.append(range)
                }
            }
            return out
        }
    }
}

// MARK: - Text

private enum CharacterClass {
    case letter, digit, han, separator

    static func isDigit(_ scalar: UInt32) -> Bool { (0x30...0x39).contains(scalar) }

    static func isHan(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x3007, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }

    init(_ scalar: UInt32) {
        if Self.isDigit(scalar) {
            self = .digit
        } else if (0x61...0x7A).contains(scalar) {
            self = .letter
        } else if Self.isHan(scalar) {
            self = .han
        } else if let value = Unicode.Scalar(scalar), value.properties.isAlphabetic {
            self = .letter
        } else {
            self = .separator
        }
    }
}

private enum Folding {
    /// Letters that Unicode does not regard as an accented version of another one, but that people type without.
    private static let plain: [Character: String] = ["ı": "i", "ł": "l", "ø": "o", "đ": "d", "ß": "ss", "æ": "ae", "œ": "oe"]

    static func scalars(of character: Character) -> [UInt32] {
        if let ascii = character.asciiValue, character != "\r\n" {
            return [UInt32((0x41...0x5A).contains(ascii) ? ascii + 0x20 : ascii)]
        }
        // No locale: a Turkish system would fold "I" to "ı" and stop finding "Instagram".
        let folded = String(character).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        return folded.flatMap { Array((plain[$0] ?? String($0)).unicodeScalars) }.map(\.value)
    }

    static func scalars(of text: String) -> [UInt32] { text.flatMap { scalars(of: $0) } }
}

/// One field, folded, with everything a query needs to know about it.
private struct PreparedText: Sendable {
    /// What pinyin is matched against, one per original character.
    private struct Unit: Sendable {
        let character: Int
        let scalars: [UInt32]
        /// Empty unless this is a Chinese character.
        let syllables: [[UInt32]]
        let isSeparator: Bool
        let startsWord: Bool
    }

    private let scalars: [UInt32]
    /// The original character each scalar came from.
    private let characters: [Int]
    private let startsWord: [Bool]
    /// Empty when the text has no Chinese.
    private let units: [Unit]

    init(_ text: String, pinyin: inout Pinyin) {
        var scalars: [UInt32] = []
        var characters: [Int] = []
        var startsWord: [Bool] = []
        var units: [Unit] = []
        var previous = CharacterClass.separator
        var previousIsLowercase = false
        var hasHan = false
        for (offset, character) in text.enumerated() {
            let folded = Folding.scalars(of: character)
            guard let first = folded.first else { continue }
            let kind = CharacterClass(first)
            let isUppercase = character.isUppercase
            let starts = kind != .separator && (kind != previous || (kind == .letter && isUppercase && previousIsLowercase))
            for (index, scalar) in folded.enumerated() {
                scalars.append(scalar)
                characters.append(offset)
                startsWord.append(index == 0 && starts)
            }
            var syllables: [[UInt32]] = []
            if kind == .han {
                hasHan = true
                syllables = pinyin.syllables(of: character)
            }
            units.append(Unit(character: offset, scalars: folded, syllables: syllables,
                              isSeparator: kind == .separator, startsWord: starts))
            previous = kind
            previousIsLowercase = character.isLowercase
        }
        self.scalars = scalars
        self.characters = characters
        self.startsWord = startsWord
        self.units = hasHan ? units : []
    }

    typealias Found = (kind: ProfileSearch.MatchKind, ranges: [Range<Int>])

    func bestMatch(for token: ProfileSearch.Token, in field: ProfileSearch.Field) -> Found? {
        literalMatch(for: token) ?? pinyinMatch(for: token, in: field) ?? (field == .name ? scatteredMatch(for: token) : nil)
    }

    // MARK: Literal

    func literalMatch(for token: ProfileSearch.Token) -> Found? {
        let needle = token.scalars
        guard let first = needle.first, needle.count <= scalars.count else { return nil }
        var best: Found?
        for start in 0...(scalars.count - needle.count) where scalars[start] == first {
            let end = start + needle.count
            guard scalars[start..<end].elementsEqual(needle) else { continue }
            let kind = self.kind(start: start, end: end, token: token)
            if best == nil || kind < best!.kind {
                best = (kind, [originalRange(start..<end)])
                if kind == .exact || kind == .prefix { break }
            }
        }
        return best
    }

    private func kind(start: Int, end: Int, token: ProfileSearch.Token) -> ProfileSearch.MatchKind {
        if start == 0, end == scalars.count { return .exact }
        // "3" is not what "13" or "30" start or end with, but "03" is the same number.
        if token.isNumberStart, start > 0, CharacterClass.isDigit(scalars[start - 1]) {
            var index = start - 1
            while index >= 0, scalars[index] == 0x30 { index -= 1 }
            if index >= 0, CharacterClass.isDigit(scalars[index]) { return .substring }
            return endsWord(end) ? .word : .substring
        }
        if token.isNumberEnd, end < scalars.count, CharacterClass.isDigit(scalars[end]) { return .substring }
        if start == 0 { return .prefix }
        guard startsWord[start] else { return .substring }
        return endsWord(end) ? .word : .wordStart
    }

    private func endsWord(_ end: Int) -> Bool {
        end == scalars.count || startsWord[end] || CharacterClass(scalars[end]) == .separator
    }

    private func originalRange(_ range: Range<Int>) -> Range<Int> {
        characters[range.lowerBound]..<(characters[range.upperBound - 1] + 1)
    }

    // MARK: Pinyin

    /// Long enough for any name typed in full; bounds the search on pasted text.
    private static let maximumPinyinLength = 40

    private func pinyinMatch(for token: ProfileSearch.Token, in field: ProfileSearch.Field) -> Found? {
        guard !units.isEmpty, field != .url, token.hasLatinLetter, token.scalars.count <= Self.maximumPinyinLength else { return nil }
        // A single letter begins the pronunciation of a character in almost every text; notes are long enough
        // to contain any two initials by chance.
        let isSingle = token.scalars.count == 1
        if isSingle, field != .name { return nil }
        let allowsInitials = field != .notes || token.scalars.count > 2

        var best: (abbreviated: Bool, range: Range<Int>)?
        for start in units.indices where !units[start].isSeparator {
            let unit = units[start]
            // Between Latin letters only a word start makes sense, and one letter has to begin a run of characters.
            if unit.syllables.isEmpty || isSingle, !unit.startsWord { continue }
            guard let end = walk(from: start, token: token.scalars[...], abbreviated: false, readHan: false, fullSyllable: false,
                                 allowsInitials: allowsInitials) else { continue }
            let range = unit.character..<(units[end.unit].character + 1)
            if best == nil || (best!.abbreviated && !end.abbreviated) { best = (end.abbreviated, range) }
            if !end.abbreviated { break }
        }
        guard let best else { return nil }
        return (best.abbreviated ? .initials : .pinyin, [best.range])
    }

    /// Reads `token` along the characters from `index` on. Prefers whole syllables over initials.
    private func walk(from index: Int, token: ArraySlice<UInt32>, abbreviated: Bool, readHan: Bool, fullSyllable: Bool,
                      allowsInitials: Bool) -> (unit: Int, abbreviated: Bool)? {
        guard index < units.count else { return nil }
        let unit = units[index]

        func next(_ consumed: Int, abbreviated: Bool, readHan: Bool, fullSyllable: Bool) -> (unit: Int, abbreviated: Bool)? {
            let rest = token.dropFirst(consumed)
            // Without a character read by its sound this is a literal match, which has been tried before.
            if rest.isEmpty { return readHan ? (index, abbreviated) : nil }
            return walk(from: index + 1, token: rest, abbreviated: abbreviated, readHan: readHan, fullSyllable: fullSyllable,
                        allowsInitials: allowsInitials)
        }

        if token.starts(with: unit.scalars) {
            return next(unit.scalars.count, abbreviated: abbreviated, readHan: readHan, fullSyllable: fullSyllable)
        }
        // People do not type the space in "TikTok 美区 3".
        if unit.isSeparator {
            return walk(from: index + 1, token: token, abbreviated: abbreviated, readHan: readHan, fullSyllable: fullSyllable,
                        allowsInitials: allowsInitials)
        }
        guard !unit.syllables.isEmpty else { return nil }

        var fallback: (unit: Int, abbreviated: Bool)?
        for syllable in unit.syllables {
            if token.starts(with: syllable) {
                if let found = next(syllable.count, abbreviated: abbreviated, readHan: true, fullSyllable: true) {
                    if !found.abbreviated { return found }
                    if fallback == nil { fallback = found }
                }
            } else if syllable.starts(with: token) {
                // The syllable being typed. "z" or "zh" alone is an initial, "zhif" is not.
                let isInitial = !fullSyllable && (token.count == 1 || Self.isDoubleInitial(token))
                if !(abbreviated || isInitial) { return (index, false) }
                if allowsInitials, fallback == nil { fallback = (index, true) }
            }
        }
        guard allowsInitials else { return fallback }
        for syllable in unit.syllables {
            for length in [2, 1] where syllable.count > length && token.count > length && token.starts(with: syllable.prefix(length)) {
                if length == 2, !Self.isDoubleInitial(syllable.prefix(2)) { continue }
                if fallback == nil { fallback = next(length, abbreviated: true, readHan: true, fullSyllable: fullSyllable) }
            }
        }
        return fallback
    }

    /// zh, ch, sh
    private static func isDoubleInitial(_ scalars: ArraySlice<UInt32>) -> Bool {
        guard scalars.count == 2, let first = scalars.first, scalars.last == 0x68 else { return false }
        return first == 0x7A || first == 0x63 || first == 0x73
    }

    // MARK: Scattered letters

    private func scatteredMatch(for token: ProfileSearch.Token) -> Found? {
        // Digits are left out: "13" must not find "Account 1 of 3". Long words always find something somewhere.
        guard token.isAllLetters, (2...12).contains(token.scalars.count) else { return nil }
        var best: [Int]?
        for start in scalars.indices where startsWord[start] && scalars[start] == token.scalars[0] {
            var positions = [start]
            var index = start + 1
            for scalar in token.scalars.dropFirst() {
                while index < scalars.count, scalars[index] != scalar { index += 1 }
                guard index < scalars.count else { break }
                positions.append(index)
                index += 1
            }
            guard positions.count == token.scalars.count else { break }
            let span = positions.last! - start
            // Letters far apart have nothing to do with each other.
            guard span <= token.scalars.count * 5 else { continue }
            if best == nil || span < best!.last! - best!.first! { best = positions }
        }
        guard let best else { return nil }
        return (.scattered, best.map { originalRange($0..<($0 + 1)) })
    }
}
