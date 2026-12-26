import SwiftUI
import UIKit

// MARK: - Cloud Destination Folder Picker Sheet (for Copy / Move across drives!)

struct CloudFolderPickerSheet: View {
    let drive: Drive
    let title: String
    let initialPath: String
    let blockedSourceDirs: [String]
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath: String
    @State private var folders: [Entry] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""

    init(
        drive: Drive,
        title: String,
        initialPath: String,
        blockedSourceDirs: [String] = [],
        onSelect: @escaping (String) -> Void
    ) {
        self.drive = drive
        self.title = title
        self.initialPath = initialPath
        self.blockedSourceDirs = blockedSourceDirs
        self.onSelect = onSelect
        _currentPath = State(initialValue: initialPath)
    }

    private func isBlocked(_ candidate: String) -> Bool {
        blockedSourceDirs.contains { blocked in
            candidate == blocked || candidate.hasPrefix(blocked + "/")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("当前位置") {
                    Text(currentPath).font(.caption.monospaced())
                    if currentPath != "/" {
                        Button {
                            let parent = (currentPath as NSString).deletingLastPathComponent
                            currentPath = parent.isEmpty ? "/" : parent
                        } label: {
                            Label("返回上一级", systemImage: "arrow.up.left")
                        }
                    }
                    Button {
                        showNewFolderAlert = true
                    } label: {
                        Label("在此新建文件夹", systemImage: "folder.badge.plus")
                    }
                }
                Section("选择子目录或网盘") {
                    if isLoading {
                        HStack { ProgressView(); Text("正在加载目录...").foregroundStyle(.secondary) }
                    } else if let errorText {
                        Text(errorText).font(.caption).foregroundStyle(.red)
                    } else if folders.isEmpty {
                        Text("此目录下无子文件夹").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(folders) { dir in
                            let blocked = isBlocked(dir.id)
                            Button {
                                if !blocked { currentPath = dir.id }
                            } label: {
                                Label(blocked ? "\(dir.name)（不可移入）" : dir.name, systemImage: "folder.fill")
                                    .foregroundStyle(blocked ? .secondary : .primary)
                            }
                            .disabled(blocked)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("选定此处") {
                        onSelect(currentPath)
                        dismiss()
                    }
                    .disabled(isBlocked(currentPath))
                }
            }
            .alert("新建文件夹", isPresented: $showNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) { newFolderName = "" }
                Button("创建") {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newFolderName = ""
                    guard !name.isEmpty else { return }
                    let target = currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
                    Task {
                        do {
                            try await drive.makeDirectory(path: target)
                            currentPath = target
                        } catch {
                            errorText = "新建文件夹失败：\(error.localizedDescription)"
                        }
                    }
                }
            }
            .task(id: currentPath) {
                isLoading = true
                errorText = nil
                do {
                    let page = try await drive.list(currentPath, page: 1, refresh: false)
                    folders = (page.content ?? []).filter(\.is_dir).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                } catch {
                    errorText = error.localizedDescription
                }
                isLoading = false
            }
        }
    }
}
