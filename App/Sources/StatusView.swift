import SwiftUI
import UndoIPC

struct StatusView: View {
    @State private var status = "Checking agent…"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("AgentUndo").font(.headline)
            Text(status).foregroundStyle(.secondary)
            Divider()
            Button("Quit AgentUndo") { NSApplication.shared.terminate(nil) }
        }
        .padding()
        .frame(width: 260, alignment: .leading)
        .task { await refresh() }
    }

    private func refresh() async {
        guard let service = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
            status = "Misconfigured build: no agent service name"
            return
        }
        do {
            let version = try await AgentClient(machServiceName: service).ping(timeout: .seconds(1))
            status = "Agent \(version) running"
        } catch {
            status = "Background agent not running"
        }
    }
}
