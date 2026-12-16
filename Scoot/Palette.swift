import AXSwift
import AppKit
import OSLog

/// One searchable, actionable entry of the palette: a control of the focused
/// window, or an item of the frontmost app's menu bar.
///
/// The palette is the system-wide counterpart of the pagecast browser
/// extension: instead of hinting every element with a label (element mode), it
/// lists them by accessible name and lets the user fuzzy-search and press one.
struct PaletteItem {

    enum Kind {
        case element
        case menuItem
        /// A browser tab (Zen, Safari, Chromium all tag them AXTabButton).
        case tab
        /// A macro Scoot runs itself ("Copy page address"), not a control.
        case command
    }

    let kind: Kind

    var group: PaletteGroup {
        switch kind {
        case .command: return .commands
        case .element: return .controls
        case .tab: return .tabs
        case .menuItem: return .menu
        }
    }

    /// What the user reads and types against ("Save", "Back", "Reply all").
    let label: String

    /// Where the item lives ("File › Export", "button"), shown dimmed and also
    /// searchable, so `file exp` finds the menu item.
    let context: String

    /// Accessibility role, used for the glyph.
    let role: String

    /// The control to press; nil for commands.
    let element: UIElement?


    /// The element's frame in Cocoa screen coordinates, when it has one: the
    /// fallback click target for elements that do not support `AXPress`.
    var frame: CGRect?

    /// What a command does; nil for controls and menu items.
    var run: (() -> Void)? = nil

    /// A second line under the label: a tab's address. Searchable.
    var detail: String? = nil

    /// Set when the element is a clickable *wrapper* rather than a control: the
    /// `<div role="button">` and list rows of Electron and web apps, which are
    /// `AXGroup`s that press as a whole. Only the innermost wrapper of a nesting
    /// chain is listed, so a row is not also offered as "the list", "the page".
    var pressableContainer = false

    /// Set when the app reports the control as disabled but the palette keeps
    /// it anyway (see `elementItems`): pressing it goes through a real click.
    var clickInsteadOfPress = false

    /// Preserve the scan-time state: raising Safari can enable the button
    /// before the first click has actually focused its permission prompt.
    var wasDisabledWhenScanned = false

    /// The text the fuzzy matcher scores. The label comes first, so match
    /// indices below `label.count` can be highlighted in the label.
    var searchText: String {
        [label, context, detail].compactMap { $0 }.joined(separator: " ")
    }
}

enum PaletteSource {

    /// Roles worth offering from the window. Cells, rows and static text are
    /// left out: they flood the list without being something one "presses".
    static let elementRoles: Set<String> = [
        Role.button.rawValue,
        Role.link.rawValue,
        Role.checkBox.rawValue,
        Role.radioButton.rawValue,
        Role.popUpButton.rawValue,
        Role.menuButton.rawValue,
        Role.textField.rawValue,
        Role.textArea.rawValue,
        Role.comboBox.rawValue,
        Role.slider.rawValue,
        Role.disclosureTriangle.rawValue,
    ]

    /// Bounds the walk on heavy pages; the palette has to open fast.
    static let maximumElements = 1500
    static let maximumDepth = 64

    /// Roles that press as a whole without being a control: the clickable
    /// `<div>`/row wrappers of Electron and web apps (Beeper's chat rows,
    /// Slack's sidebar items, a page's video tiles). They are offered only when
    /// the app really advertises `AXPress` on them and a name can be found, but
    /// that is the only way a row whose text is a heading ever gets a palette
    /// row: the row itself is an unnamed group, and a heading is no control.
    static let containerRoles: Set<String> = [
        "AXGroup",
        "AXRow",
        "AXListItem",
        "AXOutlineRow",
        "AXCell",
    ]

    /// How many containers the scan may ask for their actions. Each answer is a
    /// round trip to the app, and a page brings hundreds of groups: past this
    /// budget the walk stops probing (controls are unaffected).
    static let maximumContainerProbes = 600

    /// What a window scan produced.
    struct WindowScan {

        /// Rows the palette can offer.
        var items: [PaletteItem]

        /// How many on-screen controls of a palette role had to be dropped for
        /// having no readable name. Element mode still reaches those, because
        /// it targets by position and not by name, so this count is what the
        /// hand-off row ("Label the N unnamed controls") is built from.
        var unnamed = 0
    }

