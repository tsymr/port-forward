import SwiftUI

struct MainView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 380)
        } detail: {
            if let tunnel = model.selectedTunnel {
                TunnelDetailView(tunnelID: tunnel.id)
            } else {
                EmptyStateView(
                    title: "没有转发规则",
                    systemImage: "arrow.left.arrow.right",
                    detail: "尚未配置 SSH 端口转发。"
                )
            }
        }
        .toolbar {
            toolbarItems
        }
        .sheet(item: $model.editorContext) { context in
            TunnelEditorView(context: context)
                .environmentObject(model)
        }
    }

    private var sidebar: some View {
        List(selection: $model.selectedTunnelID) {
            ForEach(model.tunnels) { tunnel in
                TunnelRow(tunnel: tunnel)
                    .tag(tunnel.id)
                    .contextMenu {
                        Button("启动") {
                            Task { await model.start(tunnel) }
                        }
                        .disabled(model.state(for: tunnel.id).isActive)
                        Button("停止") {
                            Task { await model.stop(tunnel) }
                        }
                        .disabled(!model.state(for: tunnel.id).isActive)
                        Divider()
                        Button("编辑") {
                            model.presentEditTunnel(tunnel)
                        }
                        .disabled(!model.state(for: tunnel.id).canEdit)
                    }
            }
            .onMove { offsets, destination in
                Task { await model.moveTunnels(from: offsets, to: destination) }
            }
        }
        .overlay {
            if model.tunnels.isEmpty && model.isLoaded {
                EmptyStateView(
                    title: "暂无规则",
                    systemImage: "network",
                    detail: "当前规则列表为空。"
                )
            }
        }
        .navigationTitle("端口转发")
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                Task { await model.startAll() }
            } label: {
                Image(systemName: "play.fill")
            }
            .help("全部启动")
            .disabled(model.tunnels.isEmpty)

            Button {
                Task { await model.stopAll() }
            } label: {
                Image(systemName: "stop.fill")
            }
            .help("全部停止")
            .disabled(!model.hasActiveTunnels)

            Button {
                model.presentNewTunnel()
            } label: {
                Image(systemName: "plus")
            }
            .help("新增规则")
        }
    }
}

private struct TunnelRow: View {
    @EnvironmentObject private var model: AppModel
    let tunnel: TunnelConfiguration

    var state: TunnelRuntimeState {
        model.state(for: tunnel.id)
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .accessibilityLabel(state.title)

            VStack(alignment: .leading, spacing: 3) {
                Text(tunnel.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(tunnel.forwardingSummary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            Button {
                Task { await model.toggle(tunnel) }
            } label: {
                Image(systemName: state.isActive ? "stop.fill" : "play.fill")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.borderless)
            .help(state.isActive ? "停止" : "启动")
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch state {
        case .running: .green
        case .starting, .waitingToReconnect: .orange
        case .stopping: .yellow
        case .failed, .reconnectPaused: .red
        case .stopped: .secondary
        }
    }
}

private struct EmptyStateView: View {
    let title: String
    let systemImage: String
    let detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }
}
