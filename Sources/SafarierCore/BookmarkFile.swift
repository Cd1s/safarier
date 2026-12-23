import Foundation

public enum BookmarkFileError: Error, Equatable {
    case tooLarge(limitMB: Int)
    /// None of the formats we read, or damaged.
    case unrecognized
    case tooManyItems(limit: Int)
    case tooDeep(limit: Int)
    case nothingFound
}

extension BookmarkFileError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .tooLarge(let limit): return L10n.text("文件太大，最多 %lld MB。", limit)
        case .unrecognized: return L10n.text("无法识别这个文件，或者文件已损坏。支持浏览器导出的书签 HTML、Chrome 的 Bookmarks 和 Safari 的 Bookmarks.plist。")
        case .tooManyItems(let limit): return L10n.text("书签太多了，一个集合最多 %lld 项。", limit)
        case .tooDeep(let limit): return L10n.text("文件夹嵌套太深，最多 %lld 层。", limit)
        case .nothingFound: return L10n.text("文件里没有可以导入的书签。")
        }
    }
}

/// The bookmarks read from a file of another browser. Nothing is saved yet: the user sees a summary first.
///
/// The file is data from somewhere. Addresses that are not websites are left out and counted, limits on size, number and
/// depth hold while reading, and a file that breaks one is refused as a whole.
public struct BookmarkImport: Equatable, Sendable {
    public enum Format: Equatable, Sendable { case html, chrome, safari }

    /// Why an entry was left out.
    public enum Skipped: Int, CaseIterable, Sendable {
        /// `javascript:`
        case script
        /// `data:`
        case data
        /// `file:`
        case localFile
        /// Any other scheme: `place:`, `chrome:`, `ftp:`, apps.
        case otherScheme
        /// Not an address.
        case invalid
    }

    public static let maximumFileSize = 32 * 1024 * 1024

    public let format: Format
    public let nodes: [BookmarkNode]
    public let skipped: [Skipped: Int]

    public var skippedCount: Int { skipped.values.reduce(0, +) }

    public init(contentsOf url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // One byte more than allowed tells a file that is too large, whatever its attributes say.
        try self.init(data: try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data())
    }

    public init(data: Data) throws {
        guard data.count <= Self.maximumFileSize else { throw BookmarkFileError.tooLarge(limitMB: Self.maximumFileSize >> 20) }
        var builder = Builder()
        switch Self.detect(data) {
        case .chrome:
            format = .chrome
            try ChromeBookmarks.read(data, into: &builder)
        case .safari:
            format = .safari
            try SafariBookmarks.read(data, into: &builder)
        case .html:
            format = .html
            try BookmarkHTML.read(data, into: &builder)
        }
        nodes = builder.finish()
        skipped = builder.skipped
        guard !nodes.isEmpty || !skipped.isEmpty else { throw BookmarkFileError.nothingFound }
    }

    private static func detect(_ data: Data) -> Format {
        if data.starts(with: Array("bplist".utf8)) { return .safari }
        let head = BookmarkHTML.text(data.prefix(1024)).trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\u{FEFF}"))).lowercased()
        if head.hasPrefix("{") { return .chrome }
        if head.contains("<!doctype plist") || head.contains("<plist") { return .safari }
        return .html
    }

    /// Collects folders and bookmarks in the order of the file and enforces the limits.
    struct Builder {
        private var open: [BookmarkNode] = [BookmarkNode(folder: "")]
        private var visited = 0
        private(set) var skipped: [Skipped: Int] = [:]

        /// Counts what is left out as well: a small file can refer to one entry millions of times.
        mutating func visit() throws {
            visited += 1
            if visited > BookmarkTree.maximumItems { throw BookmarkFileError.tooManyItems(limit: BookmarkTree.maximumItems) }
        }

        mutating func openFolder(_ title: String, addedAt: Date?) throws {
            try visit()
            // The folder itself is one level, and what is inside needs one more.
            if open.count >= BookmarkTree.maximumDepth { throw BookmarkFileError.tooDeep(limit: BookmarkTree.maximumDepth) }
            open.append(BookmarkNode(folder: BookmarkTitle.cleaned(title), addedAt: addedAt))
        }

        mutating func closeFolder() {
            guard open.count > 1, let folder = open.popLast() else { return }
            open[open.count - 1].children.append(folder)
        }

