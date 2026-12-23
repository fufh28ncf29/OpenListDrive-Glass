# OpenList Drive 用户手册与维护指南

## 1. 系统要求与安装

- **操作系统**：macOS 14.0 (Sonoma) 及以上版本，针对 Apple Silicon (arm64) 原生编译，支持 macOS 26/27 Liquid Glass 视觉语言并自动兼容旧版 macOS 材质。
- **开箱即用**：内置官方 OpenList v4.2.10 Go 核心二进制，**无需**安装 Docker、Homebrew、Go、Python、Node.js 或 macFUSE。
- **安装步骤**：
  1. 双击打开 `OpenListDrive-1.0.0-arm64.dmg`；
  2. 将 `OpenListDrive.app` 拖入 `Applications` 文件夹；
  3. 首次启动后按向导选择工作模式（本地服务端 / 远程客户端 / 混合模式）。

## 2. 三种工作模式说明

1. **本地服务端模式**：
   - 自动启动内置 OpenList 服务，默认仅绑定 `127.0.0.1:5244`（防止局域网未授权暴露）；
   - 如需局域网访问，可在“设置 → 安全与隐私”中手动开启 `0.0.0.0` 并重启本地服务；
   - 点击菜单栏或“本地 OpenList 服务”页面中的“打开管理后台”即可使用原版 OpenList Web 管理界面添加各类网盘驱动。
2. **远程客户端模式**：
   - 无需启动本地服务，在“设置 → 服务器及账号”中添加 NAS / VPS / Docker 上运行的远程 OpenList 地址与凭据；
   - 凭据存入 macOS Keychain，按站点严格隔离。
3. **混合模式**：
   - 同时管理本地实例与多个远程站点，统一在侧边栏和 Finder 中挂载访问。

## 3. 使用 macOS 访达（Finder）原生云盘

1. 在“设置 → Finder 集成”或“设置 → 存储管理”中将站点或单个存储驱动挂载到访达；
2. 打开访达左侧边栏的“位置”区域，即可看到挂载的 OpenList Drive 云盘域；
3. **按需下载**：云端文件初始仅展示元数据占位符，不占用本地磁盘；双击打开或使用空格键 Quick Look 时自动流式下载；
4. **编辑与自动上传**：可使用 Pages、Word、VS Code、Preview 等任意 macOS 应用直接编辑云端文件，保存后自动流式上传并二次确认；
5. **空间管理**：右键文件可使用系统原生的“保留下载”与“移除下载（释放空间）”。

## 4. 独立本地目录双向同步

- 若需将任意本地文件夹（例如 `~/Documents/Projects`）与 OpenList 路径保持双向同步，请进入主窗口 **同步与冲突 → 新建同步任务**；
- 系统会自动阻止选择 `~/Library/CloudStorage` 下的目录，避免与 Finder File Provider 发生双引擎冲突；
- 若本地与云端同时修改了同一文件，客户端会自动保留 `<原名> (冲突副本 ...)` 并在菜单栏提示，绝不静默覆盖。

## 5. 退出语义说明

- **关闭主窗口 (`⌘W`)**：仅关闭界面，菜单栏控制中心、同步引擎、传输队列及本地 OpenList 服务继续在后台运行；
- **菜单栏 → 退出选项**：可分别选择“暂停同步引擎”、“仅停止本地 OpenList 服务”或“完全退出 OpenList Drive”。

## 6. 维护与开发命令

```bash
# 运行全部自动化单元测试与真实 OpenList v4.2.10 集成测试
OPENLIST_REQUIRE_LIVE=1 swift test --disable-sandbox --enable-swift-testing --disable-xctest \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

# 运行真实 OpenList v4.2.10 HTTP API 契约探针
python3 scripts/verify_openlist_api.py

# 一键构建 Release .app、.appex 与 .dmg
./scripts/build.sh
```
