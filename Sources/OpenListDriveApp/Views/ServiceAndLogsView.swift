import AppKit
import OpenListCore
import OpenListService
import SwiftUI

struct ServiceAndLogsView: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var selectedTab: LogTab = .openlist
    @ViewState private var showResetPasswordAlert = false
    @ViewState private var newAdminPassword = ""
    @ViewState private var verboseLogging = DiagnosticLogger.shared.verboseEnabled
    @ViewState private var appDebugLines: [String] = DiagnosticLogger.shared.readRecentLines(maxLines: 400)

    enum LogTab: String, CaseIterable, Identifiable {
        case openlist = "OpenList 实时日志"
        case appDebug = "应用详细调试日志"
        case audit = "关键操作审计日志"
        case backups = "数据库备份与恢复"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 14) {
            GlassHeroHeader(
                icon: "server.rack",
                iconColor: coordinator.localServiceState == .running ? .green : (coordinator.localServiceState == .failed ? .red : .secondary),
                title: "内置 OpenList 本地服务端 · \(coordinator.localServiceState.displayName)",
                subtitle: "内核 \(coordinator.installedKernelVersion) · 监听 \(coordinator.settings.localOpenListAllowLAN ? "0.0.0.0 (局域网已开启)" : "127.0.0.1 (仅本机)"):\(coordinator.settings.localOpenListPort)"
            ) {
                AdaptiveGlassCluster(spacing: 8) {
                    HStack(spacing: 8) {
                        if coordinator.localServiceState == .running {
                            Button("复制密码") {
                                if let pwd = coordinator.currentLocalAdminPassword() {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(pwd, forType: .string)
                                    coordinator.bannerInfo = "已复制本地管理员账号 admin 的密码到剪贴板"
                                } else {
                                    showResetPasswordAlert = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("重设密码") { showResetPasswordAlert = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                            Button("管理后台") { coordinator.openWebAdmin() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                            Button("重启") { Task { await coordinator.restartLocalOpenList() } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                            Button("停止", role: .destructive) { Task { await coordinator.stopLocalOpenList() } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        } else {
                            Button("重设密码") { showResetPasswordAlert = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                            Button("启动本地服务") { Task { await coordinator.startLocalOpenList() } }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            HStack {
                Picker("视图", selection: $selectedTab) {
                    ForEach(LogTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 560)

                Spacer()

                Toggle("详细日志", isOn: $verboseLogging)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: verboseLogging) { _, next in
                        DiagnosticLogger.shared.verboseEnabled = next
                    }

                Button("导出诊断包") {
                    if let url = DiagnosticLogger.shared.exportDiagnosticReport(extraContext: "OpenListState=\(coordinator.localServiceState.displayName) Port=\(coordinator.settings.localOpenListPort)") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        coordinator.bannerInfo = "已导出详细诊断日志至桌面：\(url.lastPathComponent)"
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if selectedTab == .backups {
                    Button("立即备份数据库") {
                        coordinator.createLocalDatabaseBackup(reason: "manual")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        appDebugLines = DiagnosticLogger.shared.readRecentLines(maxLines: 400)
                        Task { await coordinator.refreshLocalMetadataSnapshots() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 20)

            Group {
                switch selectedTab {
                case .openlist:
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if coordinator.localServiceLogs.isEmpty {
                                Text("本地 OpenList 服务尚未产生日志输出。")
                                    .foregroundStyle(.secondary)
                                    .padding(16)
                            } else {
                                ForEach(Array(coordinator.localServiceLogs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(14)
                    }
                    .adaptiveGlassSurface(cornerRadius: 16)

                case .appDebug:
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if appDebugLines.isEmpty {
                                Text("暂无应用调试日志。")
                                    .foregroundStyle(.secondary)
                                    .padding(16)
                            } else {
                                ForEach(Array(appDebugLines.reversed().enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(14)
                    }
                    .adaptiveGlassSurface(cornerRadius: 16)
                    .onAppear { appDebugLines = DiagnosticLogger.shared.readRecentLines(maxLines: 400) }

                case .audit:
                    Table(coordinator.auditLogs) {
                        TableColumn("时间") { entry in
                            Text(Formatters.dateTime(entry.timestamp)).font(.caption)
                        }.width(135)
                        TableColumn("模块") { entry in
                            Text(entry.category).font(.caption)
                        }.width(90)
                        TableColumn("操作") { entry in
                            Text(entry.action).font(.caption)
                        }.width(115)
                        TableColumn("结果") { entry in
                            StatusBadge(entry.outcome, color: entry.outcome == "success" ? .green : .orange)
                        }.width(82)
                        TableColumn("详情") { entry in
                            Text("\(entry.targetPath) — \(entry.detail)")
                                .font(.caption)
                                .lineLimit(1)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                case .backups:
                    ScrollView {
                        if coordinator.databaseBackups.isEmpty {
                            ContentUnavailableView("暂无备份", systemImage: "archivebox", description: Text("点击右上角“立即备份数据库”或升级内核时会自动创建数据库快照。"))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                                .adaptiveGlassSurface(cornerRadius: 16)
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(coordinator.databaseBackups) { backup in
                                    HStack {
                                        Image(systemName: "archivebox.fill")
                                            .font(.title3)
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(backup.folderURL.lastPathComponent)
                                                .font(.body.weight(.medium))
                                            Text("原因: \(backup.reason) · 大小: \(Formatters.byteCount(backup.sizeBytes)) · \(Formatters.dateTime(backup.createdAt))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Button("在访达中显示") {
                                            NSWorkspace.shared.activateFileViewerSelecting([backup.folderURL])
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        Button("恢复此备份") {
                                            Task { await coordinator.restoreLocalDatabaseBackup(backup) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                    .padding(14)
                                    .adaptiveGlassSurface(cornerRadius: 14)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .navigationTitle("本地 OpenList 服务")
        .alert("重设本地 OpenList 管理员密码", isPresented: $showResetPasswordAlert) {
            SecureField("输入新的 admin 密码", text: $newAdminPassword)
            Button("取消", role: .cancel) { newAdminPassword = "" }
            Button("确定重设") {
                let pwd = newAdminPassword
                newAdminPassword = ""
                Task { await coordinator.resetLocalAdminPassword(pwd) }
            }
        } message: {
            Text("用户名固定为 admin。重设后将同步更新本地 OpenList 数据库并自动重新登录。")
        }
    }
}
