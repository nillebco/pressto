import AppKit
import KeyboardShortcuts

@MainActor
extension KeyboardShortcuts.Name {

    static let useElementBasedNavigation = Self(
        "useElementBasedNavigation",
        default: .init(.j, modifiers: [.command, .shift])
    )

    static let useGridBasedNavigation = Self(
        "useGridBasedNavigation",
        default: .init(.k, modifiers: [.command, .shift])
    )

    static let useFreestyleNavigation = Self(
        "useFreestyleNavigation",
        default: .init(.l, modifiers: [.command, .shift])
    )

    static let showPalette = Self(
        "showPalette",
        default: .init(.h, modifiers: [.command, .shift])
    )

    /// Unbound by default, so it cannot shadow an app shortcut or collide
    /// with the ⇧⌘H/J/K/L family; the user picks one in Settings (⇧⌘P is a
    /// good choice — it only shadows Page Setup).
    static let showPointer = Self("showPointer")

}


@MainActor
struct GlobalKeybindings {

    static var appDelegate: AppDelegate? {
        NSApp.delegate as? AppDelegate
    }

    static func registerGlobalKeyboardShortcuts() {

        KeyboardShortcuts.onKeyUp(for: .useElementBasedNavigation) {
            appDelegate?.bringToForeground(using: .element)
        }

        KeyboardShortcuts.onKeyUp(for: .useGridBasedNavigation) {
            appDelegate?.bringToForeground(using: .grid)
        }

        KeyboardShortcuts.onKeyUp(for: .useFreestyleNavigation) {
            appDelegate?.bringToForeground(using: .freestyle)
        }

        KeyboardShortcuts.onKeyUp(for: .showPalette) {
            appDelegate?.showPalette()
        }

        KeyboardShortcuts.onKeyUp(for: .showPointer) {
            appDelegate?.showPointer()
        }

    }

    static func synchronizeMenuBarItemsWithGlobalKeyboardShortcuts() {
        guard let appDelegate = appDelegate else {
            return
        }

        appDelegate.useElementBasedNavigationMenuItem.setShortcut(for: .useElementBasedNavigation)
        appDelegate.useGridBasedNavigationMenuItem.setShortcut(for: .useGridBasedNavigation)
        appDelegate.useFreestyleNavigationMenuItem.setShortcut(for: .useFreestyleNavigation)
    }


}
