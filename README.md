# Port Forward

`Port Forward` 是一个原生 macOS SSH 端口转发管理应用。它使用 Swift 6、SwiftUI 和 AppKit 构建，调用系统 `/usr/bin/ssh` 提供本地转发（`-L`）与远程转发（`-R`），不依赖第三方 Swift 包或 `sshpass`。

## 系统要求

- macOS 13 或更高版本
- Xcode 16 或更高版本
- 可用的 OpenSSH 客户端 `/usr/bin/ssh`

## 构建与运行

用 Xcode 打开 `PortForward.xcodeproj`，选择 `PortForward` Scheme 和 `My Mac` 目标后运行。工程默认使用 `Sign to Run Locally`，Bundle ID 为 `com.ts.port-forward`，App Sandbox 已关闭。

关闭最后一个主窗口或设置窗口后，应用会继续驻留顶部状态栏并从 Dock 隐藏，现有隧道不会中断。从状态栏选择“打开 Port Forward”或“设置…”会恢复窗口和 Dock 图标；只有选择“退出”才会停止全部隧道并结束应用。

命令行无签名 Debug 构建：

```bash
xcodebuild \
  -project PortForward.xcodeproj \
  -scheme PortForward \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/XcodeDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build
```

运行测试：

```bash
xcodebuild \
  -project PortForward.xcodeproj \
  -scheme PortForward \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/XcodeTestDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  test
```

也可以直接运行核心模块测试：

```bash
swift test --disable-sandbox
```

## 配置与数据

- 规则：`~/Library/Application Support/PortForward/tunnels.json`
- 日志：`~/Library/Application Support/PortForward/Logs/`
- 控制套接字与 AskPass Socket：`/tmp/pf-<uid>/`，目录权限为 `0700`
- 密码：macOS Keychain Generic Password 项，service 为 `com.ts.port-forward.tunnel-password`

配置目录权限为 `0700`，JSON 文件权限为 `0600`。密码不会写入 JSON、SSH 参数、环境变量或日志；密码模式通过一次性随机令牌和私有 Unix Socket 向内置 `PortForwardAskPass` 辅助程序提供凭据。

SSH 主机可以填写主机名、IPv4、IPv6 或 `~/.ssh/config` 中的别名。SSH 端口留空时由 OpenSSH 配置决定。密钥模式支持可选身份文件；加密私钥需要预先加入 SSH Agent。

## 手动验收清单

- 新建本地转发规则，确认本机监听端口可访问远端目标，并可正常停止。
- 新建远程转发规则，确认 SSH 服务端监听端口可访问本地目标。
- 分别验证 SSH Agent/身份文件认证与密码认证；在“钥匙串访问”中确认密码项存在，JSON 和日志中没有明文密码。
- 启动隧道后关闭主窗口，确认 Dock 图标隐藏、顶部状态栏仍显示运行数量且隧道继续工作。
- 从状态栏启停单条规则，并验证“全部停止”“设置…”和“打开 Port Forward”；重新打开窗口后确认 Dock 图标恢复。
- 开启规则自动启动后重启应用，确认该规则自动连接。
- 在设置中开启“登录时启动”，注销并重新登录后确认应用自动运行；验证完成后可关闭此选项。
- 模拟断网和恢复联网，确认重连计时在离线期间暂停并在网络恢复后继续。
- 强制结束应用后重新打开，确认可通过控制套接字接管仍存活的 SSH 隧道；通过应用正常退出时确认隧道全部停止。

## 安全边界

- 首次连接使用 `StrictHostKeyChecking=accept-new`，仍应核对写入 `known_hosts` 的服务器指纹。
- 密码提示只允许一次；连续快速失败三次后会暂停重连，必须手动重新启动。
- 首版仅支持 TCP `-L` 和 `-R`，不提供 SOCKS、Unix Socket 转发、跳板机图形化设置或独立守护服务。ProxyJump 等高级能力可以继续放在 `~/.ssh/config` 中。
- 本项目面向本机编译使用，未包含 Developer ID 公证、DMG 或 Mac App Store 分发配置。
