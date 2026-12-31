import Combine
import SwiftUI

/// Re-evaluates the menu bar when `AppModel` changes. SwiftUI builds the menu bar from `Commands` values and does not refresh their
/// enabled states from `@Observable` reads on its own (found in the real window: every Route item stayed disabled), so this bridge
/// tracks everything the commands read and publishes a revision number that `AppCommands` observes.
@MainActor
final class CommandsBridge: ObservableObject {
    let model: AppModel
    @Published private(set) var revision = 0

    init(model: AppModel) {
        self.model = model
        track()
    }

    private func track() {
        withObservationTracking {
            _ = model.canStartNewDrawing
            _ = model.inputMode
            _ = model.canFindRoutesFromMenu
            _ = model.canExportRoute
            _ = model.canGoBack
            _ = model.canGoNext
            _ = model.canUseMapCommands
            _ = model.settings.language
        } onChange: { [weak self] in
            // Called before the change is applied: re-read on the next main-actor turn, then track again.
            Task { @MainActor in
                debugCountBridge()
                self?.revision += 1
                self?.track()
            }
        }
    }
}

/// The menu bar: File > New Drawing (⌘N), the app menu's About item, the Route menu (find routes ⌘R, export GPX ⌘E, previous/next
/// step ⌘[ ⌘], also ⌥⌘← ⌥⌘→ through `StepShortcuts`) and the View menu's map zoom (⌘+ ⌘- and fit ⌘0). Undo/Redo (⌘Z, ⇧⌘Z) are the system Edit items driven by the window's
/// undo manager (see `DrawingModel`). Titles are looked up for the chosen UI language (`AppSettings.locale`), not the system's, so
/// the custom items follow the in-app language switch at once. The shortcuts are the usual ones; macOS maps symbol keys to the
/// user's keyboard layout itself (on a Turkish keyboard ⌘[ is shown as ⌘Ğ). Enabled states come from `AppModel` and are checked in
/// the real window by the debug self-test (`app-selftest`).
struct AppCommands: Commands {
    let model: AppModel
    @ObservedObject var bridge: CommandsBridge
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        let _ = debugCountCommandsBody()
        let _ = bridge.revision   // subscribe: the menu is rebuilt when the bridge publishes
        let l10n = L10n(locale: model.settings.locale)
        CommandGroup(replacing: .newItem) {
            Button(model.inputMode == .write ? l10n.string("menu.newText") : l10n.string("menu.newDrawing")) { model.newDrawing() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!model.canStartNewDrawing)
        }
        CommandGroup(replacing: .appInfo) {
            Button(l10n.string("about.title")) { openWindow(id: AppIdentifiers.aboutWindow) }
        }
        CommandGroup(replacing: .sidebar) {
            Button(l10n.string("map.zoomIn")) { model.browser.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!model.canUseMapCommands)
            Button(l10n.string("map.zoomOut")) { model.browser.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!model.canUseMapCommands)
            Button(l10n.string("map.fit")) { model.browser.fitRoute() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!model.canUseMapCommands)
        }
        CommandGroup(replacing: .help) {}   // there is no help book: no dead "ÖppenGPX Yardım" item
        CommandMenu(l10n.string("menu.route")) {
            Button(l10n.string("menu.findRoutes")) { model.findRoutesFromMenu() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.canFindRoutesFromMenu)
            Button(l10n.string("menu.export")) { model.presentExport() }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!model.canExportRoute)
            Divider()
            Button(l10n.string("menu.back")) { model.back() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!model.canGoBack)
            Button(l10n.string("menu.next")) { model.next() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!model.canGoNext)
        }
    }
}

/// The second shortcut for Previous / Next Step, ⌥⌘← and ⌥⌘→: arrow keys are in the same place on every keyboard layout (⌘[ ⌘] are
/// shown as ⌘Ğ ⌘Ü on a Turkish one). A menu item has a single key equivalent and the menu keeps ⌘[ ⌘], so these are invisible
/// buttons in the main window; they do not appear in the menu.
struct StepShortcuts: View {
    let model: AppModel

    var body: some View {
        ZStack {
            Button("menu.back") { model.back() }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!model.canGoBack)
            Button("menu.next") { model.next() }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!model.canGoNext)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

enum AppIdentifiers {
    static let mainWindow = "main"
    static let aboutWindow = "about"
}

/// Applies the app's UI language (the in-app setting, else the system's) to a window's content.
struct LocalizedRoot<Content: View>: View {
    let model: AppModel
    @ViewBuilder var content: () -> Content

    var body: some View {
        content().environment(\.locale, model.settings.locale)
    }
}
