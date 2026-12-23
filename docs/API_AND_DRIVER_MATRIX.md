# OpenList API 实测契约与存储驱动能力矩阵

> 本文档中所有 API 契约均已通过 `scripts/verify_openlist_api.py` 与 `OpenListSDKTests` 对真实 **OpenList v4.2.10 (darwin/arm64)** 二进制进行实时请求验证，绝无虚构接口。

## 1. 实测验证的 OpenList v4 HTTP API 契约

| 接口 | 方法 | 关键请求头 / 请求体 | 实测响应关键字段与边界行为 |
| :--- | :--- | :--- | :--- |
| `/ping` | `GET` | 无 | HTTP 200，响应体 `"pong"` |
| `/api/auth/login` | `POST` | `{"username","password","otp_code?"}` | `code=200, data.token`（JWT，后续请求直接放 `Authorization` 请求头） |
| `/api/me` | `GET` | `Authorization: <token>` | `id, username, base_path, role (2=admin,1=guest,0=user), disabled, permission`（位掩码） |
| `/api/admin/storage/list` | `GET` | `Authorization: <token>` | `data.content[]`: `id, mount_path, driver, status ("work"), disabled, order` |
| `/api/admin/storage/create` | `POST` | `mount_path, driver, addition (JSON string)...` | `code=200, data.id` |
| `/api/fs/list` | `POST` | `{"path","password","page","per_page","refresh"}` | `data.provider`（驱动名）、`data.write`（目录是否可写）、`data.total`、`data.content[]`（含纳秒级 RFC3339 `modified`、`hash_info`、`sign`、`thumb`） |
| `/api/fs/get` | `POST` | `{"path","password"}` | `raw_url, sign, size, is_dir, modified, provider, hash_info`；**重要实测发现：对象不存在时 OpenList 返回 `code=500` 且 `message="failed to get obj: object not found"`，客户端据此与普通 500 服务端错误严格区分！** |
| `/api/fs/put` | `PUT` | `Authorization`, `File-Path` (URL 编码全路径), `Content-Length`, `As-Task: false`, 流式请求体 | `code=200`；客户端上传后强制再次调用 `POST /api/fs/get` 确认大小（及驱动支持时的 Hash） |
| `/api/fs/mkdir` | `POST` | `{"path"}` | `code=200` |
| `/api/fs/rename` | `POST` | `{"path","name"}` | `code=200` |
| `/api/fs/move` | `POST` | `{"src_dir","dst_dir","names":[...]}` | `code=200`；目标已存在时返回 `code=403, message="file [...] exists"` |
| `/api/fs/copy` | `POST` | `{"src_dir","dst_dir","names":[...]}` | 返回异步任务数组 `data.tasks[].id`，跨网盘迁移必须轮询 `/api/task/copy/info?tid=<id>` 并二次确认目标文件 |
| `/api/fs/remove` | `POST` | `{"dir","names":[...]}` | `code=200` |
| `/api/fs/search` | `POST` | `{"parent","keywords","scope","page","per_page","password"}` | 依赖服务端开启索引；返回匹配对象列表 |

## 2. 用户权限位掩码映射 (`GET /api/me`)

| Bit | 权限含义 | 客户端行为控制 |
| :--- | :--- | :--- |
| Role == 2 | 管理员 | 全部读写权限 + 存储管理接口 |
| Bit 3 (`1<<3`) | 新建目录 / 上传 | 控制 Finder `.allowsWriting` / `.allowsAddingSubItems` 与浏览器上传/新建按钮 |
| Bit 4 (`1<<4`) | 重命名 | 控制 Finder `.allowsRenaming` 与右键重命名 |
| Bit 5 (`1<<5`) | 移动 | 控制 Finder `.allowsReparenting` |
| Bit 6 (`1<<6`) | 复制 | 控制跨网盘复制/迁移 |
| Bit 7 (`1<<7`) | 删除 | 控制 Finder `.allowsDeleting` 与删除操作 |

