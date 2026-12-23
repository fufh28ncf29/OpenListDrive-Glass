import OpenListCore
import SwiftUI

struct OnboardingWizardView: View {
    @Bindable var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedMode: OperationMode = .hybrid
    @ViewState private var localAdminPassword = ""
    @ViewState private var remoteName = "远程 NAS OpenList"
    @ViewState private var remoteURL = "https://"
    @ViewState private var remoteUser = "admin"
    @ViewState private var remotePassword = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.24), Color.accentColor.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 54, height: 54)
                    Image(systemName: "icloud.and.arrow.up.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("欢迎使用 OpenList Drive")
                        .font(.title2.weight(.bold))
                    Text("原生 macOS 云存储与同步客户端 · Apple Liquid Glass 设计")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Picker("选择工作模式", selection: $selectedMode) {
                ForEach(OperationMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(selectedMode.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            if selectedMode == .localServer || selectedMode == .hybrid {
                GroupBox("本地 OpenList 服务端（默认仅监听 127.0.0.1）") {
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("设置本地管理员密码（留空使用现有配置）", text: $localAdminPassword)
                            .textFieldStyle(.roundedBorder)
                        Text("内置 OpenList \(coordinator.installedKernelVersion)，无需安装 Docker、Go 或 macFUSE。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                }
            }

            if selectedMode == .remoteClient || selectedMode == .hybrid {
                GroupBox("连接远程 OpenList 实例（可选）") {
                    VStack(spacing: 8) {
                        TextField("站点名称", text: $remoteName).textFieldStyle(.roundedBorder)
                        TextField("服务端 URL (如 https://pan.example.com)", text: $remoteURL).textFieldStyle(.roundedBorder)
                        HStack {
                            TextField("用户名", text: $remoteUser).textFieldStyle(.roundedBorder)
                            SecureField("密码", text: $remotePassword).textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(6)
                }
            }

            HStack {
                Spacer()
                Button("跳过") {
                    coordinator.settings.hasCompletedOnboarding = true
                    Task { await coordinator.saveSettings() }
                    dismiss()
                }
                Button("完成并开始使用") {
                    finishOnboarding()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func finishOnboarding() {
        coordinator.settings.operationMode = selectedMode
        coordinator.settings.hasCompletedOnboarding = true
        Task {
            await coordinator.saveSettings()
            if selectedMode == .localServer || selectedMode == .hybrid {
                let pwd = localAdminPassword.isEmpty ? nil : localAdminPassword
                await coordinator.startLocalOpenList(initialPassword: pwd)
                if let local = coordinator.sites.first(where: { $0.isLocal }), let pwd {
                    await coordinator.addOrUpdateSite(local, password: pwd)
                }
            }
            if (selectedMode == .remoteClient || selectedMode == .hybrid),
               remoteURL.count > 10, URL(string: remoteURL) != nil {
                let remote = SiteProfile(
                    name: remoteName.isEmpty ? "远程站点" : remoteName,
                    baseURLString: remoteURL,
                    isLocal: false,
                    username: remoteUser
                )
                await coordinator.addOrUpdateSite(remote, password: remotePassword)
            }
            dismiss()
        }
    }
}
