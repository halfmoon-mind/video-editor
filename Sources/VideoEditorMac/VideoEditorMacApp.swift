import SwiftUI

@main
struct VideoEditorMacApp: App {
    @StateObject private var viewModel = EditorViewModel()

    init() {
        FontRegistry.registerBundledFonts()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
                .frame(minWidth: 1160, minHeight: 760)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .saveItem) {
                Button("Save Video") {
                    viewModel.renderVideo()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel.videoURL == nil || viewModel.isBusy)
            }
        }
    }
}