        mutating func add(title: String, address: String, addedAt: Date?) throws {
            try visit()
            let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            // Browsers ignore line breaks and tabs inside an address, so "java\nscript:" is a script as well.
            let compact = String(String.UnicodeScalarView(address.unicodeScalars.filter { $0.value > 0x20 }))
            guard let colon = compact.firstIndex(of: ":") else { return skip(.invalid) }
            switch compact[..<colon].lowercased() {
            case "http", "https":
                guard address.utf8.count <= BookmarkAddress.maximumLength, let url = URL(string: address), BookmarkAddress.isAllowed(url) else {
                    return skip(.invalid)
                }
                open[open.count - 1].children.append(BookmarkNode(title: BookmarkTitle.cleaned(title), url: url, addedAt: addedAt))
            case "javascript", "vbscript": skip(.script)
            case "data": skip(.data)
            case "file": skip(.localFile)
            default: skip(.otherScheme)
            }
        }

        private mutating func skip(_ reason: Skipped) { skipped[reason, default: 0] += 1 }

        mutating func finish() -> [BookmarkNode] {
            while open.count > 1 { closeFolder() }
            return open[0].children
        }
    }

    /// Dates come from the file and may be anything; one from the wrong century says nothing.
    static func date(secondsSince1970 seconds: Double?) -> Date? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < 7_258_118_400 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

// MARK: - Netscape HTML

/// The format every browser exports. There is no closing tag for most of its elements, and exporters differ, so this reads
/// the few tags that matter in one pass and ignores everything else.
public enum BookmarkHTML {
    static func text(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    static func read(_ data: Data, into builder: inout BookmarkImport.Builder) throws {
        var parser = Parser(bytes: Array(text(data).utf8))
        try parser.run(into: &builder)
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        /// Text longer than any title is not kept.
        private static let maximumText = 16 * 1024

        private enum Reading { case nothing, folder, bookmark }
        private var reading = Reading.nothing
        private var textBytes: [UInt8] = []
        private var attributes: [String: String] = [:]
        /// A folder whose list has not started yet.
        private var pendingFolder: (title: String, addedAt: Date?)?
        /// For every open list whether it belongs to a folder.
        private var lists: [Bool] = []
        private var foundList = false

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func run(into builder: inout BookmarkImport.Builder) throws {
            while index < bytes.count {
                guard bytes[index] == UInt8(ascii: "<") else {
                    if reading != .nothing, textBytes.count < Self.maximumText { textBytes.append(bytes[index]) }
                    index += 1
                    continue
                }
                if matches("<!--") {
                    index += 4
                    while index < bytes.count, !matches("-->") { index += 1 }
                    index = min(index + 3, bytes.count)
                    continue
                }
                guard let name = tagName() else {
                    // A bare "<" in a title.
                    if reading != .nothing { textBytes.append(bytes[index]) }
                    index += 1
                    continue
                }
                try handle(name, into: &builder)
            }
            try finishText(into: &builder)
            try flushPendingFolder(into: &builder)
            guard foundList else { throw BookmarkFileError.unrecognized }
        }

        private mutating func handle(_ name: String, into builder: inout BookmarkImport.Builder) throws {
            let isEntry = name == "a" || name == "h3"
            // Whatever starts or ends an entry also ends the one before, whose closing tag may be missing.
            if isEntry || ["/a", "/h3", "dt", "dd", "dl", "/dl", "hr"].contains(name) { try finishText(into: &builder) }
            let found = tagAttributes(keeping: isEntry)
            switch name {
            case "a", "h3":
                attributes = found
                textBytes.removeAll(keepingCapacity: true)
                reading = name == "a" ? .bookmark : .folder
            case "dl":
                foundList = true
                // Lists without a folder nest without limit in a hostile file.
                if lists.count >= 4 * BookmarkTree.maximumDepth { throw BookmarkFileError.tooDeep(limit: BookmarkTree.maximumDepth) }
                if let folder = pendingFolder {
                    pendingFolder = nil
                    try builder.openFolder(folder.title, addedAt: folder.addedAt)
                    lists.append(true)
                } else {
                    lists.append(false)
                }
            case "/dl":
                try flushPendingFolder(into: &builder)
                if lists.popLast() == true { builder.closeFolder() }
            default: break
            }
        }

        private mutating func finishText(into builder: inout BookmarkImport.Builder) throws {
            guard reading != .nothing else { return }
            let kind = reading
            reading = .nothing
            let title = BookmarkHTML.decodingEntities(String(decoding: textBytes, as: UTF8.self))
            let added = BookmarkImport.date(secondsSince1970: attributes["add_date"].flatMap(Double.init))
            try flushPendingFolder(into: &builder)
            if kind == .folder {
                pendingFolder = (title, added)
            } else if let address = attributes["href"] {
                try builder.add(title: title, address: address, addedAt: added)
            }
        }

        /// A folder without a list is empty.
        private mutating func flushPendingFolder(into builder: inout BookmarkImport.Builder) throws {
            guard let folder = pendingFolder else { return }
            pendingFolder = nil
            try builder.openFolder(folder.title, addedAt: folder.addedAt)
            builder.closeFolder()
        }

        private func matches(_ text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard index + count <= bytes.count else { return false }
            return (0..<count).allSatisfy { bytes[index + $0] == text.utf8Start[$0] }
        }

        /// The name after `<` in lower case, with its `/`; leaves `index` behind it. nil when this is not a tag.
        private mutating func tagName() -> String? {
            var end = index + 1
            var name = ""
            while end < bytes.count, name.utf8.count < 16 {
                let byte = bytes[end]
                let isSlash = byte == UInt8(ascii: "/") && name.isEmpty
                guard isSlash || byte == UInt8(ascii: "!") || BookmarkHTML.isAlphanumeric(byte) else { break }
                name.unicodeScalars.append(Unicode.Scalar(byte))
                end += 1
            }
            guard !name.isEmpty, name != "/" else { return nil }
            index = end
            return name.lowercased()
        }

        /// Reads up to and including `>`. Only `href` and `add_date` are kept: icons are whole images.
        private mutating func tagAttributes(keeping: Bool) -> [String: String] {
            var found: [String: String] = [:]
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: ">") { index += 1; break }
                guard BookmarkHTML.isAlphanumeric(byte) else { index += 1; continue }
                let nameStart = index
                while index < bytes.count, BookmarkHTML.isAlphanumeric(bytes[index]) || bytes[index] == UInt8(ascii: "_") || bytes[index] == UInt8(ascii: "-") {
                    index += 1
                }
                let nameRange = nameStart..<index
                skipSpace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { continue }
                index += 1
                skipSpace()
                guard index < bytes.count else { break }
                let quote = bytes[index]
                let valueRange: Range<Int>
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    index += 1
                    let start = index
                    while index < bytes.count, bytes[index] != quote { index += 1 }
                    valueRange = start..<index
                    index = min(index + 1, bytes.count)
                } else {
                    let start = index
                    while index < bytes.count, bytes[index] != UInt8(ascii: ">"), !BookmarkHTML.isSpace(bytes[index]) { index += 1 }
                    valueRange = start..<index
                }
                guard keeping, nameRange.count <= 8 else { continue }
                let name = String(decoding: bytes[nameRange], as: UTF8.self).lowercased()
                guard name == "href" || name == "add_date", found[name] == nil else { continue }
                // Longer than any address we keep: the beginning is enough to say what it is.
                found[name] = BookmarkHTML.decodingEntities(String(decoding: bytes[valueRange].prefix(4 * BookmarkAddress.maximumLength), as: UTF8.self))
            }
            return found
        }

