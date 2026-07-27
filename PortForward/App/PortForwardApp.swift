import AppKit
import SwiftUI

@MainActor
enum ApplicationPresentation {
    static func revealInDock() {
        NSApp.setActivationPolicy(.regular)
    }

    static func activate() {
        NSApp.activate(ignoringOtherApps: true)
    }

    static func openSettings() {
        revealInDock()
        // OpenSettingsAction 仅支持 macOS 14+；通过 responder chain 保持 macOS 13 兼容。
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        activate()
    }
}

@main
struct PortForwardApplication: App {
    @NSApplicationDelegateAdaptor(PortForwardAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.production()

    var body: some Scene {
        WindowGroup("Port Forward", id: "main") {
            MainView()
                .environmentObject(model)
                .frame(minWidth: 920, minHeight: 580)
                .task {
                    appDelegate.model = model
                    await model.load()
                }
                .alert(item: $model.presentedError) { error in
                    Alert(
                        title: Text("Port Forward"),
                        message: Text(error.message),
                        dismissButton: .default(Text("好"))
                    )
                }
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新增转发规则") {
                    model.presentNewTunnel()
                }
                .keyboardShortcut("n")
            }
            CommandMenu("隧道") {
                Button("全部启动") {
                    Task { await model.startAll() }
                }
                Button("全部停止") {
                    Task { await model.stopAll() }
                }
            }
        }

        MenuBarExtra {
            MenuBarContent()
                .environmentObject(model)
        } label: {
            Label(
                "\(model.runningCount)",
                systemImage: model.runningCount > 0
                    ? "point.3.connected.trianglepath.dotted"
                    : "point.3.filled.connected.trianglepath.dotted"
            )
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}

@MainActor
final class PortForwardAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var terminationInProgress = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        ApplicationPresentation.revealInDock()
        if !flag {
            sender.windows.first(where: \.canBecomeMain)?.makeKeyAndOrderFront(nil)
        }
        ApplicationPresentation.activate()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else {
            return .terminateNow
        }
        guard !terminationInProgress else {
            return .terminateLater
        }
        terminationInProgress = true
        Task {
            await model.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
    }

    @objc
    private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window.styleMask.contains(.titled)
        else {
            return
        }

        // willClose 发出时窗口仍可见，延迟到下一轮主线程再检查剩余窗口。
        DispatchQueue.main.async { [weak self] in
            self?.hideDockIfNoUserWindowRemains()
        }
    }

    private func hideDockIfNoUserWindowRemains() {
        guard !terminationInProgress else {
            return
        }

        let hasVisibleUserWindow = NSApp.windows.contains { window in
            window.isVisible
                && window.level == .normal
                && window.styleMask.contains(.titled)
        }
        if !hasVisibleUserWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
