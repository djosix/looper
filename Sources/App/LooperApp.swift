import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { model?.shutdown() }
    }
}

@main
struct LooperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("Looper") {
            ContentView()
                .environment(model)
                .frame(minWidth: 1180, minHeight: 760)
                .onAppear {
                    delegate.model = model
                    model.start()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appSettings) {
                Button("Settings…") { model.showSettings = true }.keyboardShortcut(",", modifiers: .command)
                Button("Mappings…") { model.showMappings = true }.keyboardShortcut("m", modifiers: [.command, .shift])
            }
            CommandGroup(after: .saveItem) {
                Button("Export Loops as WAV…") { model.exportLoops() }.keyboardShortcut("e", modifiers: .command)
            }
            CommandMenu("Looper") {
                Button(model.learnMode ? "Exit Learn Mode" : "Learn Mode") { model.toggleLearn() }
                    .keyboardShortcut("l", modifiers: .command)
                Button("Restart Audio") { model.startAudio() }
            }
        }
    }
}
