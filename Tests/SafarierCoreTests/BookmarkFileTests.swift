import XCTest
@testable import SafarierCore

final class BookmarkFileTests: XCTestCase {
    private func read(_ text: String) throws -> BookmarkImport { try BookmarkImport(data: Data(text.utf8)) }

    private func outline(_ nodes: [BookmarkNode]) -> [String] {
        var out: [String] = []
        BookmarkTree(nodes).forEach { node, path in
            out.append((path + [node.title]).joined(separator: "/") + (node.url.map { " " + $0.absoluteString } ?? "/"))
        }
        return out
    }

    private func assertFails(_ data: Data, _ expected: BookmarkFileError, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try BookmarkImport(data: data), file: file, line: line) {
            XCTAssertEqual($0 as? BookmarkFileError, expected, file: file, line: line)
        }
    }

    // MARK: HTML

    func testChromeStyleHTML() throws {
        let result = try read("""
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- <DT><A HREF="https://comment.example.com/">not real</A> -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE><H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1700000000" PERSONAL_TOOLBAR_FOLDER="true">Bar &amp; more</H3>
            <DL><p>
                <DT><A HREF="https://example.com/?a=1&amp;b=2" ADD_DATE="1700000001" ICON="data:image/png;base64,AAAA>BBB">A &lt;b&gt; &#20013;&#x6587; &amp;lt;</A>
                <DD>A description with <A nothing>
                <DT><H3>Empty</H3>
                <DL><p>
                </DL><p>
            </DL><p>
            <HR>
            <DT><A HREF='http://single.example.com/'>Single</A>
        </DL><p>
        """)
        XCTAssertEqual(result.format, .html)
        XCTAssertEqual(outline(result.nodes), [
            "Bar & more/", "Bar & more/A <b> 中文 &lt; https://example.com/?a=1&b=2", "Bar & more/Empty/", "Single http://single.example.com/",
        ])
        XCTAssertEqual(result.nodes.first?.addedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(result.skipped, [:])
    }

    func testBrokenHTMLKeepsWhatIsReadable() throws {
        let result = try read("""
        <dl><dt><h3>Folder<dl><dt><a href=https://one.example.com/>One<dt><a href="https://two.example.com/">T<i>w</i>o</a>
        <dt><h3>No list</h3><dt><a href="https://three.example.com/">Three < four
        """)
        XCTAssertEqual(outline(result.nodes), [
            "Folder/", "Folder/One https://one.example.com/", "Folder/Two https://two.example.com/", "Folder/No list/",
            "Folder/Three < four https://three.example.com/",
        ])
    }

    func testAddressesThatAreNotWebsitesAreLeftOutAndCounted() throws {
        let addresses = [
            "javascript:alert(1)", " JaVaScRiPt:alert(1)", "java&#10;script:alert(1)", "&#106;avascript:alert(1)", "vbscript:x",
            "data:text/html,&lt;script&gt;", "file:///etc/passwd", "place:sort=8", "chrome://settings", "ftp://example.com/",
            "https://", "relative/path", "", "https://ok.example.com/",
        ]
        let result = try read("<DL>" + addresses.map { "<DT><A HREF=\"\($0)\">x</A>" }.joined() + "</DL>")
        XCTAssertEqual(outline(result.nodes), ["x https://ok.example.com/"])
        XCTAssertEqual(result.skipped, [.script: 5, .data: 1, .localFile: 1, .otherScheme: 3, .invalid: 3])
        XCTAssertEqual(result.skippedCount, 13)
    }

    func testTitlesCannotFakeAnotherLineOrDirection() throws {
        let result = try read("<DL><DT><A HREF=\"https://example.com/\">a\n\n b\u{0007}\u{202E}c\u{2066}</A><DT><A HREF=\"https://example.com/l\">\(String(repeating: "x", count: 50_000))</A></DL>")
        XCTAssertEqual(result.nodes[0].title, "a b c")
        XCTAssertEqual(result.nodes[1].title.count, BookmarkTitle.maximumLength)
    }

    func testHTMLLimits() throws {
        let many = "<DL>" + String(repeating: "<DT><A HREF=\"https://example.com/\">x</A>", count: BookmarkTree.maximumItems + 1)
        assertFails(Data(many.utf8), .tooManyItems(limit: BookmarkTree.maximumItems))
        let refused = "<DL>" + String(repeating: "<A HREF=\"javascript:1\">", count: BookmarkTree.maximumItems + 1) + "</A>"
        assertFails(Data(refused.utf8), .tooManyItems(limit: BookmarkTree.maximumItems))
        assertFails(Data(("<DL>" + String(repeating: "<DT><H3>f</H3><DL>", count: 40)).utf8), .tooDeep(limit: BookmarkTree.maximumDepth))
        assertFails(Data(String(repeating: "<DL>", count: 100_000).utf8), .tooDeep(limit: BookmarkTree.maximumDepth))
        assertFails(Data(count: BookmarkImport.maximumFileSize + 1), .tooLarge(limitMB: 32))
    }

    func testUnfinishedMarkupEnds() throws {
        for tail in ["<!-- ", "<A HREF=\"https://example.com/", "<A HREF", "<A HREF=", "<", "</", "&#", "<A HREF='x"] {
            let result = try read("<DL><DT><A HREF=\"https://ok.example.com/\">ok</A>" + tail)
            XCTAssertEqual(result.nodes.first?.title, "ok", tail)
        }
    }

    func testOtherFilesAreNotRecognized() {
        for text in ["", "hello", "<html><body><a href=\"https://example.com/\">x</a></body></html>", "{\"a\": 1}", "{ broken", "<plist><array/></plist>"] {
            assertFails(Data(text.utf8), .unrecognized)
        }
        assertFails(Data("<DL></DL>".utf8), .nothingFound)
        assertFails(Data((0..<255).map { UInt8($0) }), .unrecognized)
    }

    func testReadsNoMoreOfAFileThanAllowed() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString).html")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("<DL><DT><A HREF=\"https://example.com/\">x</A></DL>".utf8).write(to: file)
        XCTAssertEqual(try BookmarkImport(contentsOf: file).nodes.count, 1)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 1 << 34)
        try handle.close()
        XCTAssertThrowsError(try BookmarkImport(contentsOf: file)) { XCTAssertEqual($0 as? BookmarkFileError, .tooLarge(limitMB: 32)) }
    }

    func testExportReadsBackTheSame() throws {
        let nodes = [
            BookmarkNode(folder: "A \"quoted\" <folder> & 'more'", children: [
                BookmarkNode(title: "</A><script>", url: URL(string: "https://example.com/?a=1&amp=2&q=%22%3E")!, addedAt: Date(timeIntervalSince1970: 1_700_000_000)),
                BookmarkNode(folder: "空"),
            ]),
            BookmarkNode(title: "", url: URL(string: "https://user:pw@example.com:8443/'x'#y")!),
        ]
        let html = BookmarkHTML.export(nodes, title: "书签 <1>")
        XCTAssertFalse(html.contains("<script>"))
        let result = try read(html)
        XCTAssertEqual(outline(result.nodes), outline(nodes))
        XCTAssertEqual(result.nodes[0].children[0].addedAt, nodes[0].children[0].addedAt)
        XCTAssertEqual(result.skippedCount, 0)
    }

    func testEntitiesAreDecodedOnce() {
        XCTAssertEqual(BookmarkHTML.decodingEntities("&amp;lt; &AMP; &unknown; &#0; &#xD800; &#x1F600; & &; &#99999999999;"),
                       "&lt; & &unknown; &#0; &#xD800; 😀 & &; &#99999999999;")
    }

    // MARK: Chrome

    func testChromeJSON() throws {
        let result = try read("""
        {"checksum": "x", "version": 1, "roots": {
          "synced": {"children": [], "name": "Mobile", "type": "folder"},
          "other": {"children": [{"type": "url", "name": "Bad", "url": "javascript:void(0)"}, 7, {"type": "folder"}], "name": "Other", "type": "folder"},
          "bookmark_bar": {"type": "folder", "name": "Bar", "children": [
            {"type": "url", "name": "One", "url": "https://one.example.com/", "date_added": "13344473600000000"},
            {"type": "folder", "name": "Sub", "children": [{"type": "url", "name": "Two", "url": "https://two.example.com/"}]}
          ]}
        }}
        """)
        XCTAssertEqual(result.format, .chrome)
        XCTAssertEqual(outline(result.nodes), ["Bar/", "Bar/One https://one.example.com/", "Bar/Sub/", "Bar/Sub/Two https://two.example.com/", "Other/"])
        XCTAssertEqual(result.nodes[0].children[0].addedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(result.skipped, [.script: 1])
    }

    func testChromeJSONLimits() {
        func nested(_ depth: Int) -> Data {
            let open = String(repeating: "{\"name\":\"f\",\"children\":[", count: depth)
            return Data(("{\"roots\":{\"other\":" + open + String(repeating: "]}", count: depth) + "}}").utf8)
        }
        assertFails(nested(40), .tooDeep(limit: BookmarkTree.maximumDepth))
        assertFails(nested(100_000), .unrecognized)
        let many = String(repeating: "0,", count: BookmarkTree.maximumItems) + "0"
        assertFails(Data(("{\"roots\":{\"other\":{\"children\":[" + many + "]}}}").utf8), .tooManyItems(limit: BookmarkTree.maximumItems))
    }

    // MARK: Safari

    private func leaf(_ title: String, _ address: String) -> [String: Any] {
        ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": address, "URIDictionary": ["title": title]]
    }

    private func list(_ title: String, _ children: [Any]) -> [String: Any] {
        ["WebBookmarkType": "WebBookmarkTypeList", "Title": title, "Children": children]
    }

    func testSafariPlistInBothFormats() throws {
        let root = list("", [
            ["WebBookmarkType": "WebBookmarkTypeProxy", "Title": "History"],
            list("BookmarksBar", [leaf("One", "https://one.example.com/"), list("Sub", [leaf("Two", "https://two.example.com/")])]),
            list("BookmarksMenu", []),
            list("com.apple.ReadingList", [leaf("Local", "file:///etc/passwd"), leaf("Later", "https://later.example.com/")]),
        ])
        for format in [PropertyListSerialization.PropertyListFormat.binary, .xml] {
            let result = try BookmarkImport(data: PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0))
            XCTAssertEqual(result.format, .safari)
            XCTAssertEqual(outline(result.nodes), [
                "个人收藏/", "个人收藏/One https://one.example.com/", "个人收藏/Sub/", "个人收藏/Sub/Two https://two.example.com/",
                "阅读列表/", "阅读列表/Later https://later.example.com/",
            ])
            XCTAssertEqual(result.skipped, [.localFile: 1])
        }
    }

    func testDeepPropertyListsAreRefusedBeforeTheSystemReadsThem() throws {
        func xml(_ body: String, prolog: String = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>") -> Data {
            Data((prolog + "<plist version=\"1.0\">" + body + "</plist>").utf8)
        }
        let deep = String(repeating: "<array>", count: 1_000_000)
        let tooDeep = BookmarkFileError.tooDeep(limit: BookmarkTree.maximumDepth)
        assertFails(xml(deep), tooDeep)
        // Closing tags that the parser does not see must not make room for more.
        assertFails(xml(String(repeating: "<array><!--</array>-->", count: 1_000)), tooDeep)
        assertFails(xml(String(repeating: "<array><?</array>?>", count: 1_000)), tooDeep)
        assertFails(xml(String(repeating: "</array>", count: 1_000) + String(repeating: "<array>", count: 1_000)), tooDeep)
        assertFails(xml(deep, prolog: "<?xml version=\"1.0\" encoding=\"UTF-7\"?>"), tooDeep)
        XCTAssertTrue(PropertyListDepth.isAtMost(2, in: xml("<array><array><string>x</string></array><array/><dict></dict></array>")))
        XCTAssertFalse(PropertyListDepth.isAtMost(1, in: xml("<array><array></array></array>")))
    }

    /// A binary property list by hand: `objects` are written as they are, references take two bytes.
    private func binaryPlist(_ objects: [[UInt8]]) -> Data {
        func big(_ value: Int, _ size: Int) -> [UInt8] { (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        var bytes = Array("bplist00".utf8)
        var offsets: [Int] = []
        for object in objects {
            offsets.append(bytes.count)
            bytes += object
        }
        let table = bytes.count
        for offset in offsets { bytes += big(offset, 4) }
        bytes += [0, 0, 0, 0, 0, 0, 4, 2] + big(objects.count, 8) + big(0, 8) + big(table, 8)
        return Data(bytes)
    }

    func testBinaryPropertyListDepth() {
        func array(_ reference: Int) -> [UInt8] { [0xA1, UInt8(reference >> 8), UInt8(reference & 0xFF)] }
        let chain = (0..<10).map { array($0 + 1) } + [[0xA0]]
        XCTAssertTrue(PropertyListDepth.isAtMost(11, in: binaryPlist(chain)))
        XCTAssertFalse(PropertyListDepth.isAtMost(5, in: binaryPlist(chain)))
        let tooDeep = BookmarkFileError.tooDeep(limit: BookmarkTree.maximumDepth)
        assertFails(binaryPlist((0..<60_000).map { array($0 + 1) } + [[0xA0]]), tooDeep)
        assertFails(binaryPlist([array(0)]), tooDeep)
        // References behind the end, a length that is not there, and a truncated file.
        XCTAssertFalse(PropertyListDepth.isAtMost(100, in: binaryPlist([array(9)])))
        XCTAssertFalse(PropertyListDepth.isAtMost(100, in: binaryPlist([[0xAF, 0x13, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]])))
        XCTAssertFalse(PropertyListDepth.isAtMost(100, in: Data("bplist00".utf8)))
    }

    /// Every level holds the next one twice: a few hundred bytes that stand for a billion folders.
    func testSharedObjectsDoNotMultiply() throws {
        var node = list("f", [leaf("x", "https://example.com/")])
        for _ in 0..<28 { node = list("f", [node, node]) }
        XCTAssertThrowsError(try {
            var builder = BookmarkImport.Builder()
            func walk(_ node: [String: Any]) throws {
                try builder.openFolder("f", addedAt: nil)
                for child in node["Children"] as? [Any] ?? [] { if let child = child as? [String: Any] { try walk(child) } }
                builder.closeFolder()
            }
            try walk(node)
        }()) { XCTAssertEqual($0 as? BookmarkFileError, .tooManyItems(limit: BookmarkTree.maximumItems)) }
    }
}
