import SwiftUI
import UniformTypeIdentifiers

struct TunnelEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel

    let context: TunnelEditorContext

    @State private var draft: TunnelConfiguration
    @State private var sshPortText: String
    @State private var password = ""
    @State private var choosingIdentity = false
    @State private var saving = false

    init(context: TunnelEditorContext) {
        self.context = context
        _draft = State(initialValue: context.configuration)
        _sshPortText = State(
            initialValue: context.configuration.sshPort.map(String.init) ?? ""
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(context.isNew ? "新增转发规则" : "编辑转发规则")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(20)
            Divider()

            Form {
                Section("基本信息") {
                    TextField("名称（可选）", text: $draft.name)
                    Picker("转发方向", selection: $draft.mode) {
                        ForEach(ForwardMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("SSH 连接") {
                    TextField("SSH 主机或 Config 别名", text: $draft.sshHost)
                    TextField("SSH 用户", text: $draft.sshUser)
                    TextField("SSH 端口（留空读取 SSH Config）", text: $sshPortText)
                    Picker("认证方式", selection: $draft.authentication) {
                        ForEach(AuthenticationMethod.allCases) { method in
                            Text(method.title).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)

                    if draft.authentication == .key {
                        HStack {
                            TextField(
                                "私钥路径（留空使用 SSH Agent）",
                                text: Binding(
                                    get: { draft.identityFile ?? "" },
                                    set: { draft.identityFile = $0.isEmpty ? nil : $0 }
                                )
                            )
                            Button {
                                choosingIdentity = true
                            } label: {
                                Image(systemName: "folder")
                            }
                            .help("选择私钥文件")
                        }
                    } else {
                        SecureField(
                            context.isNew ? "密码" : "密码（留空表示不修改）",
                            text: $password
                        )
                    }
                }

                Section(draft.mode == .local ? "本地监听" : "远程监听") {
                    TextField(
                        draft.mode == .local
                            ? "监听地址"
                            : "监听地址（留空使用服务器默认）",
                        text: $draft.listenAddress
                    )
                    TextField("监听端口", value: $draft.listenPort, format: .number.grouping(.never))
                }

                Section(draft.mode == .local ? "远程目标" : "本机目标") {
                    TextField("目标主机", text: $draft.targetHost)
                    TextField("目标端口", value: $draft.targetPort, format: .number.grouping(.never))
                }

                Section("运行策略") {
                    Toggle("应用启动时自动连接", isOn: $draft.autoStart)
                    Toggle("意外断开后自动重连", isOn: $draft.autoReconnect)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
            .padding(16)
        }
        .frame(width: 600, height: 680)
        .fileImporter(
            isPresented: $choosingIdentity,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                draft.identityFile = url.path
            }
        }
        .onChange(of: draft.mode) { mode in
            if mode == .remote && draft.listenAddress == "127.0.0.1" {
                draft.listenAddress = ""
            } else if mode == .local && draft.listenAddress.isEmpty {
                draft.listenAddress = "127.0.0.1"
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let trimmedPort = sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPort.isEmpty {
            draft.sshPort = nil
        } else if let port = Int(trimmedPort) {
            draft.sshPort = port
        } else {
            model.presentMessage("SSH 端口必须是数字")
            return
        }

        _ = await model.saveTunnel(
            draft,
            password: password.isEmpty ? nil : password,
            isNew: context.isNew
        )
    }
}
