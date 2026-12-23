import XCTest
@testable import SafarierCore

final class ProfileSearchTests: XCTestCase {
    private typealias Value = ProfileSearch.FieldValue

    /// Items named after their names, so that expectations read like the result list.
    private func index(_ items: [(String, [Value])]) -> (search: ProfileSearch, names: [UUID: String]) {
        var names: [UUID: String] = [:]
        let built = items.map { name, values -> ProfileSearch.Item in
            let id = UUID()
            names[id] = name
            return .init(id: id, values: [Value(.name, name)] + values)
        }
        return (ProfileSearch(items: built), names)
    }

    private func find(_ query: String, in names: [String]) -> [String] {
        find(query, in: names.map { ($0, []) })
    }

    private func find(_ query: String, in items: [(String, [Value])]) -> [String] {
        let (search, names) = index(items)
        return search.search(query).compactMap { names[$0.id] }
    }

    /// The matched part of the name, as the list would emphasize it.
    private func matchedName(_ query: String, in name: String) -> [String]? {
        let (search, _) = index([(name, [])])
        return search.search(query).first?.nameRanges.map { String(name[$0]) }
    }

    // MARK: - Words

    func testBlankQueryReturnsEverythingInOrder() {
        for query in ["", "  ", ",，、", "https://"] {
            XCTAssertEqual(find(query, in: ["b", "a", "c"]), ["b", "a", "c"], query)
            XCTAssertTrue(ProfileSearch.isBlank(query))
        }
        XCTAssertFalse(ProfileSearch.isBlank("a"))
    }

    func testEveryWordHasToMatchSomewhere() {
        let items: [(String, [Value])] = [
            ("Shop", [Value(.notes, "alice@example.com"), Value(.proxy, "US exit")]),
            ("Shop 2", [Value(.notes, "bob@example.com"), Value(.proxy, "US exit")]),
        ]
        XCTAssertEqual(find("us alice", in: items), ["Shop"])
        XCTAssertEqual(find("alice, shop", in: items), ["Shop"])
        XCTAssertEqual(find("alice bob", in: items), [])
    }

    func testCaseAccentsAndWidthAreIgnored() {
        XCTAssertEqual(find("CAFE", in: ["Café Zürich"]), ["Café Zürich"])
        XCTAssertEqual(find("zürich", in: ["Cafe Zurich"]), ["Cafe Zurich"])
        XCTAssertEqual(find("ｓｈｏｐ３", in: ["Shop3"]), ["Shop3"])
        XCTAssertEqual(find("shop3", in: ["ＳＨＯＰ３"]), ["ＳＨＯＰ３"])
        XCTAssertEqual(find("instagram", in: ["INSTAGRAM"]), ["INSTAGRAM"])
        XCTAssertEqual(find("istanbul", in: ["İstanbul", "ıstanbul"]), ["İstanbul", "ıstanbul"])
        XCTAssertEqual(find("магазин", in: ["МАГАЗИН 1"]), ["МАГАЗИН 1"])
        XCTAssertEqual(find("美区\u{3000}3", in: ["美区 3"]), ["美区 3"], "the full-width space separates words too")
    }

    // MARK: - Ranking

    func testBetterMatchKindsComeFirst() {
        XCTAssertEqual(
            find("work", in: ["Homework", "My Workshop", "My Work", "Workshop", "Work"]),
            ["Work", "Workshop", "My Work", "My Workshop", "Homework"]
        )
        XCTAssertEqual(find("tok", in: ["Stoke", "TikTok"]), ["TikTok", "Stoke"], "capitals inside a word start one as well")
    }

    func testNameBeatsGroupBeatsNotesBeatsExitBeatsAddress() {
        XCTAssertEqual(
            find("amazon", in: [
                ("d", [Value(.url, "https://amazon.com")]),
                ("c2", [Value(.subscription, "amazon")]),
                ("c1", [Value(.proxy, "amazon")]),
                ("b", [Value(.notes, "old amazon login")]),
                ("g", [Value(.group, "The amazonians")]),
                ("My amazonia", []),
            ]),
            ["My amazonia", "g", "b", "c2", "c1", "d"]
        )
    }

