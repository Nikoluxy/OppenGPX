import SwiftUI

@main
struct OppenGPXApp: App {
    @State private var model: AppModel
    @StateObject private var bridge: CommandsBridge

    init() {
        #if DEBUG
        let model = DebugScenes.makeModel()
        #else
        let model = AppModel()
        #endif
        _model = State(initialValue: model)
        _bridge = StateObject(wrappedValue: CommandsBridge(model: model))
    }

    var body: some Scene {
        Window(Self.windowTitle, id: AppIdentifiers.mainWindow) {
            LocalizedRoot(model: model) {
                ContentView(model: model)
                    #if DEBUG
                    .task { await DebugScenes.run(model: model) }
                    #endif
            }
        }
        .defaultSize(AppTheme.defaultWindowSize)
        .commands { AppCommands(model: model, bridge: bridge) }

        Window("about.title", id: AppIdentifiers.aboutWindow) {
            LocalizedRoot(model: model) { AboutView(model: model) }
        }
        .windowResizability(.contentSize)

        Settings {
            LocalizedRoot(model: model) { SettingsView(settings: model.settings) }
        }
    }

    private static let windowTitle = "ÖppenGPX"
}