## 3. OpenList 存储驱动能力矩阵 (`DriverCapabilityMatrix`)

OpenList 聚合了 80+ 种存储驱动，不同驱动在 Hash、可靠修改时间、原子移动、回收站与限流策略上差异巨大。OpenList Drive **绝不假设**所有驱动都具备稳定 ID、可靠 mtime、Hash 或增量变更接口：

| 驱动 / 类别 | 写/删 | 原子移动 | 服务端复制 | 校验和 (Hash) | 可靠 mtime | 稳定 ID | 回收站 | 增量变更 API | 推荐扫描间隔 | 同步与安全策略 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Local** | ✅ | ✅ | ✅ | ❌（默认无） | ✅ | ❌ | 可选 | ❌ | 10s | `size + mtime` 判定变更，上传后确认 size |
| **S3 / R2 / OSS / MinIO** | ✅ | ❌（Copy+Del） | ✅ | ⚠️ MD5 (单段) | ✅ | ❌ | ❌ | ❌ | 30s | 不依赖原语移动，注意多段 ETag |
| **WebDAV / Nextcloud** | ✅ | ✅ | ✅ | ⚠️ 视服务端 | ✅ | ❌ | ❌ | ❌ | 20s | 以 `size + mtime` 为基准，带 2s 容差 |
| **SMB / SFTP** | ✅ | ✅ | ❌ | ❌ | ✅ (秒级) | ❌ | ❌ | ❌ | 15-20s | 跨目录复制走流式任务 |
| **FTP** | ✅ | ✅ | ❌ | ❌ | ❌（精度不足） | ❌ | ❌ | ❌ | 45s | 放宽时间戳容差，避免误触发重复同步 |
| **OneDrive / SharePoint** | ✅ | ✅ | ✅ | ✅ SHA1/SHA256/QuickXor | ✅ | ✅ | ✅ | ❌（OpenList 未暴露） | 30s | 启用 SHA1/SHA256 校验，限流分页扫描 |
| **Google Drive** | ✅ | ✅ | ✅ | ✅ MD5/SHA1/SHA256 | ✅ | ✅ | ✅ | ❌ | 30s | 启用 MD5/SHA256 校验，注意配额限流 |
| **Dropbox** | ✅ | ✅ | ✅ | ✅ SHA256 | ✅ | ✅ | ✅ | ❌ | 30s | 启用 SHA256 校验 |
| **阿里云盘 Open** | ✅ | ✅ | ✅ | ✅ SHA1 | ✅ | ✅ | ✅ | ❌ | 60s | 启用 SHA1 校验，避免高频列表触发风控 |
| **百度网盘 / 123Pan / PikPak** | ✅ | ✅ | 部分 | ✅ MD5 | ✅ | ✅ | ✅ | ❌ | 60s | 启用 MD5 校验，强制列表缓存与限流 |
| **夸克 / 115 网盘** | ✅ | ✅ | 部分 | ✅ MD5/SHA1 | ✅ | ✅ | ✅ | ❌ | 60-90s | 认证过期自动暂停同步；严格控制轮询频率 |
| **Alias (虚拟聚合)** | 视 `write` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | 60s | 默认只读，按接口返回的 `write` 字段动态授权 |
| **Crypt (加密驱动)** | ✅ | ✅ | ❌ | ❌（密文不同） | ✅ | ❌ | ❌ | ❌ | 30s | 禁用明文 Hash 比对 |
| **UrlTree / GithubReleases / Emby / Strm** | ❌ | ❌ | ❌ | ❌ | 部分 | ❌ | ❌ | ❌ | 300s | 严格只读：Finder 中禁用写入/重命名/删除 |
| **未知驱动（Conservative Fallback）** | 视 `write` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | 60s | **保守策略**：不假设稳定 ID、Hash、可靠 mtime 或原子移动 |
