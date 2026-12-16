import Cocoa
import Carbon
import OSLog
import SwiftUI

@main
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    @IBOutlet weak var menu: NSMenu!

    var statusItem: NSStatusItem?

    var isProcessTrustedForAccessibilityAccess = false

    @IBOutlet weak var hideMenuItem: NSMenuItem!

    @IBOutlet weak var useElementBasedNavigationMenuItem: NSMenuItem!

    @IBOutlet weak var useGridBasedNavigationMenuItem: NSMenuItem!

    @IBOutlet weak var useFreestyleNavigationMenuItem: NSMenuItem!

    lazy var inputWindow: KeyboardInputWindow = {
        NSApp.orderedWindows.compactMap({ $0 as? KeyboardInputWindow }).first!
    }()

    var jumpWindowControllers = [JumpWindowController]()

    /// A mouse action waiting for the target app to become active (see
    /// `bringToBackground(then:)`).
    private var pendingActivation: (observer: NSObjectProtocol, timeout: DispatchWorkItem)?

    var jumpWindows: [JumpWindow] {
        jumpWindowControllers.compactMap { $0.window as? JumpWindow }
    }

    var jumpViewControllers: [JumpViewController] {
        jumpWindowControllers.compactMap { $0.contentViewController as? JumpViewController }
    }

    /// The frontmost application at the moment when Scoot was most recently
    /// invoked. (If Scoot happens to be the frontmost app when it is invoked,
    /// the previous frontmost app is returned.)
    var currentApp: NSRunningApplication? {
        didSet {
            // Don't allow Scoot to be set as the current app; instead, retain
            // the previous value. (This behaviour provides a simple mechanism
            // for recomputing available elements when using element-based
            // navigation: simply re-invoke Scoot, even if it is frontmost.)
            guard currentApp != .current else {
                currentApp = oldValue
                return
            }
        }
    }

    /// The last app other than Pressto to become active, so the menu bar's
    /// element dump has a target even before Pressto was ever invoked.
    private var lastExternalApp: NSRunningApplication?

    /// `Pressto --mcp` is the stdio relay an agent launches: it must never
    /// start the UI, so it is handled before `NSApplicationMain`.
    static func main() {
        if CommandLine.arguments.dropFirst().contains(MCPRelay.flag) {
            MCPRelay.run()
        }
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {

        OSLog.main.log("Pressto: applicationDidFinishLaunching")

        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap { $0 == .current ? nil : $0 }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app != .current else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = app }
        }

        #if DEBUG
        guard !isRunningTests && !isRunningSwiftUIPreviews else {
            return
        }
        #endif

        #if !DEBUG
        guard Accessibility.checkIfProcessIsTrusted(withPrompt: true) else {

            OSLog.main.log("Process is not trusted for AX.")

            func showAlert(completion: (Bool) -> Void) {
                let alert = NSAlert()
                alert.messageText = "Allow Pressto to Control Your Mac"
                alert.informativeText = "Grant access in your Mac’s privacy settings, then relaunch Pressto."
                alert.alertStyle = .critical
                alert.addButton(withTitle: "View Documentation")
                alert.addButton(withTitle: "Exit")
                completion(alert.runModal() == .alertFirstButtonReturn)
            }

            showAlert { viewDocumentation in
                if viewDocumentation {
                    self.installationHelpRequested(self)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    OSLog.main.log("Terminating because not trusted as an AX process.")
                    NSApp.terminate(self)
                }
            }
            return
        }
        isProcessTrustedForAccessibilityAccess = true
        #else
        // A Debug build is a normal app as far as TCC is concerned and gets its
        // own Accessibility entry, so it has to ask like a release build does.
        // Without the prompt the app never appears in System Settings and every
        // element scan silently returns nothing.
        if !Accessibility.checkIfProcessIsTrusted(withPrompt: true) {
            OSLog.main.warning("Process is **not** trusted for AX; element-based navigation will find nothing until access is granted.")
        } else {
            isProcessTrustedForAccessibilityAccess = true
        }
        #endif

        Accessibility.enableEnhancedUserInterfaceForAllApps()

        // Opens the agent socket only if the Settings toggle is on.
        MCPController.shared.synchronize()

        GlobalKeybindings.synchronizeMenuBarItemsWithGlobalKeyboardShortcuts()
        GlobalKeybindings.registerGlobalKeyboardShortcuts()

        self.configureMenuBarExtra()

        self.installDiagnosticMenuItems()

        OSLog.main.logDetailsForAllConnectedScreens()

        for screen in NSScreen.screens {
            self.spawnJumpWindow(on: screen)
        }

        OSLog.main.logDetailsForAllJumpWindows()

        OSLog.main.log("Using \(UserSettings.shared.keybindingMode.rawValue, privacy: .public) keybindings.")

        self.inputWindow.initializeCoreDataStructuresForGridBasedMovement()

        self.initializeChangeScreenParametersObserver()

        #if DEBUG
        self.bringToForeground(using: .element)
        #endif
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        #if DEBUG
        OSLog.main.log("Pressto: applicationWillTerminate")
        #endif

        // FIXME: Only remove `AXEnhancedUserInterface` attributes that Scoot
        // itself was responsible for adding.
        Accessibility.disableEnhancedUserInterfaceForAllApps()

        MCPController.shared.stop()
    }

    func applicationWillBecomeActive(_ notification: Notification) {
        #if DEBUG
        OSLog.main.debug("AppDelegate: applicationWillBecomeActive")
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        #if DEBUG
        OSLog.main.debug("AppDelegate: applicationDidBecomeActive")
        #endif
    }

    func applicationWillResignActive(_ notification: Notification) {
        #if DEBUG
        OSLog.main.debug("AppDelegate: applicationWillResignActive")
        #endif
    }

    // MARK: Handling Screen Changes

    func spawnJumpWindow(on screen: NSScreen) {
        let controller = JumpWindowController.spawn(on: screen)
        jumpWindowControllers.append(controller)
    }

    func closeJumpWindow(managedBy controller: JumpWindowController) {
        controller.close()
        jumpWindowControllers.removeAll(where: {
            $0 == controller
        })
    }

    func rebuildJumpWindows() {
        OSLog.main.log("Closing existing jump windows.")

        for windowController in jumpWindowControllers {
            closeJumpWindow(managedBy: windowController)
        }

        OSLog.main.log("Spawning new jump windows.")

        for screen in NSScreen.screens {
            spawnJumpWindow(on: screen)
        }

        OSLog.main.log("Finished spawning; logging updated state.")
        OSLog.main.logDetailsForAllJumpWindows()

        inputWindow.initializeCoreDataStructuresForGridBasedMovement()
    }

    func initializeChangeScreenParametersObserver() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: NSApplication.shared,
            queue: OperationQueue.main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                OSLog.main.log("Received event: didChangeScreenParametersNotification.")

                guard let self = self else {
                    return
                }

                OSLog.main.logDetailsForAllConnectedScreens()

                // For simplicity (and instead of diffing the current window state),
                // always rebuild all jump windows.
                self.rebuildJumpWindows()

                OSLog.main.log("Finished responding to screen change.")
            }
        }
    }

    // MARK: Convenience

    func jumpWindowController(for screen: NSScreen) -> JumpWindowController? {
        self.jumpWindowControllers.first(where: {
            $0.assignedScreen == screen
        })
    }

    // MARK: Settings UI

    lazy var settingsView: SettingsView = {
        SettingsView()
    }()

    lazy var settingsWindowController: NSWindowController = {
        let hostingController = NSHostingController(rootView: self.settingsView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Pressto Settings"

        return NSWindowController(window: window)
    }()

    // MARK: About UI

    lazy var aboutView: AboutView = {
        AboutView()
    }()

    lazy var aboutWindowController: NSWindowController = {
        let hostingController = NSHostingController(rootView: self.aboutView)

        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.closable, .titled]
        window.titlebarAppearsTransparent = true
        window.title = ""

        window.center()

        return NSWindowController(window: window)
    }()

    // MARK: Menu Bar

    func configureMenuBarExtra() {
        let item = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.squareLength
        )
        item.button?.image = menuBarStatusItemOutlinedImage
        item.menu = menu
        self.statusItem = item
    }

    lazy var menuBarStatusItemFilledImage: NSImage? = {
        let image = NSImage(named: "MenuIcon-Filled")
        image?.size = NSSize(width: 18.0, height: 18.0)
        image?.isTemplate = true
        return image
    }()

    lazy var menuBarStatusItemOutlinedImage: NSImage? = {
        let image = NSImage(named: "MenuIcon-Outlined")
        image?.size = NSSize(width: 18.0, height: 18.0)
        image?.isTemplate = true
        return image
    }()

    func updateMenuBarStatusItemForInactiveState() {
        self.statusItem?.button?.image = isProcessTrustedForAccessibilityAccess ?
            menuBarStatusItemOutlinedImage :
            menuBarStatusItemOutlinedImage?.withTintColor(.systemRed)
    }

    func updateMenuBarStatusItemForActiveState() {
        self.statusItem?.button?.image = isProcessTrustedForAccessibilityAccess ?
            menuBarStatusItemFilledImage :
            menuBarStatusItemFilledImage?.withTintColor(.systemRed)
    }

    // MARK: Diagnostics

    /// Adds diagnostic items that `Main.storyboard` does not define.
    ///
    /// Adding them in code keeps the storyboard untouched while the searchable
    /// palette is being built.
    func installDiagnosticMenuItems() {

        guard let debugMenu = submenu(titled: "Debug", in: menu) else {
            OSLog.main.error("Cannot find the Debug submenu; set SCOOT_DUMP_ELEMENTS=1 to dump on every element-mode invoke instead.")
            return
        }

        debugMenu.addItem(.separator())

        let item = NSMenuItem(
            title: "Dump Accessibility Elements (copies to clipboard)",
            action: #selector(dumpAccessibilityElementsPressed(_:)),
            keyEquivalent: ""
        )
        item.target = self
        debugMenu.addItem(item)

        let accessibilityItem = NSMenuItem(
            title: "Open Accessibility Settings…",
            action: #selector(openAccessibilitySettingsPressed(_:)),
            keyEquivalent: ""
        )
        accessibilityItem.target = self
        let settingsIndex = menu.items.firstIndex { $0.title == "Settings…" }
        menu.insertItem(accessibilityItem, at: settingsIndex.map { $0 + 1 } ?? menu.items.count)
        self.accessibilitySettingsMenuItem = accessibilityItem
        menu.delegate = self
    }

    private weak var accessibilitySettingsMenuItem: NSMenuItem?

    /// Shown only while access is missing; checked live, since it can be
    /// granted (or revoked) after launch.
    func menuNeedsUpdate(_ menu: NSMenu) {
        accessibilitySettingsMenuItem?.isHidden = Accessibility.checkIfProcessIsTrusted()
    }

    /// Where to re-grant access after a rebuild under a new signing identity
    /// (red menu bar icon).
    @objc func openAccessibilitySettingsPressed(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Finds a submenu by title, at any depth.
    func submenu(titled title: String, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            guard let child = item.submenu else {
                continue
            }
            if item.title == title || child.title == title {
                return child
            }
            if let found = submenu(titled: title, in: child) {
                return found
            }
        }
        return nil
    }

    /// Directory that receives element dumps; created on demand.
    static var elementDumpDirectory: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("Pressto/element-dumps", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        } catch {
            OSLog.main.error("Cannot create the element dump directory: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Writes a dump of `app`'s focused window to Application Support, and puts
    /// the same text on the pasteboard.
    ///
    /// Diagnostic for the searchable palette: it shows which text the
    /// accessibility tree exposes before any UI exists to search it.
    @discardableResult
    func dumpAccessibilityElements(of app: NSRunningApplication?) -> URL? {

        guard let app else {
            OSLog.main.warning("Element dump requested with no target application.")
            return nil
        }

        let description = Accessibility.elementDumpDescription(of: app)

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(description, forType: .string)

        guard let directory = Self.elementDumpDirectory else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"

        let bundleIdentifier = app.bundleIdentifier ?? "unknown"
        let url = directory.appendingPathComponent(
            "\(formatter.string(from: Date()))-\(bundleIdentifier).txt"
        )

        do {
            try description.write(to: url, atomically: true, encoding: .utf8)
            OSLog.main.log("Wrote accessibility element dump to \(url.path, privacy: .public)")
            return url
        } catch {
            OSLog.main.error("Cannot write the element dump: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @IBAction func dumpAccessibilityElementsPressed(_ sender: Any) {
        let candidate = currentApp ?? lastExternalApp ?? NSWorkspace.shared.frontmostApplication
        let isSelf = candidate?.processIdentifier == ProcessInfo.processInfo.processIdentifier

        guard dumpAccessibilityElements(of: isSelf ? nil : candidate) != nil else {
            NSSound.beep()
            return
        }
    }

    /// Attaches the app delegate's actions to the palette's command rows.
    /// The row set and its order — what the palette offers, and where — live
    /// in `PaletteCommandRow` (pure, unit-tested); this is where each row
    /// gets something to run.
    private func commandItems(_ rows: [PaletteCommandRow], for app: NSRunningApplication) -> [PaletteItem] {
        rows.map { row in
            PaletteItem(kind: .command, label: row.label, context: row.context, role: "", element: nil, frame: nil, run: { [weak self] in
                switch row {
                case .dumpAccessibilityElements:
                    // On the main thread, like the menu item: a big page
                    // blocks for a moment, which is fine for a diagnostic.
                    if self?.dumpAccessibilityElements(of: app) != nil {
                        NSSound(named: "Glass")?.play()
                    } else {
                        NSSound.beep()
                    }
                case .showPointer:
                    self?.showPointer()
                case .movePointerToFocusedWindow:
                    self?.movePointerToFocusedWindow()
                }
            })
        }
    }

    /// A palette row that hands the window over to element mode.
    ///
    /// The palette reaches controls by name, so the ones that report none (icon
    /// buttons, Electron `<div role="button">` layers) are left out of it.
    /// Element mode labels by position, so it reaches them anyway — the row is
    /// how the user learns they exist and gets to them without guessing.
    private func unnamedControlsCommand(count: Int, for app: NSRunningApplication) -> PaletteItem? {

        guard count > 0 else {
            return nil
        }

        return PaletteItem(
            kind: .command,
            label: "Label \(count) unnamed control\(count == 1 ? "" : "s")",
            context: "element mode",
            role: "",
            element: nil,
            frame: nil,
            run: { [weak self] in
                // The palette has closed and the target app is active by now
                // (`perform` hands focus back first), so this is a plain
                // element-mode invoke over the same app.
                self?.bringToForeground(using: .element)
            }
        )
    }

    // MARK: Activation

    func bringToForeground() {
        cancelPendingActivation()

        self.currentApp = NSWorkspace.shared.frontmostApplication

        OSLog.main.log("Pressto invoked with frontmost app: \(String(describing: self.currentApp?.localizedName ?? "<unknown>"), privacy: .private(mask: .hash))")

        let activeJumpMode = self.inputWindow.activeJumpMode

        if let app = self.currentApp , activeJumpMode == .element {

            self.scanElements(of: app)

            // Diagnostic: dump what the tree exposes on every element-mode
            // invoke, so the same apps can be compared across runs.
            if ProcessInfo.processInfo.environment["SCOOT_DUMP_ELEMENTS"] != nil {
                dumpAccessibilityElements(of: app)
            }
        }

        OSLog.main.log("Using \(String(describing: activeJumpMode), privacy: .public) jump mode")

        self.inputWindow.showAppropriateJumpView()

        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.async {
            self.jumpWindows.forEach { window in
                window.orderFront(self)
            }
            self.inputWindow.makeMain()
            self.inputWindow.makeKeyAndOrderFront(self)
        }
    }

    func bringToForeground(using jumpMode: JumpMode) {
        inputWindow.activeJumpMode = jumpMode
        bringToForeground()
    }

    // MARK: Pointer

    /// Shows the locator ring around the pointer — the action behind the
    /// show-pointer shortcut (unbound by default) and the palette's
    /// always-present "Show pointer" row. The ring pulses for ~1.5 s on a
    /// click-through overlay, over every Space of the display holding the
    /// pointer; with Reduce Motion it is drawn static.
    func showPointer(at point: NSPoint = NSEvent.mouseLocation) {
        PointerRing.show(at: point, color: UserSettings.shared.primaryColor)
    }

    /// Centers the pointer on the focused window of the palette's target app
    /// (the window you were searching in), then shows the locator ring around
    /// its new position. With no window to aim at, the ring is still shown
    /// around the current position — finding the pointer is the point.
    func movePointerToFocusedWindow() {
        let candidate = currentApp ?? lastExternalApp ?? NSWorkspace.shared.frontmostApplication

        guard let app = candidate,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let frame = PaletteSource.focusedWindowFrame(of: app) else {
            showPointer()
            return
        }

        // The ring is drawn at the destination directly: `NSEvent.mouseLocation`
        // may not have caught up with the posted move event yet.
        let center = NSPoint(x: frame.midX, y: frame.midY)
        Mouse().move(to: center)
        showPointer(at: center)
    }

    // MARK: Palette

    lazy var palette: PaletteController = {
        let palette = PaletteController()
        palette.onChoose = { [weak self] item in
            self?.perform(item)
        }
        palette.onCancel = { [weak self] in
            self?.bringToBackground()
        }
        return palette
    }()

    /// Opens the searchable palette over the frontmost app's window controls
    /// and menu items.
    ///
    /// The palette is not a `JumpMode`: it draws no overlay and moves no
    /// cursor, so it bypasses the input window entirely and owns its panel.
    func showPalette() {
        self.currentApp = NSWorkspace.shared.frontmostApplication

        guard let app = currentApp else {
            OSLog.main.log("Palette: no frontmost app")
            return
        }

        OSLog.main.log("Palette: hotkey for \(app.bundleIdentifier ?? "?", privacy: .public)")

        let windowFrame = PaletteSource.focusedWindowFrame(of: app)
        let pid = app.processIdentifier

        inputWindow.hideJumpViews()
        jumpWindows.forEach { $0.orderOut(nil) }

        // Open at once with the cached menu items; the window scan is the slow
        // part and lands a beat later. A generation counter drops the result
        // of a scan that a newer invocation has superseded.
        paletteGeneration += 1
        let generation = paletteGeneration

        // The flag set at launch can be gone (another Scoot build clears it on
        // every app when it quits); Firefox/Zen then expose only stub buttons.
        let waking = !Accessibility.enableEnhancedUserInterfaceIfNecessary(for: app)

        // No `NSApp.activate`: the panel is non-activating, so the target app
        // stays frontmost and the panel cannot be hidden by a refused activation.
        // The pointer rows open with the panel — they work over any app, so
        // they need no scan to land.
        palette.show(items: (menuItemCache[pid] ?? []) + commandItems(PaletteCommandRow.pointerRows, for: app), over: windowFrame)

        scanPalette(of: app, generation: generation, waking: waking)
    }

    /// Fills the palette with the window's controls, retrying like
    /// `scanElements` while a just-woken accessibility tree is still filling in.
    private func scanPalette(of app: NSRunningApplication, generation: Int, waking: Bool, attempt: Int = 1) {

        let pid = app.processIdentifier
        let maximumAttempts = 8

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let scan = PaletteSource.windowItems(for: app)
            let menuItems = PaletteSource.menuItems(for: app)

            DispatchQueue.main.async {
                guard let self else {
                    return
                }
                self.menuItemCache[pid] = menuItems
                guard generation == self.paletteGeneration, self.palette.isVisible else {
                    return
                }
                var commands = self.commandItems(PaletteCommandRow.rowsAfterScan, for: app)
                if let unnamed = self.unnamedControlsCommand(count: scan.unnamed, for: app) {
                    commands.append(unnamed)
                }
                self.palette.update(items: scan.items + menuItems + commands)

                guard waking, scan.items.count < 10, attempt < maximumAttempts else {
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.scanPalette(of: app, generation: generation, waking: true, attempt: attempt + 1)
                }
            }
        }
    }

    private var paletteGeneration = 0

    /// Menu bar items per process, so the palette opens with something to
    /// search while the window scan runs.
    private var menuItemCache = [pid_t: [PaletteItem]]()

    /// Hands focus back to the target app, then presses the chosen item, so
    /// clicks and focus changes land in an active window.
    private func perform(_ item: PaletteItem) {
        // Wait for the target app to be active: a click on a sheet's button
        // only activates the app if it lands too early.
        bringToBackground {
            Task { @MainActor in
                // A non-activating palette leaves Safari frontmost even while
                // it owns keyboard focus. Let ordering-out and focus release
                // finish before touching the target window.
                try? await Task.sleep(nanoseconds: 150_000_000)
                await PaletteSource.perform(item)
            }
        }
    }

    /// Element mode's plain Enter shares the palette's dialog focus handoff.
    /// Ordinary targets remain single mouse clicks, including controls whose
    /// AXPress behavior differs from a mouse click.
    func clickElementAtCursor() {
        let point = NSEvent.mouseLocation
        if let app = currentApp,
           let item = PaletteSource.dialogButton(at: point, for: app) {
            perform(item)
            return
        }
        bringToBackground {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                Mouse().click(button: .left, at: point)
            }
        }
    }

    /// Scans the focused window for element-based navigation, retrying when
    /// Scoot has just woken the app's accessibility tree.
    ///
    /// Firefox/Zen and Chromium/Electron expose only a handful of untitled stub
    /// nodes for a moment after `AXEnhancedUserInterface` is switched on, so a
    /// single synchronous scan can come back with no usable labels. Retrying
    /// keeps the overlay responsive (it is already on screen) while the labels
    /// fill in. Apps that already had the flag on are scanned once, so a
    /// window that really has few controls (a dialog) is not rescanned.
    func scanElements(of app: NSRunningApplication, attempt: Int = 1, waking: Bool? = nil) {

        guard inputWindow.activeJumpMode == .element else {
            return
        }

        let waking = waking ?? !Accessibility.enableEnhancedUserInterfaceIfNecessary(for: app)

        // For performance reasons, only traverse the accessibility tree if the
        // user is actually using element-based navigation.
        // See https://github.com/mjrusso/scoot/issues/26
        inputWindow.initializeCoreDataStructuresForElementBasedMovement(of: app)

        let count = jumpViewControllers.reduce(0) { $0 + $1.elements.count }
        let maximumAttempts = 8

        OSLog.main.log("Element scan attempt \(attempt, privacy: .public) for \(app.bundleIdentifier ?? "<unknown>", privacy: .public): \(count) element(s)")

        guard waking, count < 10, attempt < maximumAttempts, !inputWindow.isWalkingDecisionTree else {
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in

            // Stop as soon as the user starts typing, so a late scan can never
            // invalidate a half-entered sequence.
            guard let self,
                  self.currentApp === app,
                  self.inputWindow.activeJumpMode == .element,
                  !self.inputWindow.isWalkingDecisionTree else {
                return
            }

            self.scanElements(of: app, attempt: attempt + 1, waking: true)
            self.inputWindow.redrawJumpViews()
        }
    }

    // MARK: Deactivation

    func bringToBackground() {
        // Hide the overlay explicitly. `NSApp.hide` alone can leave the labels on
        // screen: the jump windows are borderless, transparent and join all
        // Spaces, and the input window does not always resign main when the app
        // is hidden, so `windowDidResignMain` — the other place that hides the
        // labels — is skipped, and they stay stranded while the target window
        // moves underneath.
        inputWindow.hideJumpViews()
        jumpWindows.forEach { $0.orderOut(nil) }
        inputWindow.orderOut(nil)

        NSApp.hide(self)
    }

    /// Hides Scoot, then runs `action` once the target app is active.
    ///
    /// `NSApp.hide` is asynchronous: a click posted right after it lands while
    /// the target app is still inactive. Ordinary windows accept that first
    /// click, but the buttons of a modal alert or sheet do not: the click only
    /// activates the app, and "Don't Save" is never pressed.
    func bringToBackground(then action: @escaping @MainActor () -> Void) {
        bringToBackground()

        cancelPendingActivation()

        guard let target = currentApp,
              NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier else {
            action()
            return
        }

        let pid = target.processIdentifier
        var fired = false

        let fire: @MainActor () -> Void = { [weak self] in
            guard !fired else { return }
            fired = true
            self?.cancelPendingActivation()
            action()
        }

        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier == pid else { return }
            MainActor.assumeIsolated { fire() }
        }

        // The target may never become frontmost (for example, when `currentApp`
        // has quit); post the action anyway rather than dropping it.
        let timeout = DispatchWorkItem { MainActor.assumeIsolated { fire() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: timeout)

        pendingActivation = (observer, timeout)
    }

    private func cancelPendingActivation() {
        guard let pending = pendingActivation else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(pending.observer)
        pending.timeout.cancel()
        pendingActivation = nil
    }

    /// Safety net: never leave the overlay up when Scoot is no longer active
    /// (for example when another app is activated without going through the
    /// click path).
    func applicationDidResignActive(_ notification: Notification) {

        #if DEBUG
        OSLog.main.debug("AppDelegate: applicationDidResignActive")
        #endif

        for viewController in jumpViewControllers {
            viewController.hideGrid()
            viewController.hideElements()
        }

        jumpWindows.forEach { $0.orderOut(nil) }
    }

    // MARK: Actions

    @IBAction func hidePressed(_ sender: NSMenuItem) {
        bringToBackground()
    }

    @IBAction func useElementBasedNavigationPressed(_ sender: NSMenuItem) {
        bringToForeground(using: .element)
    }

    @IBAction func useGridBasedNavigationPressed(_ sender: NSMenuItem) {
        bringToForeground(using: .grid)
    }

    @IBAction func useFreestyleNavigationPressed(_ sender: NSMenuItem) {
        bringToForeground(using: .freestyle)
    }

    @IBAction func settingsPressed(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController.showWindow(sender)
    }

    @IBAction func aboutPressed(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        aboutWindowController.showWindow(sender)
    }

    @IBAction func helpPressed(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(URL(string: "https://github.com/mjrusso/scoot")!)
    }

    @IBAction func installationHelpRequested(_ sender: Any) {
        NSWorkspace.shared.open(URL(string: "https://github.com/mjrusso/scoot#installation")!)
    }

    // MARK: Debug Actions

    @IBAction func logScreenConfigurationAndUserInterfaceState(_ sender: NSMenuItem) {
        OSLog.main.log("Debug: logging screen configuration and UI state.")
        OSLog.main.logDetailsForAllConnectedScreens()
        OSLog.main.logDetailsForAllJumpWindows()
    }

    @IBAction func debugRebuildJumpWindows(_ sender: NSMenuItem) {
        OSLog.main.log("Debug: rebuilding all jump windows.")

        rebuildJumpWindows()

        bringToForeground()
    }

    @IBAction func toggleJumpWindowTint(_ sender: NSMenuItem) {
        OSLog.main.log("Debug: toggling tint of all jump windows.")

        jumpWindows.forEach {
            $0.backgroundColor = $0.backgroundColor == .clear ?
                UserSettings.shared.secondaryColor.withAlphaComponent(0.3) :
                .clear
        }
    }

    // MARK: Testing and Previewing

    var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var isRunningSwiftUIPreviews: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

}
