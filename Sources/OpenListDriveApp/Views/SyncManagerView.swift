import AppKit
import OpenListCore
import SwiftUI

struct SyncManagerView: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var showAddTaskSheet = false
    @ViewState private var presetTemplate: SyncTaskPreset?

    private var statusSubtitle: String {
        switch coordinator.syncStatus {
        case .idle:
            if coordinator.folderSyncTasks.isEmpty {
                return "同步引擎已就绪 · 添加本地文件夹即可自动与云盘双向同步"
            }
            return "正在实时监听 \(coordinator.folderSyncTasks.filter(\.enabled).count) 个本地目录，全部文件已同步"
        case .syncing:
            return "正在检测本地与云端变更并执行安全增量同步…"
        case .pausedByUser:
            return "已手动暂停同步，点击右侧「恢复同步」继续"
        case .pausedAuthExpired:
            return "检测到站点登录状态异常，点击右侧按钮立即重新连接并恢复同步"
        case .pausedMassDeleteGuard:
            return "已拦截超出安全阈值的批量删除，请确认后再继续"
        case .offline:
            return "网络连接不可用，恢复联网后将自动续传与同步"
        case .error:
            return "同步过程中遇到异常，请检查站点状态或重试"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Liquid Glass Hero Status Header
                GlassHeroHeader(
                    icon: coordinator.syncStatus.symbolName,
                    iconColor: coordinator.syncStatus.statusColor,
                    title: "同步状态：\(coordinator.syncStatus.displayName)",
                    subtitle: statusSubtitle
                ) {
                    AdaptiveGlassCluster(spacing: 8) {
                        HStack(spacing: 8) {
                            if coordinator.syncStatus == .pausedAuthExpired {
                                Button {
                                    Task { await coordinator.reconnectAllSitesAndResumeSync() }
                                } label: {
                                    Label("重新认证并恢复", systemImage: "arrow.clockwise.circle.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                            } else {
                                Button(coordinator.syncStatus == .pausedByUser ? "恢复同步" : "暂停同步") {
                                    Task { await coordinator.togglePauseSync() }
                                }
                                .buttonStyle(.bordered)

                                Button("立即同步") {
                                    Task { await coordinator.triggerManualSyncAll() }
                                }
                                .buttonStyle(.borderedProminent)
                            }

                            Button {
                                presetTemplate = nil
                                showAddTaskSheet = true
                            } label: {
                                Label("新建任务", systemImage: "plus")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                // Quick Scenario Presets
                VStack(alignment: .leading, spacing: 10) {
                    Text("常用同步模板")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(SyncTaskPreset.defaults) { preset in
                                Button {
                                    presetTemplate = preset
                                    showAddTaskSheet = true
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(nsImage: NativeFinderIconProvider.folderIcon())
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 30, height: 30)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(preset.title)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text(preset.direction.displayName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .adaptiveGlassSurface(cornerRadius: 14, interactive: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                // Mass-Delete Safety Guard Alert Banner
                if coordinator.syncStatus == .pausedMassDeleteGuard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("已触发大规模删除安全保护", systemImage: "exclamationmark.shield.fill")
                            .font(.headline)
                            .foregroundStyle(.orange)
                        Text("系统检测到单次同步中存在超过安全阈值的批量删除操作，为防止因误删或远端异常导致数据丢失，已自动挂起删除。")
                            .font(.callout)
                        HStack {
                            ForEach(coordinator.folderSyncTasks) { task in
                                Button("确认并继续「\(task.name)」") {
                                    Task { await coordinator.approveMassDeletion(for: task.id) }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(16)
                    .adaptiveGlassSurface(cornerRadius: 16, tint: .orange.opacity(0.18))
                }

                // Standalone Folder Sync Tasks
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("目录同步任务")
                            .font(.headline)
                        StatusBadge("\(coordinator.folderSyncTasks.count)", color: .secondary)
                        Spacer()
                    }

                    if coordinator.folderSyncTasks.isEmpty {
                        VStack(spacing: 12) {
                            Image(nsImage: NativeFinderIconProvider.folderIcon())
                                .resizable()
                                .scaledToFit()
                                .frame(width: 64, height: 64)
                                .shadow(color: .black.opacity(0.10), radius: 8, x: 0, y: 4)
                            Text("尚未配置同步目录")
                                .font(.headline)
                            Text("选择上方模板或点击「新建任务」，将文稿、图片、下载等任意本地目录与云盘关联。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                        .adaptiveGlassSurface(cornerRadius: 16)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(coordinator.folderSyncTasks) { task in
                                let isRunning = coordinator.runningSyncTaskIDs.contains(task.id)
                                HStack(spacing: 14) {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(nsImage: NativeFinderIconProvider.folderIcon())
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 44, height: 44)
                                            .opacity(task.enabled ? 1.0 : 0.5)
                                        if isRunning {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .padding(3)
                                                .background(.ultraThinMaterial, in: Circle())
                                        }
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            Text(task.name).font(.body.weight(.semibold))
                                            StatusBadge(task.direction.displayName, color: task.enabled ? .accentColor : .secondary)
                                            if isRunning {
                                                StatusBadge("同步中", color: .blue)
                                            } else if !task.enabled {
                                                StatusBadge("已停用", color: .secondary)
                                            }
                                        }
                                        Text("本地: \(task.localFolderPath)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Text("云端: \(task.remoteFolderPath)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Text(task.lastStatus)
                                            .font(.caption)
                                            .foregroundStyle(
                                                task.lastStatus.contains("失败") || task.lastStatus.contains("失效") || task.lastStatus.contains("无效") || task.lastStatus.contains("未连接")
                                                    ? Color.orange
                                                    : Color.secondary
                                            )
                                            .lineLimit(2)
                                    }

                                    Spacer()

                                    HStack(spacing: 6) {
                                        Button(task.enabled ? "停用" : "启用") {
                                            Task { await coordinator.toggleFolderSyncTaskEnabled(task) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)

                                        Button("访达中打开") {
                                            NSWorkspace.shared.open(URL(fileURLWithPath: task.localFolderPath))
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)

                                        Button {
                                            Task { await coordinator.runFolderSyncNow(task) }
                                        } label: {
                                            if isRunning {
                                                Text("同步中…")
                                            } else {
                                                Text("立即同步")
                                            }
                                        }
                                        .disabled(isRunning)
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)

                                        Button(role: .destructive) {
                                            Task { await coordinator.removeFolderSyncTask(task) }
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .help("移除同步任务")
                                    }
                                }
                                .padding(14)
                                .adaptiveGlassSurface(cornerRadius: 15)
                            }
                        }
                    }
                }

                // Conflicts Section
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("文件冲突保护")
                            .font(.headline)
                        if !coordinator.conflicts.isEmpty {
                            StatusBadge("\(coordinator.conflicts.count) 项待处理", color: .orange)
                        }
                        Spacer()
                    }

                    if coordinator.conflicts.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(.green)
                            Text("当前无文件冲突。发生并发修改时，系统会自动保留冲突副本，绝不静默覆盖。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .adaptiveGlassSurface(cornerRadius: 14)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(coordinator.conflicts) { conflict in
                                HStack(spacing: 12) {
                                    Image(systemName: "doc.on.doc.fill")
                                        .font(.title3)
                                        .foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(conflict.originalPath).font(.callout.weight(.medium))
                                        Text("冲突副本: \(conflict.conflictCopyPath)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("\(conflict.reason) · \(Formatters.dateTime(conflict.detectedAt))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer()
                                    Button("在访达中显示") {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: conflict.conflictCopyPath)])
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("标记已解决") {
                                        Task { await coordinator.resolveConflict(conflict) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                                .padding(14)
                                .adaptiveGlassSurface(cornerRadius: 14, tint: .orange.opacity(0.14))
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle("本地目录同步")
        .sheet(isPresented: $showAddTaskSheet) {
            AddFolderSyncTaskSheet(coordinator: coordinator, preset: presetTemplate)
        }
    }
}

struct SyncTaskPreset: Identifiable {
    let id = UUID()
    let title: String
    let localSubpath: String
    let remotePath: String
    let direction: FolderSyncTask.SyncDirection

    static let defaults: [SyncTaskPreset] = [
        SyncTaskPreset(title: "文稿 · 双向同步", localSubpath: "Documents", remotePath: "/Documents", direction: .bidirectional),
        SyncTaskPreset(title: "下载 · 单向上传", localSubpath: "Downloads", remotePath: "/Downloads", direction: .uploadOnly),
        SyncTaskPreset(title: "图片 · 自动备份", localSubpath: "Pictures", remotePath: "/Photos", direction: .autoBackup),
        SyncTaskPreset(title: "电影 · 单向下载", localSubpath: "Movies", remotePath: "/Movies", direction: .downloadOnly),
        SyncTaskPreset(title: "加密工作资料", localSubpath: "Documents/Work", remotePath: "/crypt/Documents", direction: .bidirectional)
    ]
}

struct AddFolderSyncTaskSheet: View {
    @Bindable var coordinator: AppCoordinator
    let preset: SyncTaskPreset?
    @Environment(\.dismiss) private var dismiss

    @ViewState private var name = ""
    @ViewState private var siteID: UUID?
    @ViewState private var selectedMountPrefix = ""
    @ViewState private var localPath = ""
    @ViewState private var remotePath = "/Documents"
    @ViewState private var direction: FolderSyncTask.SyncDirection = .bidirectional
    @ViewState private var selectiveText = ""
    @ViewState private var ignoreRulesText = IgnoreRuleMatcher.defaultPatterns.joined(separator: "\n")
    @ViewState private var validationError: String?

    private var availableMounts: [StorageMountInfo] {
        guard let sid = siteID ?? coordinator.selectedSiteID ?? coordinator.sites.first(where: { !$0.isWebDAV })?.id else {
            return []
        }
        return (coordinator.storagesBySite[sid] ?? []).filter { !$0.disabled }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建本地目录同步任务")
                .font(.title3.weight(.semibold))

            Form {
                TextField("任务名称", text: $name)
                Picker("目标 OpenList 站点", selection: $siteID) {
                    ForEach(coordinator.sites.filter { !$0.isWebDAV }) { site in
                        Text(site.name).tag(Optional(site.id))
                    }
                }
                if !availableMounts.isEmpty {
                    Picker("快捷填入云盘挂载路径", selection: $selectedMountPrefix) {
                        Text("手动输入完整路径").tag("")
                        ForEach(availableMounts) { mount in
                            Text("\(mount.mountPath) (\(mount.driver))").tag(mount.mountPath)
                        }
                    }
                    .onChange(of: selectedMountPrefix) { _, newPrefix in
                        guard !newPrefix.isEmpty else { return }
                        let sub = preset?.remotePath ?? ("/" + (name.isEmpty ? "Sync" : name))
                        remotePath = OpenListPath.joining(newPrefix, sub)
                    }
                }
                HStack {
                    TextField("本地目录路径", text: $localPath)
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            localPath = url.path
                            if name.isEmpty { name = url.lastPathComponent }
                        }
                    }
                }
                TextField("云端目标路径（须位于已挂载存储下，如 /local/Documents）", text: $remotePath)
                if availableMounts.isEmpty {
                    Text("提示：请先在「原生管理后台」挂载至少一个存储（如本地盘 / 天翼云盘 / 夸克），并确保云端路径以对应挂载路径开头。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Picker("同步方式", selection: $direction) {
                    ForEach(FolderSyncTask.SyncDirection.allCases, id: \.self) { dir in
                        Text(dir.displayName).tag(dir)
                    }
                }
                TextField("选择性同步子路径（逗号分隔，留空同步全部）", text: $selectiveText)
                VStack(alignment: .leading, spacing: 4) {
                    Text("排除规则（每行一条通配符）").font(.caption)
                    TextEditor(text: $ignoreRulesText).frame(height: 68).font(.caption.monospaced())
                }
            }
            .formStyle(.grouped)

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("创建并开始监控") {
                    guard !localPath.isEmpty else {
                        validationError = "请选择本地目录"
                        return
                    }
                    let existingPaths = coordinator.folderSyncTasks.map(\.localFolderPath)
                    let check = LocalSyncPathValidator.validatePath(localPath, existingTaskPaths: existingPaths)
                    guard check.valid else {
                        validationError = check.reason
                        return
                    }
                    guard let chosenSite = siteID ?? coordinator.selectedSiteID ?? coordinator.sites.first(where: { !$0.isWebDAV })?.id else {
                        validationError = "请先配置至少一个 OpenList 站点"
                        return
                    }
                    let subpaths = selectiveText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let ignores = ignoreRulesText
                        .split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }

                    let task = FolderSyncTask(
                        siteID: chosenSite,
                        name: name.isEmpty ? URL(fileURLWithPath: localPath).lastPathComponent : name,
                        localFolderPath: localPath,
                        remoteFolderPath: remotePath,
                        direction: direction,
                        selectiveSubpaths: subpaths,
                        ignorePatterns: ignores.isEmpty ? IgnoreRuleMatcher.defaultPatterns : ignores,
                        pollIntervalSeconds: coordinator.settings.syncIntervalSeconds
                    )
                    Task { await coordinator.addFolderSyncTask(task) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            siteID = coordinator.selectedSiteID ?? coordinator.sites.first(where: { !$0.isWebDAV })?.id
            let defaultMount = availableMounts.first?.mountPath ?? ""
            selectedMountPrefix = defaultMount
            if let preset {
                name = preset.title
                localPath = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(preset.localSubpath).path
                remotePath = defaultMount.isEmpty ? preset.remotePath : OpenListPath.joining(defaultMount, preset.remotePath)
                direction = preset.direction
            } else if !defaultMount.isEmpty {
                remotePath = OpenListPath.joining(defaultMount, "Sync")
            }
        }
    }
}
