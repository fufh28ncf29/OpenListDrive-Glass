import AppKit
import OpenListCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()
    private var menuBarController: MenuBarController?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        menuBarController = MenuBarController(
            coordinator: coordinator,
            onOpenMainWindow: { [weak self] in
                self?.showMainWindow()
            },
            onOpenSettings: { [weak self] in
                self?.openSettingsWindow()
            },
            onQuitApp: { [weak self] in
                self?.quitCompletely()
            }
        )

        Task {
            await coordinator.bootstrap()
            coordinator.applyTheme()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !coordinator.settings.keepRunningWhenWindowClosed
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let engine = coordinator.syncEngine {
            Task { await engine.stopAllWatchers() }
        }
        Task { await coordinator.unmountAllRcloneMounts() }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.isVisible || $0.title == "OpenList Drive" }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OpenList Drive 设置"
        win.center()
        win.isReleasedWhenClosed = false
        win.contentViewController = NSHostingController(rootView: SettingsView(coordinator: coordinator))
        win.makeKeyAndOrderFront(nil)
        self.settingsWindow = win
    }

    func quitCompletely() {
        Task {
            await coordinator.syncEngine?.stopAllWatchers()
            await coordinator.unmountAllRcloneMounts()
            await coordinator.stopLocalOpenList()
            NSApp.terminate(nil)
        }
    }
}

@main
struct OpenListDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("OpenList Drive", id: "main") {
            MainWindowView(
                coordinator: appDelegate.coordinator,
                onOpenSettings: { appDelegate.openSettingsWindow() }
            )
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1180, height: 740)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    appDelegate.openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("在访达中打开云盘 / 同步目录") {
                    appDelegate.coordinator.openPrimaryDriveInFinder()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button("使用 rclone 极速挂载当前站点到访达") {
                    if let site = appDelegate.coordinator.selectedSite {
                        Task { await appDelegate.coordinator.mountSiteWithRclone(site) }
                    }
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Button("通过原生 WebDAV 挂载当前站点到访达") {
                    if let site = appDelegate.coordinator.selectedSite {
                        Task { await appDelegate.coordinator.mountSiteInFinderWebDAV(site) }
                    }
                }

                Button("立即同步全部任务") {
                    Task { await appDelegate.coordinator.triggerManualSyncAll() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
    }
}
