import XCTest

/// Tests the palette's command rows — pure data, so what the palette offers
/// (and in what order) can be checked without a palette, an accessibility
/// tree, or the app delegate.
final class PaletteCommandRowTests: XCTestCase {

    func testPointerRowsOpenThePalette() {
        // Offered from the moment the palette opens: they work over any app,
        // so they need no window scan to land.
        XCTAssertEqual(PaletteCommandRow.pointerRows.map(\.label),
                       ["Show pointer", "Move pointer to focused window"])
    }

    func testScanLandsThePointerRowsNextToTheDumpRow() {
        let labels = PaletteCommandRow.rowsAfterScan.map(\.label)

        // The dump row arrives with the scan; the pointer locators sit
        // right next to it.
        XCTAssertEqual(labels.first, "Dump accessibility elements")
        XCTAssertTrue(labels.contains("Show pointer"))
        XCTAssertTrue(labels.contains("Move pointer to focused window"))
        XCTAssertEqual(Array(labels.dropFirst().prefix(2)),
                       ["Show pointer", "Move pointer to focused window"])
    }

    func testRowsCarryTheirSearchContexts() {
        XCTAssertEqual(PaletteCommandRow.dumpAccessibilityElements.context, "debug")
        XCTAssertEqual(PaletteCommandRow.showPointer.context, "pointer")
        XCTAssertEqual(PaletteCommandRow.movePointerToFocusedWindow.context, "pointer")
    }

}
