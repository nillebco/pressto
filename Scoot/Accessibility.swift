import AXSwift
import AppKit
import OSLog

struct Accessibility {

    struct Element: Positionable, Equatable {
        let role: Role

        let subrole: Subrole?

        let title: String?

        let description: String?

        let valueDescription: String?

        /// True, if the element responds to user.
        let enabled: Bool

        /// The screen that the element is located on.
        let screen: NSScreen

        /// The element's frame, in Cocoa/AppKit screen (*not* window) coordinates.
        let frame: CGRect

        /// The element's frame, in Cocoa/AppKit screen coordinates.
        var screenRect: CGRect {
            frame
        }

        /// The element's frame, in Cocoa/AppKit window coordinates.
        var windowRect: CGRect {
            CGRect(x: frame.origin.x - screen.visibleFrame.origin.x,
                   y: frame.origin.y - screen.visibleFrame.origin.y,
                   width: frame.width,
                   height: frame.height)
        }

        /// The element's width.
        var width: CGFloat {
            frame.width
        }

        /// The element's height.
        var height: CGFloat {
            frame.height
        }

    }

    static func checkIfProcessIsTrusted(withPrompt showPrompt: Bool = false) -> Bool {
        UIElement.isProcessTrusted(withPrompt: showPrompt)
    }

    /// Applications whose `AXEnhancedUserInterface` attribute Scoot switched on.
    ///
    /// Upstream cleared the attribute on *every* running app at quit, including
    /// apps that had it enabled before Scoot started (there was a FIXME about
    /// this). We only undo what we set, and only while the PID still belongs to
    /// the same app.
    @MainActor private static var enhancedUserInterfaceEnabledByScoot = [pid_t: String]()

    @discardableResult
    @MainActor static func enableEnhancedUserInterfaceIfNecessary(for runningApp: NSRunningApplication) -> Bool {

        guard let app = Application(runningApp) else {
            return false
        }

        let enhancedUserInterfaceAlreadyEnabled = (try? app.attribute(.enhancedUserInterface) ?? false) ?? false

        if !enhancedUserInterfaceAlreadyEnabled {

            OSLog.main.log("Enabling AXEnhancedUserInterface for \(String(describing: runningApp.localizedName ?? "<unknown>"), privacy: .private(mask: .hash))")

            try? app.setAttribute(.enhancedUserInterface, value: true)

            enhancedUserInterfaceEnabledByScoot[runningApp.processIdentifier] = runningApp.bundleIdentifier ?? ""
        }

        return enhancedUserInterfaceAlreadyEnabled
    }

    @MainActor static func disableEnhancedUserInterface(for runningApp: NSRunningApplication) {

        let pid = runningApp.processIdentifier

        guard enhancedUserInterfaceEnabledByScoot[pid] == (runningApp.bundleIdentifier ?? "") else {
            return
        }

        enhancedUserInterfaceEnabledByScoot[pid] = nil

        guard let app = Application(runningApp) else {
            return
        }

        OSLog.main.log("Disabling AXEnhancedUserInterface for \(String(describing: runningApp.localizedName ?? "<unknown>"), privacy: .private(mask: .hash))")

        try? app.setAttribute(.enhancedUserInterface, value: false)
    }

    // Some apps are not accessible unless an assistive client (such as
    // VoiceOver) is enabled. (VoiceOver sets the `AXEnhancedUserInterface`
    // attribute on the main application window.)
    //
    // In order to ensure that Scoot can see what a screenreader sees,
    // Scoot adds this attribute to all running apps.
    //
    // Note that in earlier releases, Scoot added the `AXEnhancedUserInterface`
    // attribute (when necessary) immediately before traversing the element
    // tree; however, this solution was not ideal because apps may take some
    // time to enable their accessibility APIs, resulting in Scoot seeing an
    // incomplete picture of all available elements.
    //
    // For additional notes and discussion, see: https://github.com/mjrusso/scoot/issues/11
    @MainActor static func enableEnhancedUserInterfaceForAllApps() {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }.forEach { app in
            Accessibility.enableEnhancedUserInterfaceIfNecessary(for: app)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }

