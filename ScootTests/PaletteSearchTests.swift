import XCTest

class PaletteSearchTests: XCTestCase {

    private struct Item: Equatable {
        let label: String
        let group: PaletteGroup
    }

    private func filter(_ items: [Item], _ query: String) -> [PaletteSearch.Section<Item>] {
        PaletteSearch.filter(items, query: query, group: \.group, text: \.label)
    }

    private let sample = [
        Item(label: "Copy page address", group: .commands),
        Item(label: "Back", group: .controls),
        Item(label: "Reload", group: .controls),
        Item(label: "Azure DevOps pull requests", group: .tabs),
        Item(label: "Inbox", group: .tabs),
        Item(label: "Copy", group: .menu),
    ]

    // MARK: - Parsing

    func testSymbolScopes() {
        XCTAssertEqual(PaletteSearch.parse("@ azure").scope, .tabs)
        XCTAssertEqual(PaletteSearch.parse("@ azure").text, "azure")
        XCTAssertEqual(PaletteSearch.parse(">copy").scope, .commands)
        XCTAssertEqual(PaletteSearch.parse("#").scope, .controls)
        XCTAssertEqual(PaletteSearch.parse("  / export").scope, .menu)
    }

    func testWordScopes() {
        XCTAssertEqual(PaletteSearch.parse("tab: azure pull").scope, .tabs)
        XCTAssertEqual(PaletteSearch.parse("tab: azure pull").text, "azure pull")
        XCTAssertEqual(PaletteSearch.parse("Menu:export").scope, .menu)
    }

    func testUnknownWordBeforeColonIsSearchText() {
        let parsed = PaletteSearch.parse("http://example")
        XCTAssertNil(parsed.scope)
        XCTAssertEqual(parsed.text, "http://example")
    }

    // MARK: - Empty query

    func testEmptyQueryGroupsInDisplayOrderWithHeaders() {
        let sections = filter(sample, "")
        XCTAssertEqual(sections.map(\.group), [.commands, .controls, .tabs, .menu])
        XCTAssertEqual(sections[1].rows.map(\.item.label), ["Back", "Reload"])
    }

    func testEmptyQueryCapsEachGroup() {
        let many = (0..<50).map { Item(label: "Control \($0)", group: .controls) }
        let sections = filter(many, "")
        XCTAssertEqual(sections.first?.rows.count, PaletteGroup.controls.emptyQueryLimit)
    }

    func testScopeAloneListsTheWholeGroup() {
        let many = (0..<50).map { Item(label: "Control \($0)", group: .controls) }
        let sections = filter(many, "#")
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.rows.count, 50)
    }

    // MARK: - Ranked

    func testTypedQueryIsOneHeaderlessRankedSection() {
        let sections = filter(sample, "copy")
        XCTAssertEqual(sections.count, 1)
        XCTAssertNil(sections.first?.group)
        XCTAssertEqual(Set(sections.first?.rows.map(\.item.label) ?? []), ["Copy page address", "Copy"])
    }

    func testScopeRestrictsRankedResults() {
        let rows = filter(sample, "@ in").first?.rows.map(\.item.label)
        XCTAssertEqual(rows, ["Inbox"])
    }

    func testCommandBiasBeatsMenuItemOnEqualMatch() {
        let items = [
            Item(label: "Export", group: .menu),
            Item(label: "Export", group: .commands),
        ]
        XCTAssertEqual(filter(items, "exp").first?.rows.first?.item.group, .commands)
    }

    // MARK: - Labels from addresses

    private func slug(_ string: String) -> String? {
        PaletteSearch.slugLabel(URL(string: string)!)
    }

    func testLinkAddressNamesTheProgramme() {
        XCTAssertEqual(slug("https://www.canalplus.com/programme/the-office"), "the office")
        XCTAssertEqual(slug("https://example.com/dashboard/derniers-articles"), "derniers articles")
    }

    func testIdentifierSegmentsAreNotNames() {
        // Hex blobs, mixed letter/digit ids and the root path are not words.
        XCTAssertNil(slug("https://example.com/9f8e7d6c5b4a"))
        XCTAssertNil(slug("https://example.com/watch/abc123xyz"))
        // A single short segment is a route ("/watch"), not a name.
        XCTAssertNil(slug("https://example.com/watch"))
        // A long one still names the page.
        XCTAssertEqual(slug("https://example.com/premium"), "premium")
        XCTAssertNil(slug("https://example.com/"))
    }

    func testEventTimeRecognisesCalendarTimes() {
        for time in ["11:45 AM", "8 – 10 PM", "9:30 – 10:30 AM", "12 AM – 2 PM", "7 AM", "14:00 – 15:30", "5:40 – 6:10 PM"] {
            XCTAssertTrue(PaletteSearch.isEventTime(time), time)
        }
        // Hour ruler labels, day numbers and the split "now" marker are not.
        for text in ["7", "PM", "16", "2:", "07", "Aikido", "décembre", "Toute la journée"] {
            XCTAssertFalse(PaletteSearch.isEventTime(text), text)
        }
    }
}
