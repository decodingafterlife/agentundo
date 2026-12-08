import SwiftUI

@main
struct AgentUndoApp: App {
    var body: some Scene {
        MenuBarExtra("AgentUndo", systemImage: "arrow.uturn.backward.circle") {
            StatusView()
        }
        .menuBarExtraStyle(.window)
    }
}