            MainActor.assumeIsolated {
                _ = Accessibility.enableEnhancedUserInterfaceIfNecessary(for: app)
            }
        }
    }

    @MainActor static func disableEnhancedUserInterfaceForAllApps() {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }.forEach { app in
            Accessibility.disableEnhancedUserInterface(for: app)
        }
    }

    static func getAccessibleElementsForFocusedWindow(of runningApp: NSRunningApplication) -> [Element] {
        var elements = [Element]()

        let bundleIdentifier = runningApp.bundleIdentifier ?? "<unknown>"

        guard let app = Application(runningApp) else {
            OSLog.main.error("Cannot open an accessibility application for \(bundleIdentifier, privacy: .public) — is Pressto trusted for Accessibility?")
            return elements
        }

        guard let focusedWindow: UIElement = try? app.attribute(.focusedWindow) else {
            OSLog.main.error("\(bundleIdentifier, privacy: .public) exposes no focused window (untrusted, no window, or the app is not responding).")
            return elements
        }

        guard let focusedWindowFrame: CGRect = try? focusedWindow.attribute(.frame) else {
            OSLog.main.error("The focused window of \(bundleIdentifier, privacy: .public) reports no frame.")
            return elements
        }

        /// Raw frames of the calendar events already labelled: an event has
        /// two time-like texts at most, and the page can be walked twice
        /// (see `unlistedSubtrees`).
        var eventFrames = [CGRect]()

        func traverse(node: UIElement) {

            guard let children: [UIElement] = try? node.arrayAttribute(.children) else {
                return
            }

            for child in children {

                // Bail, if the parent and child are (somehow?) the same node.
                //
                // See: https://github.com/mjrusso/scoot/issues/13
                guard child != node else {
                    continue
                }

                // A node without a frame can still have children worth
                // visiting: Firefox/Zen exposes the page as an AXWebArea that
                // reports no frame of its own, and Chromium does the same for
                // some containers. Skipping the subtree of such a node is what
                // makes element mode see browser chrome only.
                if let frame: CGRect = try? child.attribute(.frame) {

                    // Ignore any elements that don't intersect with the window
                    // bounds, along with their subtrees.
                    guard focusedWindowFrame.intersects(frame) else {
                        continue
                    }

                    let convertedFrame = frame.convertToCocoa()

                    // A control straddling two displays is kept and assigned to
                    // the first one it overlaps.
                    let screen = NSScreen.screens.first(where: {
                        $0.frame.intersects(convertedFrame)
                    })

                    let role: Role? = try? child.role()

                    if let role = role, let screen = screen {

                        switch role {
                        case .cell, .button, .radioButton, .link, .checkBox, .slider, .popUpButton, .menuButton, .incrementor, .handle:
                            elements.append(Element(
                                role: role,
                                subrole: try? child.subrole(),
                                title: try? child.attribute(.title),
                                description: try? child.attribute(.description),
                                valueDescription: try? child.attribute(.valueDescription),
                                enabled: (try? child.attribute(.enabled)) ?? false,
                                screen: screen,
                                frame: convertedFrame
                            ))
                        case .staticText:
                            // A calendar event exposes no control: label the
                            // card its time text sits in (see `calendarEvent`).
                            let value = ((try? child.attribute(.value) as String?) ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            guard PaletteSearch.isEventTime(value),
                                  let event = calendarEvent(forTimeText: child, time: value),
                                  focusedWindowFrame.intersects(event.frame),
                                  !eventFrames.contains(event.frame) else {
                                break
                            }
                            eventFrames.append(event.frame)
                            let eventFrame = event.frame.convertToCocoa()
                            elements.append(Element(
                                role: .group,
                                subrole: nil,
                                title: event.title,
                                description: event.time,
                                valueDescription: nil,
                                enabled: true,
                                screen: NSScreen.screens.first(where: { $0.frame.intersects(eventFrame) }) ?? screen,
                                frame: eventFrame
                            ))
                        default:
                            break
                        }
                    }
                }

                traverse(node: child)
            }

        }

        traverse(node: focusedWindow)

        for subtree in unlistedSubtrees(of: focusedWindow, in: app) {
            traverse(node: subtree)
        }

        #if DEBUG
        // Sample of what was collected, with frames: enough to tell browser
        // chrome from page content, and to spot coordinate-space mistakes.
        // Logged at default level (not .debug) because OSLog does not persist
        // debug-level messages, and those are the ones worth having afterwards.
        let sample = elements.prefix(4).map {
            "\($0.role) \"\(($0.title ?? $0.description ?? "").prefix(24))\" @\(Int($0.frame.origin.x)),\(Int($0.frame.origin.y))"
        }.joined(separator: " | ")
        let histogram = Dictionary(grouping: elements, by: { "\($0.role)" })
            .mapValues(\.count)
            .sorted { $0.value > $1.value }
            .prefix(6)
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        OSLog.main.log("Found \(elements.count) accessibility elements in \(bundleIdentifier, privacy: .public). Window: \(Self.format(focusedWindowFrame), privacy: .public). Roles: \(histogram, privacy: .public). Sample: \(sample, privacy: .public)")
        #else
        OSLog.main.log("Found \(elements.count) accessibility elements in \(bundleIdentifier, privacy: .public)")
        #endif

        return elements
    }

    /// Subtrees of `window` that a top-down walk cannot reach.
    ///
    /// Gecko (Zen, Firefox) sometimes leaves a container's `AXChildren` empty
    /// after the page below it was swapped — seen with a Zen Glance preview over
    /// a tab: the PR page held the focus, its ancestors all led up to the
    /// window, yet the group above the tab panel listed no children. The focused
    /// element still names its parents, so walk up from it and return the
    /// topmost node its parent does not list. Empty when nothing is missing.
    static func unlistedSubtrees(of window: UIElement, in app: Application) -> [UIElement] {

        guard var node: UIElement = try? app.attribute(.focusedUIElement) else {
            return []
        }

        var unlisted: UIElement?

        for _ in 0..<64 {
            guard node != window else {
                return unlisted.map { [$0] } ?? []
            }
            guard let parent: UIElement = try? node.attribute(.parent), parent != node else {
                return []
            }
            let children: [UIElement] = (try? parent.arrayAttribute(.children)) ?? []
            if !children.contains(node) {
                unlisted = node
            }
            node = parent
        }

        // Never reached the window: the focus is elsewhere (a sheet, another window).
        return []
    }

    // MARK: - Calendar events

    /// An event of a web calendar, drawn as text in a group that exposes no
    /// action: Notion Calendar's cards are an `AXGroup` holding a title and a
    /// time ("Aikido", "8 – 10 PM") and nothing that presses. A real click on
    /// the card opens it.
    struct CalendarEvent {
        let element: UIElement
        let title: String
        let time: String
        /// Raw accessibility (top-left origin) coordinates.
        let frame: CGRect
    }

    /// The static texts below `node`, breadth-first, at most `depth` levels
    /// down; nil once there are more than `limit` (a column, a whole page).
    private static func texts(below node: UIElement, depth: Int, limit: Int) -> [String]? {
        var texts = [String]()
        var level: [UIElement] = [node]
        for _ in 0..<depth {
            var next = [UIElement]()
            for element in level {
                for child in (try? element.arrayAttribute(.children) as [UIElement]?) ?? [] {
                    let role: String = (try? child.attribute(.role)) ?? ""
                    if role == Role.staticText.rawValue {
                        let value = ((try? child.attribute(.value) as String?) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            texts.append(value)
                            if texts.count > limit {
                                return nil
                            }
                        }
                    } else {
                        next.append(child)
                    }
                }
            }
            level = next
        }
        return texts
    }

    /// The calendar event a time text belongs to: the outermost of its three
    /// nearest ancestors whose text is still just that event's (a title and
    /// the time, at most a couple of extra lines), and big enough to click.
    /// Days scrolled out of view keep their events as 0–1 pt slivers; those
    /// are dropped by the size check.
    static func calendarEvent(forTimeText text: UIElement, time: String) -> CalendarEvent? {
        var best: CalendarEvent?
        var node = text
        for _ in 0..<4 {
            guard let parent: UIElement = try? node.attribute(.parent), parent != node else {
                break
            }
            node = parent
            guard let texts = texts(below: node, depth: 3, limit: 4), texts.contains(time),
                  let title = texts.first(where: { !PaletteSearch.isEventTime($0) && $0.rangeOfCharacter(from: .letters) != nil }) else {
                if best != nil {
                    break
                }
                continue
            }
            guard let frame: CGRect = try? node.attribute(.frame), frame.width >= 20, frame.height >= 10 else {
                continue
            }
            best = CalendarEvent(element: node, title: title, time: time, frame: frame)
        }
        return best
    }

    // MARK: - Diagnostics

    /// Dumps every reachable element of the focused window, with the fields a
    /// searchable palette could match against.
    ///
    /// This exists to answer one question before any palette UI is written:
    /// *which text does the accessibility tree actually expose per app?* Rows
    /// are tab-separated and prefixed with comments, so the output can be
    /// grepped, `awk`-ed and diffed between runs.
    static func elementDumpDescription(of runningApp: NSRunningApplication) -> String {

        var lines = [String]()

        lines.append("# app\t\(runningApp.localizedName ?? "<unknown>")")
        lines.append("# bundle\t\(runningApp.bundleIdentifier ?? "<unknown>")")
        lines.append("# pid\t\(runningApp.processIdentifier)")
        lines.append("# date\t\(ISO8601DateFormatter().string(from: Date()))")

        guard let app = Application(runningApp) else {
            lines.append("# error\tcannot create an accessibility application for this process")
            return lines.joined(separator: "\n")
        }

        guard let focusedWindow: UIElement = try? app.attribute(.focusedWindow) else {
            lines.append("# error\tno focused window (not trusted, no window, or app not running)")
            return lines.joined(separator: "\n")
        }

        let windowTitle: String = (try? focusedWindow.attribute(.title)) ?? ""
        let windowFrame: CGRect = (try? focusedWindow.attribute(.frame)) ?? .zero

        lines.append("# window\t\(windowTitle)\t\(format(windowFrame.convertToCocoa()))")
        lines.append(["# depth", "role", "subrole", "title", "description", "valueDescription", "identifier", "value", "enabled", "frame", "paletteLabel", "url", "actions"].joined(separator: "\t"))

        var rows = [String]()
        var totalsByRole = [String: Int]()
        var elementsWithoutText = 0
        /// Controls the palette would refuse for having no name, although a
        /// text palette is exactly what this dump is meant to explain.
        var unnamedButSearchable = 0

        func traverse(node: UIElement, depth: Int = 0) {

            guard let children: [UIElement] = try? node.arrayAttribute(.children) else {
                return
            }

            for child in children {

                guard child != node else {
                    continue
                }

                let role = (try? child.role())?.rawValue ?? ""
                let title: String = (try? child.attribute(.title)) ?? ""
                let description: String = (try? child.attribute(.description)) ?? ""
                let valueDescription: String = (try? child.attribute(.valueDescription)) ?? ""
                let identifier: String = (try? child.attribute(.identifier)) ?? ""
                // Read as Any: AXSwift force-casts, and `AXValue` is a number or a
                // range on many web elements (Zen crashed here).
                let value: String = ((try? child.attribute(.value) as Any?) ?? nil).map { "\($0)" } ?? ""
                let enabled: Bool = (try? child.attribute(.enabled)) ?? false
                let frame: CGRect = (try? child.attribute(.frame)) ?? .zero

                totalsByRole[role, default: 0] += 1

                if title.isEmpty && description.isEmpty && valueDescription.isEmpty && identifier.isEmpty && value.isEmpty {
                    elementsWithoutText += 1
                }

                // What the palette would call this element, or "(dropped)" when
                // it would leave it out. This is the column that answers "⇧⌘J
                // labels it, why has the palette nothing for it?".
                let url = child.url("AXURL")?.absoluteString ?? ""
                let actions = ((try? child.actionsAsStrings()) ?? []).joined(separator: ",")

                var paletteLabel = ""
                if PaletteSource.elementRoles.contains(role) {
                    if let label = PaletteSource.label(of: child, role: role) {
                        paletteLabel = label
                    } else {
                        paletteLabel = "(dropped: no name)"
                        unnamedButSearchable += 1
                    }
                } else if PaletteSource.containerRoles.contains(role), actions.contains("AXPress") {
                    // A clickable wrapper: the palette offers it as a row when it
                    // can be named, so show how it would be called.
                    if let label = PaletteSource.label(of: child, role: role) {
                        paletteLabel = "container: " + label
                    } else {
                        paletteLabel = "(container: no name)"
                        unnamedButSearchable += 1
                    }
                }

                rows.append([
                    String(depth),
                    role.isEmpty ? child.string(.role) ?? "" : role,
                    (try? child.subrole())?.rawValue ?? "",
                    title,
                    description,
                    valueDescription,
                    identifier,
                    value,
                    enabled ? "yes" : "no",
                    format(frame.convertToCocoa()),
                    paletteLabel,
                    url,
                    actions,
                ].map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
                 .joined(separator: "\t"))

                traverse(node: child, depth: depth + 1)
            }

        }

        traverse(node: focusedWindow)

        for subtree in unlistedSubtrees(of: focusedWindow, in: app) {
            rows.append("# unlisted subtree (reached through the focused element's parents)")
            traverse(node: subtree)
        }

        lines.append(contentsOf: rows)

        lines.append("# total\t\(rows.count)")
        lines.append("# without-any-text\t\(elementsWithoutText)")
        lines.append("# palette-dropped\t\(unnamedButSearchable)")

        for (role, count) in totalsByRole.sorted(by: { $0.value > $1.value }) {
            lines.append("# count\t\(role.isEmpty ? "<none>" : role)\t\(count)")
        }

        return lines.joined(separator: "\n")
    }

    private static func format(_ rect: CGRect) -> String {
        String(
            format: "%.0f,%.0f %.0fx%.0f",
            rect.origin.x,
            rect.origin.y,
            rect.width,
            rect.height
        )
    }

}

extension UIElement {

    /// An attribute read without AXSwift's force-cast: web elements answer with
    /// numbers, ranges and lists where a string is expected, and a force-cast
    /// crashes the app (it did, on Zen).
    func anyAttribute(_ name: String) -> Any? {
        let value: Any?? = try? attribute(name)
        return value ?? nil
    }

    func string(_ attribute: Attribute) -> String? {
        string(attribute.rawValue)
    }

    func string(_ name: String) -> String? {
        anyAttribute(name) as? String
    }

    func url(_ name: String) -> URL? {
        anyAttribute(name) as? URL
    }
}
