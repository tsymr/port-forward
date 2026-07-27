import AppKit
import SwiftUI

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button("打开 Port Forward") {
            ApplicationPresentation.revealInDock()
            openWindow(id: "main")
            ApplicationPresentation.activate()
        }

        Button("设置…") {
            ApplicationPresentation.openSettings()
        }

        Divider()

        if model.tunnels.isEmpty {
            Text("暂无转发规则")
        } else {
            ForEach(model.tunnels) { tunnel in
                Button {
                    Task { await model.toggle(tunnel) }
                } label: {
                    let state = model.state(for: tunnel.id)
                    Label(
                        "\(tunnel.displayName) · \(state.title)",
                        systemImage: state.isActive ? "stop.fill" : "play.fill"
                    )
                }
            }
        }

        Divider()
        Button("全部启动") {
            Task { await model.startAll() }
        }
        .disabled(model.tunnels.isEmpty)
        Button("全部停止") {
            Task { await model.stopAll() }
        }
        .disabled(!model.hasActiveTunnels)

        Divider()
        Button("退出") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
