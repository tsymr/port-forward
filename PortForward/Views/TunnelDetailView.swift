import SwiftUI

struct TunnelDetailView: View {
    @EnvironmentObject private var model: AppModel
    let tunnelID: UUID

    @State private var logText = ""
    @State private var confirmingDelete = false

    private var tunnel: TunnelConfiguration? {
        model.tunnels.first { $0.id == tunnelID }
    }

    var body: some View {
        if let tunnel {
            VStack(spacing: 0) {
                header(tunnel)
                Divider()
                configurationGrid(tunnel)
                Divider()
                logSection(tunnel)
            }
            .task(id: tunnelID) {
                await refreshLogLoop()
            }
            .confirmationDialog(
                "删除「\(tunnel.displayName)」？",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("删除规则和日志", role: .destructive) {
                    Task { await model.deleteTunnel(tunnel) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("关联的 Keychain 密码和日志也会被删除，此操作无法撤销。")
            }
        }
    }

    private func header(_ tunnel: TunnelConfiguration) -> some View {
        let state = model.state(for: tunnel.id)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tunnel.displayName)
                    .font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    Text(state.title)
                        .foregroundStyle(state.isRunning ? .green : .secondary)
                    if let detail = state.detailMessage {
                        Text("·")
                        Text(detail)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.presentEditTunnel(tunnel)
            } label: {
                Image(systemName: "pencil")
            }
            .help("编辑规则")
            .disabled(!state.canEdit)

            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .help("删除规则")
            .disabled(!state.canEdit)

            Button {
                Task { await model.toggle(tunnel) }
            } label: {
                Label(
                    state.isActive ? "停止" : "启动",
                    systemImage: state.isActive ? "stop.fill" : "play.fill"
                )
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(18)
    }

    private func configurationGrid(_ tunnel: TunnelConfiguration) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 9) {
            GridRow {
                field("方向", tunnel.mode.title)
                field("认证", tunnel.authentication.title)
                field("自动启动", tunnel.autoStart ? "开启" : "关闭")
            }
            GridRow {
                field("SSH 服务器", sshDestination(tunnel))
                field(
                    tunnel.mode == .local ? "本地监听" : "远程监听",
                    listenDescription(tunnel)
                )
                field("转发目标", "\(tunnel.targetHost):\(tunnel.targetPort)")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func logSection(_ tunnel: TunnelConfiguration) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("日志")
                    .font(.headline)
                Spacer()
                Button {
                    Task { logText = await model.loadLog(for: tunnel.id) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新日志")
                Button {
                    Task {
                        await model.clearLog(for: tunnel.id)
                        logText = ""
                    }
                } label: {
                    Image(systemName: "eraser")
                }
                .help("清空日志")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            ScrollView([.horizontal, .vertical]) {
                Text(logText.isEmpty ? "暂无日志" : logText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(logText.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(14)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(maxHeight: .infinity)
    }

    private func refreshLogLoop() async {
        while !Task.isCancelled {
            logText = await model.loadLog(for: tunnelID)
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func sshDestination(_ tunnel: TunnelConfiguration) -> String {
        let port = tunnel.sshPort.map { ":\($0)" } ?? ""
        return "\(tunnel.sshUser)@\(tunnel.sshHost)\(port)"
    }

    private func listenDescription(_ tunnel: TunnelConfiguration) -> String {
        tunnel.effectiveListenAddress.isEmpty
            ? String(tunnel.listenPort)
            : "\(tunnel.effectiveListenAddress):\(tunnel.listenPort)"
    }
}