    func testNumbersInNamesAreWholeNumbers() {
        let names = ["Account 13", "Account 30", "30 days", "Account 103", "Account 3", "Account 03", "号3"]
        XCTAssertEqual(Array(find("3", in: names).prefix(3)), ["Account 3", "Account 03", "号3"])
        XCTAssertEqual(Set(find("3", in: names)), Set(names), "the others stay findable")
        XCTAssertEqual(find("account 3", in: names).first, "Account 3")
        XCTAssertEqual(find("account3", in: ["Account13", "Account30", "Account3"]), ["Account3", "Account30"])
        XCTAssertEqual(find("13", in: ["Account 1 of 3", "Account 13"]), ["Account 13"], "digits are never scattered")
    }

    func testQueryInOnePieceComesFirst() {
        XCTAssertEqual(find("account 3", in: ["3 Account", "Account 3 old", "Account 3"]).prefix(2), ["Account 3", "Account 3 old"])
    }

    func testTiesKeepTheGivenOrder() {
        XCTAssertEqual(find("shop", in: ["Shop C", "Shop A", "Shop B"]), ["Shop C", "Shop A", "Shop B"])
    }

    // MARK: - Pinyin

    func testChineseIsFoundByPronunciation() {
        for query in ["支付宝", "付", "zhifubao", "ZhiFuBao", "zfb", "zhif", "zhifb", "zfbao", "fubao", "z", "zh"] {
            XCTAssertEqual(find(query, in: ["支付宝"]), ["支付宝"], query)
        }
        for query in ["zhifubaox", "zbf", "hifu", "b"] {
            XCTAssertEqual(find(query, in: ["支付宝"]), [], query)
        }
    }

    func testPronunciationWinsOverInitialsAndTextOverBoth() {
        XCTAssertEqual(find("fu", in: ["发票屋 复", "富", "fu"]), ["fu", "发票屋 复", "富"])
        XCTAssertEqual(find("sh", in: ["上海", "Shop"]), ["Shop", "上海"])
        XCTAssertEqual(find("xian", in: ["西安"]), ["西安"], "two syllables that could be one")
        XCTAssertEqual(find("mei", in: ["买二一", "美区"]), ["美区"])
    }

    func testCharactersWithSeveralReadings() {
        XCTAssertEqual(find("yinhang", in: ["银行"]), ["银行"])
        XCTAssertEqual(find("yh", in: ["银行"]), ["银行"])
        XCTAssertEqual(find("chongqing", in: ["重庆"]), ["重庆"])
        XCTAssertEqual(find("cq", in: ["重庆"]), ["重庆"])
        XCTAssertEqual(find("zhongyao", in: ["重要"]), ["重要"])
        XCTAssertEqual(find("yinyue", in: ["音乐"]), ["音乐"])
        XCTAssertEqual(find("kuaile", in: ["快乐"]), ["快乐"])
        for query in ["lvse", "luse", "lyuse"] { XCTAssertEqual(find(query, in: ["绿色"]), ["绿色"], query) }
        for query in ["nvzhuang", "nuzhuang"] { XCTAssertEqual(find(query, in: ["女装"]), ["女装"], query) }
    }

    func testMixedText() {
        let name = "TikTok 美区 3"
        for query in ["tiktok", "tiktok meiqu", "tiktokmeiqu", "tiktokmq", "mq", "mq3", "meiqu3", "tik 3", "美区 3", "mei区"] {
            XCTAssertEqual(find(query, in: [name]), [name], query)
        }
        XCTAssertEqual(find("mq3", in: ["美区 13", "美区 3"]), ["美区 3"])
    }

    func testOneOrTwoInitialsDoNotFindEveryChineseNote() {
        let items: [(String, [Value])] = [("Shop", [Value(.notes, "这是主要的收款账号，不要修改密码")])]
        XCTAssertEqual(find("s", in: [("X", items[0].1)]), [])
        XCTAssertEqual(find("sk", in: [("X", items[0].1)]), [])
        XCTAssertEqual(find("skz", in: [("X", items[0].1)]), ["X"])
        XCTAssertEqual(find("shoukuan", in: [("X", items[0].1)]), ["X"])
    }

    // MARK: - Scattered letters

