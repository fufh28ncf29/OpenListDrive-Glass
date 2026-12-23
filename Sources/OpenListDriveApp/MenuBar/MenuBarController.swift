import AppKit
import OpenListCore
import OpenListService
import SwiftUI

/// Native macOS Menu Bar Control Center (`NSStatusItem` + `NSPopover`) modeled after
/// Dropbox, OneDrive, and iCloud Drive for macOS.
@MainActor
public final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let coordinator: AppCoordinator
    private let onOpenMainWindow: () -> Void
    private let onOpenSettings: () -> Void
    private let onQuitApp: () -> Void

    public init(
        coordinator: AppCoordinator,
        onOpenMainWindow: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuitApp: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenSettings = onOpenSettings
        self.onQuitApp = onQuitApp

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "icloud.and.arrow.up", accessibilityDescription: "OpenList Drive")
            button.image?.isTemplate = true
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        popover.contentSize = NSSize(width: 368, height: 500)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(
                coordinator: coordinator,
                onOpenMainWindow: { [weak self] in
                    self?.popover.performClose(nil)
                    onOpenMainWindow()
                },
                onOpenSettings: { [weak self] in
                    self?.popover.performClose(nil)
                    onOpenSettings()
                },
                onQuitApp: onQuitApp
            )
        )
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            Task { await coordinator.refreshLocalMetadataSnapshots() }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

struct MenuBarPopoverView: View {
    @Bindable var coordinator: AppCoordinator
    let onOpenMainWindow: () -> Void
    let onOpenSettings: () -> Void
    let onQuitApp: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header: Brand + Sync Status + Quick Pause/Refresh
            HStack(spacing: 10) {
                Image(systemName: coordinator.syncStatus.symbolName)
                    .font(.title2)
                    .foregroundStyle(coordinator.syncStatus.statusColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenList Drive")
                        .font(.headline)
                    Text(coordinator.syncStatus.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await coordinator.togglePauseSync() }
                } label: {
                    Image(systemName: coordinator.syncStatus == .pausedByUser ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.borderless)
                .help(coordinator.syncStatus == .pausedByUser ? "恢复同步" : "暂停同步")

                Button {
                    Task { await coordinator.triggerManualSyncAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("立即刷新同步")
            }
            .padding(14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Alerts: Unhandled Errors / Auth Expiry / Conflicts
                    if coordinator.unresolvedConflictCount > 0 || coordinator.syncStatus == .pausedAuthExpired || coordinator.syncStatus == .pausedMassDeleteGuard {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                if coordinator.syncStatus == .pausedAuthExpired {
                                    Text("站点认证已失效，同步已暂停")
                                        .font(.caption.weight(.semibold))
                                } else if coordinator.syncStatus == .pausedMassDeleteGuard {
                                    Text("检测到批量删除，等待人工确认")
                                        .font(.caption.weight(.semibold))
                                } else {
                                    Text("\(coordinator.unresolvedConflictCount) 个文件冲突待处理")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            Spacer()
                            if coordinator.syncStatus == .pausedAuthExpired {
                                Button("重试") {
                                    Task { await coordinator.reconnectAllSitesAndResumeSync() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                            } else {
                                Button("查看") {
                                    coordinator.selectedSection = .syncAndConflicts
                                    onOpenMainWindow()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(10)
                        .adaptiveGlassSurface(cornerRadius: 12, tint: .orange.opacity(0.16))
                    }

                    // Live Speeds & Cache Summary
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(Formatters.speed(coordinator.uploadSpeedBps), systemImage: "arrow.up")
                                .font(.caption.monospacedDigit())
                            Label(Formatters.speed(coordinator.downloadSpeedBps), systemImage: "arrow.down")
                                .font(.caption.monospacedDigit())
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("本地缓存")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(Formatters.byteCount(coordinator.cacheUsageBytes))
                                .font(.caption.weight(.medium).monospacedDigit())
                        }
                    }
                    .padding(10)
                    .adaptiveGlassSurface(cornerRadius: 10)

                    // Local OpenList Service Control
                    HStack {
                        Circle()
                            .fill(coordinator.localServiceState == .running ? Color.green : (coordinator.localServiceState == .failed ? Color.red : Color.secondary))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("本地 OpenList 服务")
                                .font(.subheadline.weight(.medium))
                            Text("\(coordinator.localServiceState.displayName) · 端口 \(coordinator.settings.localOpenListPort)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if coordinator.localServiceState == .running {
                            Button("停止") { Task { await coordinator.stopLocalOpenList() } }
                                .controlSize(.small)
                        } else {
                            Button("启动") { Task { await coordinator.startLocalOpenList() } }
                                .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .adaptiveGlassSurface(cornerRadius: 10)

                    // Cloud Storages Summary
                    let totalStorages = coordinator.storagesBySite.values.reduce(0) { $0 + $1.count }
                    HStack {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .foregroundStyle(.secondary)
                        Text("已连接 \(coordinator.sites.filter { $0.authState == .authenticated }.count)/\(coordinator.sites.count) 站点 · \(totalStorages) 个云端存储")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    // Active Transfers
                    let active = coordinator.transfers.filter { $0.state == .running || $0.state == .queued || $0.state == .verifying }
                    if !active.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("正在传输 (\(active.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(active.prefix(3)) { task in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(task.fileName)
                                            .font(.caption)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(Int(task.progress * 100))%")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    ProgressView(value: task.progress)
                                        .progressViewStyle(.linear)
                                }
                            }
                        }
                    }

                    // Recent Sync Activity
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近活动")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if coordinator.auditLogs.isEmpty {
                            Text("暂无最近同步记录")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(coordinator.auditLogs.prefix(4)) { entry in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: entry.outcome == "success" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(entry.outcome == "success" ? .green : .orange)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.detail)
                                            .font(.caption)
                                            .lineLimit(1)
                                        Text("\(entry.category) · \(Formatters.dateTime(entry.timestamp))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }

            Divider()

            // Quick Actions Footer (clearly distinguishing window close, sync stop, service stop, and full exit)
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Button {
                        coordinator.openPrimaryDriveInFinder()
                    } label: {
                        Label("打开访达目录", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)

                    Button {
                        onOpenMainWindow()
                    } label: {
                        Label("打开主应用", systemImage: "macwindow")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)
                }

                HStack {
                    if let site = coordinator.selectedSite {
                        Button("WebDAV 挂载") { Task { await coordinator.mountSiteInFinderWebDAV(site) } }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                    Button("OpenList 后台") { coordinator.openWebAdmin() }
                        .buttonStyle(.link)
                        .font(.caption)
                    Spacer()
                    Button("设置…") { onOpenSettings() }
                        .buttonStyle(.link)
                        .font(.caption)
                    Menu {
                        Button("暂停同步引擎") { Task { await coordinator.togglePauseSync() } }
                        Button("仅停止本地 OpenList 服务") { Task { await coordinator.stopLocalOpenList() } }
                        Divider()
                        Button("完全退出 OpenList Drive", role: .destructive) { onQuitApp() }
                    } label: {
                        Text("退出选项")
                            .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            .padding(12)
        }
        .frame(width: 368)
    }
}
