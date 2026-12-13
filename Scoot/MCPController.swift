import AXSwift
import AppKit
import OSLog

/// The app half of Pressto's MCP server: owns the socket (only while the
/// Settings toggle is on) and runs each tool against the accessibility tree,
/// reusing the palette's walk, its naming and its press/click path.
@MainActor
final class MCPController {

    static let shared = MCPController()

    /// What a snapshot id points at.
    struct Target {
        let item: PaletteItem
        let info: MCPElementInfo
        let app: NSRunningApplication
    }

    private var server: MCPSocketServer?

    private var snapshots = MCPSnapshotStore<Target>(capacity: 5)

    static let defaultLimit = 50

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: UserSettings.Constants.Names.mcpEnabled)
    }

    /// Opens or closes the socket to match the Settings toggle.
    func synchronize() {
        isEnabled ? start() : stop()
    }

    func start() {
        guard server == nil else {
            return
        }

        let server = MCPSocketServer { request in
            // Called on a connection thread: run the tool on the main actor and
            // wait for it, so AX work and the ring overlay stay on main.
            let box = ResultBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                box.result = await MCPController.shared.run(request: request)
                done.signal()
            }
            done.wait()
            return box.result
        }

        do {
            try server.start()
            self.server = server
            OSLog.main.log("MCP: listening on \(MCPSocket.path, privacy: .public)")
        } catch {
            OSLog.main.error("MCP: \((error as? MCPError)?.message ?? String(describing: error), privacy: .public)")
        }
    }

    func stop() {
        guard let server else {
            return
        }
        server.stop()
        self.server = nil
        // Keep the id counter: an id cached before the toggle must not
        // resolve against a new snapshot.
        snapshots.removeAll()
        OSLog.main.log("MCP: stopped")
    }

    // MARK: Dispatch

    func run(request: Data) async -> MCPToolResult {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let tool = object["tool"] as? String else {
            return .error("Malformed request.")
        }
        let arguments = object["arguments"] as? [String: Any] ?? [:]

        // The toggle may have been switched off while a connection was open.
        guard isEnabled else {
            return .error(MCPSocket.notRunning)
        }

        guard Accessibility.checkIfProcessIsTrusted() else {
            return .error("Pressto is not allowed to use Accessibility. Grant it in System Settings › Privacy & Security › Accessibility.")
        }

        do {
            switch tool {
            case MCPTools.listElements: return try listElements(arguments)
            case MCPTools.press: return try await press(arguments)
            case MCPTools.setText: return try setText(arguments)
            case MCPTools.pointAt: return try pointAt(arguments)
            default: return .error("Pressto has no tool called \(tool).")
            }
        } catch let error as MCPError {
            OSLog.main.log("MCP: \(tool, privacy: .public) failed: \(error.message, privacy: .public)")
            return .error(error.message)
        } catch {
            return .error(String(describing: error))
        }
    }

    // MARK: Tools

    private func listElements(_ arguments: [String: Any]) throws -> MCPToolResult {
        let (app, items) = try walk(appNamed: MCPArguments.string(arguments["app"]))
        let limit = max(1, min(MCPArguments.int(arguments["limit"]) ?? Self.defaultLimit, 500))

        var matching = items
        if let query = MCPArguments.string(arguments["query"]) {
            matching = Fuzzy.rank(items, query: query, text: { $0.searchText }).map { $0.element }
        }

        let targets = matching.prefix(limit).map { Target(item: $0, info: info(for: $0), app: app) }
        let snapshot = snapshots.insert(targets)

        log(MCPTools.listElements, app: app, element: arguments["query"] as? String ?? "")

        return .json([
            "snapshot_id": snapshot,
            "app": app.localizedName ?? app.bundleIdentifier ?? "",
            "total": matching.count,
            "elements": targets.enumerated().map { $0.element.info.json(id: $0.offset) },
        ])
    }

    private func press(_ arguments: [String: Any]) async throws -> MCPToolResult {
        let target: Target

        if arguments["snapshot_id"] != nil || arguments["id"] != nil {
            target = try lookup(arguments)
        } else if let query = MCPArguments.string(arguments["query"]) {
            let (app, items) = try walk(appNamed: MCPArguments.string(arguments["app"]))
            switch MCPQuery.resolve(items, query: query, text: { $0.label }) {
            case .none:
                throw MCPError(message: "Nothing in \(app.localizedName ?? "the app") matches “\(query)”.")
            case .unique(let item):
                target = Target(item: item, info: info(for: item), app: app)
            case .ambiguous(let candidates):
                let targets = candidates.map { Target(item: $0, info: info(for: $0), app: app) }
                let snapshot = snapshots.insert(targets)
                log(MCPTools.press, app: app, element: "\(query) (ambiguous: \(targets.count))")
                return .json([
                    "pressed": false,
                    "message": "Several elements match “\(query)”; nothing was pressed. Press one with this snapshot_id and its id.",
                    "snapshot_id": snapshot,
                    "candidates": targets.enumerated().map { $0.element.info.json(id: $0.offset) },
                ])
            }
        } else {
            throw MCPError(message: "press needs snapshot_id and id, or a query.")
        }

        let element = try alive(target)
        log(MCPTools.press, app: target.app, element: target.info.label)

        // AXPress works on a background app; the click fallback needs the
        // target active first, as element mode does before clicking.
        let actions = target.item.clickInsteadOfPress ? [] : ((try? element.actionsAsStrings()) ?? [])
        if !actions.contains(Action.press.rawValue) {
            await activate(target.app)
        }

        // The click fallback aims at the frame: re-read it, the window may
        // have moved since the snapshot.
        var item = target.item
        item.frame = MCPElementInfo.currentFrame(live: liveFrame(element), snapshot: item.frame)

        guard await PaletteSource.perform(item) else {
            throw MCPError(message: "Could not press “\(target.info.label)”: it offers no press action and has no frame to click.")
        }

        return .json([
            "pressed": true,
            "label": target.info.label,
            "role": target.info.role,
        ])
    }

    private func setText(_ arguments: [String: Any]) throws -> MCPToolResult {
        let target = try lookup(arguments)

        guard let text = arguments["text"] as? String else {
            throw MCPError(message: "set_text needs a text.")
        }

        let element = try alive(target)

        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element.element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            throw MCPError(message: "“\(target.info.label)” (\(target.info.role)) has no text that can be set.")
        }

        // The text itself is never logged: it may be a password.
        log(MCPTools.setText, app: target.app, element: target.info.label)

        do {
            try element.setAttribute(.value, value: text)
        } catch {
            throw MCPError(message: "“\(target.info.label)” refused the text (\(error)).")
        }

        var answer: [String: Any] = ["set": true, "label": target.info.label]
        if !target.info.isSecure, let value = element.string(.value) {
            answer["value"] = MCPElementInfo.truncated(value)
        }
        return .json(answer)
    }

    private func pointAt(_ arguments: [String: Any]) throws -> MCPToolResult {
        let target = try lookup(arguments)
        let element = try alive(target)

        // Re-read the frame: the window may have moved since the snapshot.
        guard let frame = MCPElementInfo.currentFrame(live: liveFrame(element), snapshot: target.info.frame), !frame.isEmpty else {
            throw MCPError(message: "“\(target.info.label)” has no frame on screen to point at.")
        }

        log(MCPTools.pointAt, app: target.app, element: target.info.label)

        PointerRing.show(around: frame, color: UserSettings.shared.primaryColor)

        var info = target.info
        info.frame = frame
        return .json(["pointed": true, "element": info.json(id: MCPArguments.int(arguments["id"]) ?? 0)])
    }

    // MARK: Helpers

    private func lookup(_ arguments: [String: Any]) throws -> Target {
        guard let snapshot = MCPArguments.int(arguments["snapshot_id"]),
              let id = MCPArguments.int(arguments["id"]) else {
            throw MCPError(message: "Give both snapshot_id and id (integers from list_elements).")
        }
        return try snapshots.handle(snapshot: snapshot, id: id)
    }

    /// The element, if it still exists: a closed sheet answers no role.
    private func alive(_ target: Target) throws -> UIElement {
        guard let element = target.item.element,
              (try? element.attribute(.role) as String?) != nil else {
            throw MCPError(message: "“\(target.info.label)” is no longer on screen; call list_elements again.")
        }
        return element
    }

    /// The element's frame now, in Cocoa coordinates.
    private func liveFrame(_ element: UIElement) -> CGRect? {
        let current: CGRect? = try? element.attribute(.frame)
        return current?.convertToCocoa()
    }

    /// The subrole, and whether the app failed to answer (as opposed to the
    /// element simply having none).
    private func subrole(of element: UIElement?) -> (value: String?, unreadable: Bool) {
        guard let element else {
            return (nil, false)
        }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element.element, kAXSubroleAttribute as CFString, &value) {
        case .success: return (value as? String, false)
        case .noValue, .attributeUnsupported: return (nil, false)
        default: return (nil, true)
        }
    }

    private func application(named name: String?) throws -> NSRunningApplication {
        guard let name else {
            guard let front = NSWorkspace.shared.frontmostApplication, front != .current else {
                throw MCPError(message: "Pressto itself is frontmost; name the app with the app argument.")
            }
            return front
        }

        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0 != .current
        }
        let wanted = name.lowercased()

        if let app = apps.first(where: { $0.localizedName?.lowercased() == wanted || $0.bundleIdentifier?.lowercased() == wanted })
            ?? apps.first(where: { $0.localizedName?.lowercased().hasPrefix(wanted) == true }) {
            return app
        }
        throw MCPError(message: "No running app is called “\(name)”.")
    }

    /// The palette's walk of the focused window, plus the menu bar: only
    /// items with an element (page commands are Pressto macros, not controls).
    private func walk(appNamed name: String?) throws -> (NSRunningApplication, [PaletteItem]) {
        let app = try application(named: name)
        Accessibility.enableEnhancedUserInterfaceIfNecessary(for: app)
        let items = (PaletteSource.windowItems(for: app).items + PaletteSource.menuItems(for: app))
            .filter { $0.element != nil }
        return (app, items)
    }

    private func info(for item: PaletteItem) -> MCPElementInfo {
        var enabled = true
        if let element = item.element, let value: Bool = try? element.attribute(.enabled) {
            enabled = value
        }
        let read = subrole(of: item.element)
        var info = MCPElementInfo(
            role: item.role,
            subrole: read.value,
            label: item.label,
            context: item.context,
            frame: item.frame,
            enabled: enabled,
            subroleUnreadable: read.unreadable
        )
        // Never read a secure field's value, not even to drop it later.
        if !info.isSecure, item.kind != .menuItem {
            switch item.element?.anyAttribute("AXValue") {
            case let text as String: info.value = text
            case let number as NSNumber: info.value = number.stringValue
            default: break
            }
        }
        return info
    }

    private func activate(_ app: NSRunningApplication) async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier else {
            return
        }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = app.activate(options: [])
        for _ in 0..<10 where NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    private func log(_ tool: String, app: NSRunningApplication, element: String) {
        OSLog.main.log("MCP: \(tool, privacy: .public) app=\(app.localizedName ?? app.bundleIdentifier ?? "?", privacy: .public) element=\(element, privacy: .public)")
    }
}

/// Carries a result from the main actor back to the waiting socket thread.
private final class ResultBox: @unchecked Sendable {
    var result = MCPToolResult.error("Pressto did not answer.")
}