    func testScatteredLettersAreTheLastResort() {
        XCTAssertEqual(find("fb", in: ["Facebook"]), ["Facebook"])
        XCTAssertEqual(find("fb", in: ["Facebook", "FB ads"]), ["FB ads"], "a guess is not mixed with real matches")
        XCTAssertEqual(find("fb", in: [("Facebook", []), ("x", [Value(.url, "https://fb.com")])]), ["x"])
        XCTAssertEqual(find("cb", in: ["Facebook"]), [], "has to begin with a word")
        XCTAssertEqual(find("fk", in: ["Fine and quite long name of a bank"]), [], "too far apart")
        XCTAssertEqual(find("fb", in: [("x", [Value(.notes, "facebook")])]), [], "names only")
        let many = (1...30).map { "Facebook \($0)" }
        XCTAssertEqual(find("fbk", in: many), Array(many.prefix(ProfileSearch.maximumScatteredResults)))
    }

    // MARK: - Explaining a result

    func testNameRangesMarkWhatMatched() {
        XCTAssertEqual(matchedName("zfb", in: "我的支付宝 2"), ["支付宝"])
        XCTAssertEqual(matchedName("fubao", in: "支付宝"), ["付宝"])
        XCTAssertEqual(matchedName("cafe 3", in: "My Café 3"), ["Café", "3"])
        XCTAssertEqual(matchedName("mq3", in: "TikTok 美区 3"), ["美区 3"])
        XCTAssertEqual(matchedName("fb", in: "Facebook"), ["F", "b"])
        XCTAssertEqual(matchedName("ab bc", in: "abc"), ["abc"], "overlapping matches become one")
        XCTAssertEqual(matchedName("👩‍💻", in: "Dev 👩‍💻 box"), ["👩‍💻"])
    }

    func testOtherFieldsSayWhyAResultMatched() throws {
        let (search, _) = index([("Shop", [Value(.notes, "alice@example.com"), Value(.proxy, "alice exit")])])
        let result = try XCTUnwrap(search.search("shop alice").first)
        XCTAssertEqual(result.nameRanges.count, 1)
        XCTAssertEqual(result.otherMatches.map(\.field), [.notes])
        let match = try XCTUnwrap(result.otherMatches.first)
        XCTAssertEqual(match.ranges.map { String(match.text[$0]) }, ["alice"])
        XCTAssertEqual(try XCTUnwrap(search.search("shop").first).otherMatches, [])
    }

    func testExcerptKeepsTheHitVisibleOnOneLine() throws {
        let notes = String(repeating: "first line\n", count: 20) + "alice\nlast" + String(repeating: " more", count: 20)
        let (search, _) = index([("Shop", [Value(.notes, notes)])])
        let match = try XCTUnwrap(search.search("alice").first?.otherMatches.first)
        let excerpt = match.excerpt(maxLength: 40)
        XCTAssertEqual(excerpt.text.count, 42, excerpt.text)
        XCTAssertTrue(excerpt.text.hasPrefix("…") && excerpt.text.hasSuffix("…"))
        XCTAssertFalse(excerpt.text.contains(where: \.isNewline))
        XCTAssertEqual(excerpt.ranges.map { String(excerpt.text[$0]) }, ["alice"])

        let short = ProfileSearch.Match(field: .url, text: "a.com", ranges: ["a.com".startIndex..<"a.com".endIndex])
        XCTAssertEqual(short.excerpt().text, "a.com")
        XCTAssertEqual(short.excerpt().ranges.map { String("a.com"[$0]) }, ["a.com"])
    }

    func testAddressesMatchWithAndWithoutScheme() {
        let items: [(String, [Value])] = [("a", [Value(.url, "https://seller.example.com/login")]), ("b", [Value(.url, "http://other.example")])]
        XCTAssertEqual(find("https://seller.example.com/login", in: items), ["a"])
        XCTAssertEqual(find("seller.example", in: items), ["a"])
        XCTAssertEqual(find("https", in: items), [], "every address has a scheme")
    }

    // MARK: - Reuse

    func testRebuiltIndexSeesChangesAndKeepsTheRest() {
        let first = ProfileSearch.Item(id: UUID(), values: [Value(.name, "支付宝")])
        let second = ProfileSearch.Item(id: UUID(), values: [Value(.name, "Old")])
        let index = ProfileSearch(items: [first, second])
        let renamed = ProfileSearch.Item(id: second.id, values: [Value(.name, "New")])
        let rebuilt = ProfileSearch(items: [renamed, first], reusing: index)
        XCTAssertEqual(rebuilt.search("").map(\.id), [second.id, first.id])
        XCTAssertEqual(rebuilt.search("new").map(\.id), [second.id])
        XCTAssertEqual(rebuilt.search("old").map(\.id), [])
        XCTAssertEqual(rebuilt.search("zfb").map(\.id), [first.id])
    }
}
