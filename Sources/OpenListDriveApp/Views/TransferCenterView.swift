import AppKit
import OpenListCore
import SwiftUI

struct TransferCenterView: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var filter: TransferFilter = .all

    enum TransferFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case active = "进行中"
        case completed = "已完成"
        case failed = "失败"
        var id: String { rawValue }
    }

    private var filteredTransfers: [TransferTaskRecord] {
        switch filter {
        case .all: return coordinator.transfers
        case .active: return coordinator.transfers.filter { $0.state == .running || $0.state == .queued || $0.state == .verifying || $0.state == .paused }
        case .completed: return coordinator.transfers.filter { $0.state == .completed }
        case .failed: return coordinator.transfers.filter { $0.state == .failed }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GlassHeroHeader(
                    icon: "arrow.up.arrow.down.circle.fill",
                    iconColor: .accentColor,
                    title: "传输中心",
                    subtitle: "上传 \(Formatters.speed(coordinator.uploadSpeedBps)) · 下载 \(Formatters.speed(coordinator.downloadSpeedBps)) · 下载目录 \(coordinator.settings.defaultDownloadDirectory)"
                ) {
                    AdaptiveGlassCluster(spacing: 8) {
                        HStack(spacing: 8) {
                            Button("暂停全部") {
                                Task { await coordinator.transferEngine?.pauseAll() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("继续全部") {
                                Task { await coordinator.transferEngine?.resumeAll() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if coordinator.transfers.contains(where: { $0.state == .failed }) {
                                Button("重试失败") {
                                    Task { await coordinator.transferEngine?.retryAllFailed() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                            }

                            Button("打开下载目录") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: coordinator.settings.defaultDownloadDirectory))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 12) {
                    Picker("筛选", selection: $filter) {
                        ForEach(TransferFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)

                    Spacer()

                    Button("清除已完成") {
                        Task { await coordinator.transferEngine?.clearFinishedHistory() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if filteredTransfers.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("暂无传输任务")
                            .font(.headline)
                        Text("支持批量上传下载、文件夹递归传输、并发限速、HTTP Range 断点续传与重启自动恢复队列。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .adaptiveGlassSurface(cornerRadius: 16)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredTransfers) { task in
                            TransferRowView(task: task, coordinator: coordinator)
                                .padding(14)
                                .adaptiveGlassSurface(cornerRadius: 15)
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle("传输中心")
    }
}

struct TransferRowView: View {
    let task: TransferTaskRecord
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(nsImage: NativeFinderIconProvider.icon(forName: task.fileName, isDir: false))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(task.fileName)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        StatusBadge(task.kind.displayName, color: .secondary)
                        StatusBadge(task.state.displayName, color: stateColor)
                    }
                    Text("\(task.sourcePath)  →  \(task.destinationPath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()
                actionButtons
            }

            if task.state == .running || task.state == .verifying || task.state == .paused {
                ProgressView(value: task.progress)
                    .progressViewStyle(.linear)
                    .tint(stateColor)
            }

            HStack(spacing: 14) {
                Text("\(Formatters.byteCount(task.completedBytes)) / \(Formatters.byteCount(task.totalBytes))")
                if task.state == .running {
                    Text(Formatters.speed(task.bytesPerSecond))
                    Text("剩余 \(Formatters.eta(task.estimatedSecondsRemaining))")
                }
                if let err = task.errorMessage, !err.isEmpty {
                    Text(err)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
                Spacer()
                Text(Formatters.dateTime(task.updatedAt))
                    .foregroundStyle(.tertiary)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if task.state == .running || task.state == .queued {
            Button("暂停") { Task { await coordinator.transferEngine?.pauseTask(id: task.id) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("取消") { Task { await coordinator.transferEngine?.cancelTask(id: task.id) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else if task.state == .paused || task.state == .failed {
            Button(task.state == .failed ? "重试" : "继续") {
                Task { await coordinator.transferEngine?.resumeTask(id: task.id) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("取消") { Task { await coordinator.transferEngine?.cancelTask(id: task.id) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else if task.state == .completed && task.kind == .download {
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: task.destinationPath)])
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var stateColor: Color {
        switch task.state {
        case .completed: return .green
        case .running, .verifying: return .accentColor
        case .queued, .paused: return .secondary
        case .failed: return .red
        case .cancelled: return .orange
        }
    }
}