        private mutating func skipSpace() {
            while index < bytes.count, BookmarkHTML.isSpace(bytes[index]) { index += 1 }
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]

    /// One pass: `&amp;lt;` is the text `&lt;`.
    static func decodingEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = Substring(text)
        while let start = rest.firstIndex(of: "&") {
            out += rest[..<start]
            rest = rest[start...]
            let window = rest.prefix(12)
            guard let end = window.firstIndex(of: ";"), let decoded = entity(window[window.index(after: window.startIndex)..<end]) else {
                out += "&"
                rest = rest.dropFirst()
                continue
            }
            out += decoded
            rest = rest[rest.index(after: end)...]
        }
        return out + rest
    }

    private static func entity(_ name: Substring) -> String? {
        guard name.hasPrefix("#") else { return entities[name.lowercased()] }
        let digits = name.dropFirst()
        let isHex = digits.first == "x" || digits.first == "X"
        guard let value = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits), value > 0, let scalar = Unicode.Scalar(value) else { return nil }
        return String(Character(scalar))
    }

    // MARK: Writing

    public static func export(_ nodes: [BookmarkNode], title: String) -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>\(escaped(title))</TITLE>
        <H1>\(escaped(title))</H1>
        <DL><p>

        """
        func write(_ list: [BookmarkNode], _ indent: String) {
            for node in list {
                let date = node.addedAt.flatMap { Int(exactly: $0.timeIntervalSince1970.rounded()) }.map { " ADD_DATE=\"\($0)\"" } ?? ""
                if let url = node.url {
                    out += "\(indent)<DT><A HREF=\"\(escaped(url.absoluteString))\"\(date)>\(escaped(node.title))</A>\n"
                } else {
                    out += "\(indent)<DT><H3\(date)>\(escaped(node.title))</H3>\n\(indent)<DL><p>\n"
                    write(node.children, indent + "    ")
                    out += "\(indent)</DL><p>\n"
                }
            }
        }
        write(nodes, "    ")
        return out + "</DL><p>\n"
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

// MARK: - Chrome

/// The file `Bookmarks` in a Chrome profile (also Edge, Brave, Vivaldi).
enum ChromeBookmarks {
    static func read(_ data: Data, into builder: inout BookmarkImport.Builder) throws {
        // JSONSerialization refuses deeply nested input by itself.
        guard let object = try? JSONSerialization.jsonObject(with: data), let file = object as? [String: Any],
              let roots = file["roots"] as? [String: Any] else { throw BookmarkFileError.unrecognized }
        let known = ["bookmark_bar", "other", "synced"]
        for key in known + roots.keys.filter({ !known.contains($0) }).sorted() {
            guard let root = roots[key] as? [String: Any], let children = root["children"] as? [Any], !children.isEmpty else { continue }
            try read(root, into: &builder)
        }
    }

    private static func read(_ node: [String: Any], into builder: inout BookmarkImport.Builder) throws {
        let title = node["name"] as? String ?? ""
        let added = date(node["date_added"])
        if let address = node["url"] as? String {
            try builder.add(title: title, address: address, addedAt: added)
        } else if let children = node["children"] as? [Any] {
            try builder.openFolder(title, addedAt: added)
            for child in children {
                guard let child = child as? [String: Any] else { try builder.visit(); continue }
                try read(child, into: &builder)
            }
            builder.closeFolder()
        } else {
            try builder.visit()
        }
    }

    /// Microseconds since 1601, written as text.
    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, let microseconds = Double(text) else { return nil }
        return BookmarkImport.date(secondsSince1970: microseconds / 1_000_000 - 11_644_473_600)
    }
}

// MARK: - Safari

/// `~/Library/Safari/Bookmarks.plist`.
enum SafariBookmarks {
    static func read(_ data: Data, into builder: inout BookmarkImport.Builder) throws {
        // The system parser follows nested containers by recursion: a file that is all brackets would exhaust the stack.
        guard PropertyListDepth.isAtMost(4 * BookmarkTree.maximumDepth, in: data) else {
            throw BookmarkFileError.tooDeep(limit: BookmarkTree.maximumDepth)
        }
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = object as? [String: Any], let children = root["Children"] as? [Any] else { throw BookmarkFileError.unrecognized }
        try read(children, into: &builder)
    }

    private static func read(_ list: [Any], into builder: inout BookmarkImport.Builder) throws {
        for item in list {
            guard let node = item as? [String: Any] else { try builder.visit(); continue }
            if let address = node["URLString"] as? String {
                let title = (node["URIDictionary"] as? [String: Any])?["title"] as? String ?? node["Title"] as? String ?? ""
                try builder.add(title: title, address: address, addedAt: nil)
            } else if let children = node["Children"] as? [Any] {
                // The three folders of Safari itself are there even when nothing is in them.
                if children.isEmpty, builtInTitles.contains(node["Title"] as? String ?? "") { try builder.visit(); continue }
                try builder.openFolder(title(node["Title"] as? String ?? ""), addedAt: nil)
                try read(children, into: &builder)
                builder.closeFolder()
            } else {
                // "History" and other proxies.
                try builder.visit()
            }
        }
    }

    private static let builtInTitles: Set = ["BookmarksBar", "BookmarksMenu", "com.apple.ReadingList"]

    private static func title(_ raw: String) -> String {
        switch raw {
        case "BookmarksBar": return L10n.text("个人收藏")
        case "BookmarksMenu": return L10n.text("书签菜单")
        case "com.apple.ReadingList": return L10n.text("阅读列表")
        default: return raw
        }
    }
}

/// Measures how deep the containers of a property list nest, without recursion.
enum PropertyListDepth {
    static func isAtMost(_ limit: Int, in data: Data) -> Bool {
        let bytes = [UInt8](data)
        return bytes.starts(with: Array("bplist".utf8)) ? binary(bytes, limit) : xml(bytes, limit)
    }

    private static func xml(_ bytes: [UInt8], _ limit: Int) -> Bool {
        func has(_ text: StaticString, at index: Int) -> Bool {
            let count = text.utf8CodeUnitCount
            return index + count <= bytes.count && (0..<count).allSatisfy { bytes[index + $0] == text.utf8Start[$0] }
        }
        // Any other encoding could hide the tags from this scan; Safari writes UTF-8.
        if bytes.contains(0) { return false }
        let head = String(decoding: bytes.prefix(256), as: UTF8.self).lowercased()
        if let encoding = head.range(of: "encoding=") {
            guard head[encoding.upperBound...].dropFirst().hasPrefix("utf-8") else { return false }
        }
        var depth = 0
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<") else { index += 1; continue }
            if has("<!--", at: index) {
                index += 4
                while index < bytes.count, !has("-->", at: index) { index += 1 }
            } else if has("<![CDATA[", at: index) {
                index += 9
                while index < bytes.count, !has("]]>", at: index) { index += 1 }
            } else if has("<array", at: index) || has("<dict", at: index) {
                while index < bytes.count, bytes[index] != UInt8(ascii: ">") { index += 1 }
                if index > 0, bytes[index - 1] != UInt8(ascii: "/") { depth += 1 }
                if depth > limit { return false }
            } else if has("</array", at: index) || has("</dict", at: index) {
                depth = max(0, depth - 1)
                index += 1
            } else if depth > 0, has("<!", at: index) || has("<?", at: index) {
                // Declarations belong in front. Here they could hold tags that count for us and not for the parser.
                return false
            } else {
                index += 1
            }
        }
        return true
    }

    /// Goes level by level from the top object. Objects may be shared, so each counts once, at the deepest level it was
    /// seen; a file that keeps pushing objects deeper runs into the limit, and so does one that contains itself.
    private static func binary(_ bytes: [UInt8], _ limit: Int) -> Bool {
        guard bytes.count >= 40 else { return false }
        let trailer = bytes.count - 32
        func number(at offset: Int, size: Int) -> Int? {
            guard (1...8).contains(size), offset >= 0, offset <= bytes.count - size else { return nil }
            var value: UInt64 = 0
            for index in offset..<(offset + size) { value = value << 8 | UInt64(bytes[index]) }
            return Int(exactly: value)
        }
        let offsetSize = Int(bytes[trailer + 6]), referenceSize = Int(bytes[trailer + 7])
        guard let count = number(at: trailer + 8, size: 8), let top = number(at: trailer + 16, size: 8),
              let table = number(at: trailer + 24, size: 8), (1...8).contains(offsetSize), (1...8).contains(referenceSize),
              count > 0, count <= bytes.count, table < trailer, top < count else { return false }

        var budget = 0
        /// The objects a container refers to; nil when the file is damaged.
        func references(of object: Int) -> [Int]? {
            guard let start = number(at: table + object * offsetSize, size: offsetSize), start < trailer else { return nil }
            let marker = bytes[start]
            let kind = marker >> 4
            guard kind == 0xA || kind == 0xC || kind == 0xD else { return [] }
            var length = Int(marker & 0x0F)
            var position = start + 1
            if length == 0x0F {
                guard position < trailer, bytes[position] >> 4 == 0x1, bytes[position] & 0x0F <= 3 else { return nil }
                let size = 1 << Int(bytes[position] & 0x0F)
                guard let long = number(at: position + 1, size: size) else { return nil }
                length = long
                position += 1 + size
            }
            guard length <= bytes.count else { return nil }
            let total = kind == 0xD ? 2 * length : length
            guard total * referenceSize <= trailer - position else { return nil }
            // Containers do not overlap in a real file. In a crafted one they could, and reading would never end.
            budget -= total
            guard budget >= 0 else { return nil }
            var out: [Int] = []
            out.reserveCapacity(total)
            for index in 0..<total {
                guard let reference = number(at: position + index * referenceSize, size: referenceSize), reference < count else { return nil }
                out.append(reference)
            }
            return out
        }

        var level: Set<Int> = [top]
        for _ in 0...limit {
            var next = Set<Int>()
            budget = bytes.count
            for object in level {
                guard let found = references(of: object) else { return false }
                next.formUnion(found)
            }
            if next.isEmpty { return true }
            level = next
        }
        return false
    }
}