    /// Controls of the focused window that are actually on screen.
    ///
    /// Safe to call off the main thread: the AX API is thread-agnostic, and
    /// this is the slow half (~150 ms on a busy Zen window), so the palette
    /// opens first and fills in when it returns.
    static func windowItems(for runningApp: NSRunningApplication) -> WindowScan {

        guard let app = Application(runningApp) else {
            OSLog.main.error("Palette: cannot open an accessibility application for \(runningApp.bundleIdentifier ?? "<unknown>", privacy: .public)")
            return WindowScan(items: [])
        }

        // Chromium/Electron apps (Teams, Slack, VS Code) keep their tree nearly
        // empty until an assistive client asks for it. VoiceOver's attribute
        // (AXEnhancedUserInterface) is already set by Scoot at launch; this one
        // is the Electron-specific switch.
        try? app.setAttribute("AXManualAccessibility", value: true)

        let started = Date()

        // Started before the scan so the AppleScript round trip overlaps it.
        let tabURLs = runningApp.bundleIdentifier.flatMap { bundleIdentifier in
            BrowserSessions.supports(bundleIdentifier) ? BrowserSessions.beginReadingURLs(for: bundleIdentifier) : nil
        }

        var scan = elementItems(of: app)

        if let tabURLs {
            scan.items = withTabAddresses(scan.items, from: tabURLs())
        }

        OSLog.main.log("Palette: \(scan.items.count) element(s), \(scan.items.filter { $0.kind == .tab }.count) tab(s), \(scan.unnamed) unnamed, page commands: \(scan.items.contains { $0.kind == .command } ? "yes" : "no", privacy: .public) for \(runningApp.bundleIdentifier ?? "<unknown>", privacy: .public) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        return scan
    }

    /// Gives each tab its address, matched by title. Duplicate titles are
    /// consumed in session order, which follows the sidebar order closely
    /// enough for "Sign out" × 2 to land on the right rows most of the time.
    private static func withTabAddresses(_ items: [PaletteItem], from urlsByTitle: [String: [URL]]) -> [PaletteItem] {
        var queues = urlsByTitle
        return items.map { item in
            guard item.kind == .tab, var queue = queues[item.label], !queue.isEmpty else {
                return item
            }
            let url = queue.removeFirst()
            queues[item.label] = queue
            var item = item
            item.detail = displayAddress(url)
            return item
        }
    }

    /// host + path, without scheme, query or fragment — what pagecast shows.
    private static func displayAddress(_ url: URL) -> String {
        guard let host = url.host else {
            return url.absoluteString
        }
        let path = url.path == "/" ? "" : url.path
        return host + path
    }

    /// Every enabled leaf item of the app's menu bar. Changes rarely, so the
    /// caller caches it per process and refreshes it in the background.
    static func menuItems(for runningApp: NSRunningApplication) -> [PaletteItem] {
        guard let app = Application(runningApp) else {
            return []
        }
        return menuBarItems(of: app)
    }

    /// The focused window's frame in Cocoa screen coordinates: where the
    /// palette should appear, regardless of where the mouse is.
    static func focusedWindowFrame(of runningApp: NSRunningApplication) -> CGRect? {
        guard let app = Application(runningApp),
              let window: UIElement = try? app.attribute(.focusedWindow),
              let frame: CGRect = try? window.attribute(.frame) else {
            return nil
        }
        return frame.convertToCocoa()
    }

    // MARK: - Window elements

    private static func elementItems(of app: Application) -> WindowScan {

        // Some apps report no focused window while a sheet is up; fall back to
        // the main window.
        guard let window: UIElement = (try? app.attribute(.focusedWindow)) ?? (try? app.attribute(.mainWindow)),
              let focusedFrame: CGRect = try? window.attribute(.frame) else {
            OSLog.main.log("Palette: no focused or main window")
            return WindowScan(items: [])
        }

        var items = [PaletteItem]()
        var unnamed = 0
        var containerProbes = 0
        var windowFrame = focusedFrame
        var pageURL: URL?

        /// `clip` is the horizontal extent every ancestor allows (raw AX
        /// coordinates); `inTabGroup` is set below an AXTabGroup.
        // Safari reports the buttons of its permission prompts ("Allow
        // meet.google.com to use your camera?") as disabled to accessibility
        // clients, yet a real click works. Inside a sheet or dialog, keep
        // disabled buttons and press them with the mouse.
        var inDialog = false

        /// Raw frames of the calendar events already offered (see
        /// `Accessibility.calendarEvent`): the page can be walked twice.
        var eventFrames = [CGRect]()

        func traverse(_ node: UIElement, depth: Int, clip: ClosedRange<CGFloat>, inTabGroup: Bool) {

            guard depth < maximumDepth, items.count < maximumElements,
                  let children: [UIElement] = try? node.arrayAttribute(.children) else {
                return
            }

            for child in children where child != node {

                // Prune what is not on screen, subtree included — this is what
                // keeps the walk fast (~750 → ~150 ms on a busy Zen window).
                //
                // Horizontally, an element must fall inside every ancestor:
                // Zen keeps the tabs of *all* workspaces in one list and parks
                // the inactive ones sideways, beside the sidebar (some even
                // inside the window, over the page), so the window alone is not
                // a tight enough bound.
                //
                // Vertically, the window is the bound, except inside a tab
                // group: there, below the fold just means "scroll the tab list",
                // and those tabs are as reachable as the visible ones.
                //
                // A node *without* a frame is kept: Firefox's AXWebArea can
                // report none, yet holds the whole page.
                let rawFrame: CGRect? = try? child.attribute(.frame)
                var childClip = clip

                if let rawFrame {
                    guard !rawFrame.isEmpty,
                          rawFrame.maxX > clip.lowerBound, rawFrame.minX < clip.upperBound,
                          inTabGroup || rawFrame.intersects(windowFrame) else {
                        continue
                    }
                    childClip = max(clip.lowerBound, rawFrame.minX)...min(clip.upperBound, rawFrame.maxX)
                }

                // Read the raw string: AXSwift's `Role` enum has no case for
                // roles it does not know (AXWebArea among them), so `role()`
                // returns nil for exactly the node holding the page URL.
                let role: String = (try? child.attribute(.role)) ?? ""

                // The visible page of a browser (Safari, Chromium, Firefox/Zen
                // all expose AXURL on it). Off-screen pages were pruned above,
                // so the first one is the page the user is looking at.
                if pageURL == nil, role == "AXWebArea",
                   let url = try? child.attribute("AXURL") as NSURL? {
                    pageURL = url as URL
                }

                // A calendar event exposes no control, only its text: offer the
                // card its time sits in, opened by a real click.
                if role == Role.staticText.rawValue {
                    let value = ((try? child.attribute(.value) as String?) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if PaletteSearch.isEventTime(value),
                       let event = Accessibility.calendarEvent(forTimeText: child, time: value),
                       event.frame.intersects(windowFrame),
                       !eventFrames.contains(event.frame) {
                        eventFrames.append(event.frame)
                        items.append(PaletteItem(
                            kind: .element,
                            label: event.title,
                            context: event.time,
                            role: Role.group.rawValue,
                            element: event.element,
                            frame: event.frame.convertToCocoa(),
                            clickInsteadOfPress: true
                        ))
                    }
                    continue
                }

                let enabled = (try? child.attribute(.enabled) as Bool?) ?? true

                /// A control the palette would offer, before it knows whether it
                /// has a name: without one there is nothing to type, so it is
                /// left out (element mode, which labels by position, still reaches
                /// it: that is what `unnamed` counts, and what the hand-off row
                /// offers).
                let isControl = elementRoles.contains(role)
                    && (enabled || (inDialog && role == Role.button.rawValue && rawFrame != nil))

                // A clickable wrapper: keep it only if it really presses, and
                // only while the probe budget lasts (see `containerRoles`).
                var isContainer = false
                if !isControl, containerRoles.contains(role), enabled,
                   rawFrame != nil, containerProbes < maximumContainerProbes {
                    containerProbes += 1
                    isContainer = ((try? child.actionsAsStrings()) ?? []).contains(Action.press.rawValue)
                }

                if isControl || isContainer {

                    guard let label = label(of: child, role: role) else {
                        if isControl {
                            unnamed += 1
                        }
                        traverse(child, depth: depth + 1, clip: childClip, inTabGroup: inTabGroup || role == Role.tabGroup.rawValue)
                        continue
                    }

                    let frame = rawFrame.map { $0.convertToCocoa() }
                    let subrole: String? = role == Role.radioButton.rawValue ? (try? child.attribute(.subrole)) : nil
                    let isTab = subrole == "AXTabButton"

                    items.append(PaletteItem(
                        kind: isTab ? .tab : .element,
                        label: label,
                        context: isTab ? "tab" : (isContainer ? "row" : roleName(role)),
                        role: role,
                        element: child,
                        frame: frame,
                        // Dialog buttons take a real click even when enabled:
                        // Safari's permission prompts list AXPress and report
                        // success, but ignore it ("Allow" did nothing once the
                        // prompt's window was key and its buttons enabled).
                        pressableContainer: isContainer,
                        clickInsteadOfPress: !enabled || (inDialog && role == Role.button.rawValue && rawFrame != nil),
                        wasDisabledWhenScanned: !enabled
                    ))
                }

                traverse(child, depth: depth + 1, clip: childClip, inTabGroup: inTabGroup || role == Role.tabGroup.rawValue)
            }
        }

        let windowRole: String = (try? window.attribute(.role)) ?? ""
        let windowSubrole: String = (try? window.attribute(.subrole)) ?? ""
        inDialog = windowRole == "AXSheet" || windowSubrole.hasSuffix("Dialog")

        // The focused page first, when the window's own tree does not list it
        // (see `Accessibility.unlistedSubtrees`): its AXWebArea is then the
        // page the user sees, and its controls come before stale ones.
        for subtree in Accessibility.unlistedSubtrees(of: window, in: app) {
            traverse(subtree, depth: 0, clip: windowFrame.minX...windowFrame.maxX, inTabGroup: false)
        }

        traverse(window, depth: 0, clip: windowFrame.minX...windowFrame.maxX, inTabGroup: false)

        // A sheet (Safari's camera/microphone prompt, a save dialog) can hang
        // off the window as AXSheets rather than become the focused window.
        // Its buttons are what the user wants, so scan it with its own bounds.
        let sheets: [UIElement] = (try? window.arrayAttribute("AXSheets")) ?? []
        for sheet in sheets {
            guard let sheetFrame: CGRect = try? sheet.attribute(.frame) else { continue }
            windowFrame = sheetFrame
            inDialog = true
            traverse(sheet, depth: 0, clip: sheetFrame.minX...sheetFrame.maxX, inTabGroup: false)
        }

        if items.count < 3 {
            let role: String = (try? window.attribute(.role)) ?? "?"
            let subrole: String = (try? window.attribute(.subrole)) ?? "?"
            let children = (try? window.arrayAttribute(.children) as [UIElement]?)??.count ?? -1
            OSLog.main.log("Palette: few elements (\(items.count)); window \(role, privacy: .public)/\(subrole, privacy: .public) \(Int(focusedFrame.width))x\(Int(focusedFrame.height)) @\(Int(focusedFrame.minX)),\(Int(focusedFrame.minY)), \(children) child(ren), \(sheets.count) sheet(s)")
        }

        if let pageURL {
            let title: String = (try? window.attribute(.title)) ?? ""
            items.insert(contentsOf: pageCommands(url: pageURL, title: clean(title)), at: 0)
        }

        return WindowScan(items: deduplicated(innermostContainers(items)), unnamed: unnamed)
    }

    /// Drops a clickable wrapper that holds another clickable wrapper.
    ///
    /// Electron nests them: the window is a pressing group, the message list is
    /// a pressing group, and each row inside is another. Offering all three
    /// would list the whole list under the name of its first row, so only the
    /// deepest of a chain is kept — the row you actually mean.
    private static func innermostContainers(_ items: [PaletteItem]) -> [PaletteItem] {
        let frames = items.compactMap { $0.pressableContainer ? $0.frame : nil }
        guard frames.count > 1 else {
            return items
        }
        return items.filter { item in
            guard item.pressableContainer, let frame = item.frame else {
                return true
            }
            return !frames.contains { other in
                other != frame && frame.contains(other)
            }
        }
    }

    /// The best human-readable name of an element, or nil when it has none.
    ///
    /// A control is rarely named on the control itself: on the web and in
    /// Electron apps the words live in a child, in a sibling of the row, in a
    /// separate label object, or only in the address it points at. So this
    /// walks the accessibility graph outward until something readable turns up:
    ///
    /// 1. the element's own name attributes (never its *value*: a control named
    ///    after its own content, or a slider after "50%", is unfindable);
    /// 2. `AXTitleUIElement`, the label object AppKit links a control to;
    /// 3. the text below it, breadth-first, a few levels deep (for an empty
    ///    composer, that is the placeholder);
    /// 4. the text of the row it sits in (its siblings, when exactly one has text);
    /// 5. for a link, the words of its address (`/programme/the-office`).
    ///
    /// Returns nil only when all of that is empty — an icon button with no text
    /// anywhere near it, which a text palette has nothing to offer for anyway
    /// (see `WindowScan.unnamed`). Internal so the accessibility dump can show,
    /// per element, what the palette would call it.
    static func label(of element: UIElement, role: String) -> String? {

        let own = [
            element.string(.title),
            element.string(.description),
            element.string(.help),
            element.string("AXPlaceholderValue"),
        ]

        if let text = own.lazy.compactMap({ $0 }).map(clean).first(where: { !$0.isEmpty }) {
            return text
        }

        // Native controls (a search field, a stepper) keep their label in a
        // separate object: no text child, no title of their own.
        if let titleElement: UIElement = try? element.attribute("AXTitleUIElement"),
           titleElement != element,
           let text = text(of: titleElement) ?? descendantText(of: titleElement) {
            return text
        }

        // A composer or a search field reports no name of its own: the words in
        // it are its label ("Message Luca Barbato on Signal"), exposed as a
        // static text below the editable area. Read only while the field is
        // empty: once the user types, that text is the content, and a row that
        // renames itself with every keystroke is worse than no row.
        if [Role.textField.rawValue, Role.textArea.rawValue, Role.comboBox.rawValue].contains(role) {
            guard (element.string(.value) ?? "").isEmpty else {
                return nil
            }
            return descendantText(of: element)
        }

        // Only things that carry words somewhere below them are worth the walk.
        guard role == Role.link.rawValue || role == Role.button.rawValue || role == Role.menuButton.rawValue
            || containerRoles.contains(role) else {
            return nil
        }

        if let text = descendantText(of: element) {
            return text
        }

        if let text = rowText(around: element) {
            return text
        }

        // Last resort for a link: its address, which on streaming sites names
        // the programme ("/programme/the-office" → "the office").
        if role == Role.link.rawValue, let url = element.url("AXURL"), let slug = PaletteSearch.slugLabel(url) {
            return slug
        }

        return nil
    }

    /// The first text an element carries itself: its value, title or description.
    private static func text(of element: UIElement) -> String? {
        [element.string(.value), element.string(.title), element.string(.description)]
            .compactMap { $0 }
            .map(clean)
            .first { !$0.isEmpty }
    }

    /// The first text found breadth-first under `element`, a few levels deep.
    ///
    /// Bounded on purpose: on a page, a link can contain half the document, and
    /// the palette has to open fast.
    private static func descendantText(of element: UIElement) -> String? {
        var level: [UIElement] = [element]
        var visited = 0
        for _ in 0..<4 {
            var next = [UIElement]()
            for node in level {
                let children: [UIElement] = (try? node.arrayAttribute(.children)) ?? []
                for child in children.prefix(8) where child != node {
                    visited += 1
                    if let text = text(of: child) {
                        return text
                    }
                    next.append(child)
                }
                if visited > 40 { return nil }
            }
            level = next
        }
        return nil
    }

    /// The text of the row an unnamed control sits in.
    ///
    /// Electron lists (Beeper's message rows, Slack's sidebar) draw the clickable
    /// layer beside the text instead of around it, so the name is a *sibling*,
    /// not a descendant. Walk up a few containers and use the first one that
    /// holds exactly one distinct text outside the control's own subtree; two or
    /// more texts mean the row cannot name this control unambiguously.
    private static func rowText(around element: UIElement) -> String? {
        var node = element
        for _ in 0..<3 {
            guard let parent: UIElement = try? node.attribute(.parent),
                  parent != node,
                  let children: [UIElement] = try? parent.arrayAttribute(.children) else {
                return nil
            }
            var texts = Set<String>()
            for child in children where child != node {
                if let text = text(of: child) ?? descendantText(of: child) {
                    texts.insert(text)
                }
            }
            if texts.count == 1 {
                return texts.first
            }
            if texts.count > 1 {
                return nil
            }
            node = parent
        }
        return nil
    }

    /// Pages often repeat the same link (logo + nav + footer); keep the first.
    private static func deduplicated(_ items: [PaletteItem]) -> [PaletteItem] {
        var seen = Set<String>()
        return items.filter { $0.kind == .tab || seen.insert("\($0.role)|\($0.label)").inserted }
    }

    // MARK: - Page commands

    /// Macros offered whenever the focused window shows a web page.
    private static func pageCommands(url: URL, title: String) -> [PaletteItem] {

        let address = url.absoluteString
        let name = title.isEmpty ? (url.host ?? address) : title

        func command(_ label: String, _ run: @escaping () -> Void) -> PaletteItem {
            PaletteItem(kind: .command, label: label, context: "page", role: "", element: nil, frame: nil, run: run)
        }

        return [
            command("Copy page address") { copy(address) },
            command("Copy page link as Markdown") { copy("[\(name)](\(address))") },
            command("Copy page title") { copy(name) },
        ]
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Menu bar

    private static func menuBarItems(of app: Application) -> [PaletteItem] {

        guard let menuBar: UIElement = try? app.attribute(.menuBar),
              let topLevel: [UIElement] = try? menuBar.arrayAttribute(.children) else {
            return []
        }

        var items = [PaletteItem]()

        // Skip the Apple menu: it is the same in every app.
        for menu in topLevel.dropFirst() {
            let title: String = (try? menu.attribute(.title)) ?? ""
            collectMenuItems(in: menu, path: [title], into: &items)
        }

        // The Window menu lists every open window of the app (Zen's other
        // profiles among them). The palette is about the focused window, so
        // drop the entries that just switch to another window.
        let windowTitles = Set(((try? app.windows()) ?? []).compactMap { window -> String? in
            let title = clean((try? window.attribute(.title)) ?? "")
            return title.isEmpty ? nil : title
        })

        return items.filter { !windowTitles.contains($0.label) }
    }

    private static func collectMenuItems(in node: UIElement, path: [String], into items: inout [PaletteItem]) {

        guard path.count < 6,
              let children: [UIElement] = try? node.arrayAttribute(.children) else {
            return
        }

        for child in children {

            let role: String = (try? child.attribute(.role)) ?? ""

            if role == Role.menu.rawValue {
                collectMenuItems(in: child, path: path, into: &items)
                continue
            }

            guard role == Role.menuItem.rawValue else {
                continue
            }

            let title = clean((try? child.attribute(.title)) ?? "")

            guard !title.isEmpty else {
                continue // separator
            }

            let submenu: [UIElement] = (try? child.arrayAttribute(.children)) ?? []

            if submenu.isEmpty {
                guard (try? child.attribute(.enabled) as Bool?) ?? true else {
                    continue
                }
                items.append(PaletteItem(
                    kind: .menuItem,
                    label: title,
                    context: path.joined(separator: " › "),
                    role: role,
                    element: child,
                    frame: nil
                ))
            } else {
                collectMenuItems(in: child, path: path + [title], into: &items)
            }
        }
    }

    /// Resolve a dialog button under the pointer in the target app, ignoring
    /// Pressto's overlay. Walk parents because hit testing can return its label.
    static func dialogButton(at point: CGPoint, for runningApp: NSRunningApplication) -> PaletteItem? {
        guard let app = Application(runningApp) else { return nil }
        let location = point.convertToCG()
        guard let hit = try? app.elementAtPosition(Float(location.x), Float(location.y)) else { return nil }
        var node: UIElement? = hit
        var button: UIElement?
        var inDialog = false
        for _ in 0..<32 {
            guard let current = node else { break }
            let role: String = (try? current.attribute(.role)) ?? ""
            let subrole: String = (try? current.attribute(.subrole)) ?? ""
            if button == nil, role == Role.button.rawValue { button = current }
            if role == "AXSheet" || subrole.hasSuffix("Dialog") { inDialog = true }
            let parent: UIElement? = try? current.attribute(.parent)
            if parent == current { break }
            node = parent
        }
        guard inDialog, let button,
              let frame: CGRect = try? button.attribute(.frame),
              frame.contains(location) else { return nil }
        return PaletteItem(
            kind: .element,
            label: label(of: button, role: Role.button.rawValue) ?? "",
            context: "button",
            role: Role.button.rawValue,
            element: button,
            frame: frame.convertToCocoa(),
            clickInsteadOfPress: true,
            wasDisabledWhenScanned: (try? button.attribute(.enabled) as Bool?) == false
        )
    }

    // MARK: - Acting

    /// Presses the item: `AXPress` when supported, focus for text inputs, and a
    /// synthesized click at the element's center as a last resort.
    @discardableResult
    @MainActor static func perform(_ item: PaletteItem) async -> Bool {

        if let run = item.run {
            run()
            return true
        }

        OSLog.main.log("Palette: perform \(item.role, privacy: .public) click=\(item.clickInsteadOfPress, privacy: .public) frame=\(item.frame.map { "\($0)" } ?? "nil", privacy: .public)")
        guard let element = item.element else {
            return false
        }

        let actions = item.clickInsteadOfPress ? [] : (try? element.actionsAsStrings()) ?? []

        if actions.contains(Action.press.rawValue) {
            do {
                try element.performAction(.press)
                return true
            } catch {
                OSLog.main.error("Palette: AXPress failed on \(item.label, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .public)")
            }
        }

        if [Role.textField.rawValue, Role.textArea.rawValue, Role.comboBox.rawValue].contains(item.role),
           (try? element.setAttribute(.focused, value: true)) != nil {
            return true
        }

        if let frame = item.frame {
            // A sheet's (disabled-to-AX) button only takes the click once its
            // window is frontmost, raised and has seen the pointer arrive:
            // Safari's camera/microphone prompt ignored a click posted 20 ms
            // after activation, but takes one with the window raised and a
            // pause after the move.
            let needsFocusClick = item.wasDisabledWhenScanned
                || (try? element.attribute(.enabled) as Bool?) == false
            if item.clickInsteadOfPress {
                if let pid = try? element.pid() {
                    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                }
                if let window: UIElement = try? element.attribute(.window) {
                    try? window.performAction(.raise)
                    try? window.setAttribute(.main, value: true)
                    try? window.setAttribute(.focused, value: true)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            let mouse = Mouse()
            let target = CGPoint(x: frame.midX, y: frame.midY)
            mouse.move(to: target)
            try? await Task.sleep(nanoseconds: item.clickInsteadOfPress ? 250_000_000 : 20_000_000)
            if item.clickInsteadOfPress {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
                OSLog.main.log("Palette: clicking \(item.role, privacy: .public) at \(Int(frame.midX), privacy: .public),\(Int(frame.midY), privacy: .public) (Cocoa); frontmost \(front, privacy: .public)")
                // On a disabled button the first click can be spent on focusing
                // the window; click again while it is still there. An enabled
                // one gets a single click, so a button that stays on screen
                // (a disclosure, "Show Details") is not toggled twice.
                for attempt in 1...(needsFocusClick ? 2 : 1) {
                    guard mouse.click(button: .left, at: target, holdMicroseconds: 60_000) else {
                        return false
                    }
                    // Yield so Pressto can finish releasing key focus and
                    // Safari can process the first click as activation.
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    let gone = (try? element.attribute(.role) as String?) == nil
                    OSLog.main.log("Palette: click \(attempt, privacy: .public): button \(gone ? "gone" : "still there", privacy: .public)")
                    if gone { break }
                }
            } else {
                return mouse.click(button: .left, at: target)
            }
            return true
        }

        return false
    }

    // MARK: - Helpers

    private static func clean(_ text: String) -> String {
        text
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func roleName(_ role: String) -> String {
        switch role {
        case Role.link.rawValue: return "link"
        case Role.button.rawValue: return "button"
        case Role.checkBox.rawValue: return "checkbox"
        case Role.radioButton.rawValue: return "option"
        case Role.popUpButton.rawValue, Role.menuButton.rawValue: return "menu"
        case Role.textField.rawValue, Role.textArea.rawValue, Role.comboBox.rawValue: return "field"
        case Role.slider.rawValue: return "slider"
        case Role.disclosureTriangle.rawValue: return "disclosure"
        default: return role.replacingOccurrences(of: "AX", with: "").lowercased()
        }
    }
}
