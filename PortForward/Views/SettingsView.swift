import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    private var launchAtLogin: Binding<Bool> {
        Binding(
            get: { model.launchAtLoginStatus == .enabled },
            set: { model.setLaunchAtLogin($0) }
        )
    }

    var body: some View {
        Form {
            Section("启动") {
                Toggle("登录时打开 Port Forward", isOn: launchAtLogin)
                if model.launchAtLoginStatus == .requiresApproval {
                    Text("请在“系统设置 → 通用 → 登录项”中允许 Port Forward。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("数据") {
                LabeledContent("配置与日志目录") {
                    Text(model.dataDirectoryPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 250)
        .onAppear {
            model.refreshLaunchAtLoginStatus()
        }
    }
}
