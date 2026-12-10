/// The palette's command rows: what it offers below the scanned controls and
/// menu items — always the pointer locators, plus the dump command once the
/// window scan has landed. Pure data, so the row set and its order can be
/// unit-tested without a palette, an accessibility tree, or the app
/// delegate; `AppDelegate` attaches each row's action (`commandItems`).
enum PaletteCommandRow: Equatable {

    /// Dumps the accessibility tree of the window the palette is over — the
    /// one you are looking at, rather than whichever app Pressto was last
    /// invoked on (the menu bar item's target, often the terminal).
    case dumpAccessibilityElements

    /// Flashes the locator ring around the pointer — the same action as the
    /// show-pointer shortcut (unbound by default), so the pointer can be
    /// found with the keyboard alone.
    case showPointer

    /// Centers the pointer on the focused window of the palette's target
    /// app, then shows the ring around its new position.
    case movePointerToFocusedWindow

    /// What the user reads and types against.
    var label: String {
        switch self {
        case .dumpAccessibilityElements: return "Dump accessibility elements"
        case .showPointer: return "Show pointer"
        case .movePointerToFocusedWindow: return "Move pointer to focused window"
        }
    }

    /// Where the row lives, shown dimmed beside the label and searchable,
    /// like any item's context.
    var context: String {
        switch self {
        case .dumpAccessibilityElements: return "debug"
        case .showPointer, .movePointerToFocusedWindow: return "pointer"
        }
    }

    /// The rows the palette opens with, before the window scan lands: the
    /// pointer locators work over any app — unlike the controls the scan
    /// finds — so they need no scan to land.
    static let pointerRows: [PaletteCommandRow] = [.showPointer, .movePointerToFocusedWindow]

    /// The rows offered once the window scan lands: the dump command, with
    /// the pointer locators right next to it.
    static let rowsAfterScan: [PaletteCommandRow] = [.dumpAccessibilityElements] + pointerRows

}
