# 在线书源（Legado 兼容引擎）

在四端图书中心点击「在线书源」即可打开共享本机 Legado 书源引擎（由 `engine-go` `/v1/book-ui` + `/v1/book-fetch` + `/v1/book-library` 提供，完全本地离线存储于 `glass-engine.db`）。

## 已支持能力
- **导入方式**：粘贴 Legado JSON 数组/单对象、`legado://` / `yuedu://` 导入链接、订阅 URL 或本地 `.json` 文件（按 `bookSourceUrl` 自动覆盖更新）。
- **请求与解码**：公开 HTTP(S) 标准端口的 `GET` 与 `POST` 搜索请求、安全自定义请求头、UTF-8 / GBK / GB2312 / GB18030 / Big5 自动解码。
- **规则引擎**：CSS 选择器、`class.`/`tag.`/`id.` 传统语法、`@XPath:` / `//...` XPath、`@json:` JSONPath、`||` 备选规则、`&&` 合并规则、`##正则##替换` 广告清洗、以及 `nextContentUrl` 多页正文自动拼接（单章最多 6 页）。
- **阅读体验**：我的书架收藏、自动记录章节进度、多书源聚合搜书与换源、5 套主题（暗夜/浅色/羊皮纸/护眼绿/纯黑 OLED）、字号调节与键盘左右切章。

## 安全边界
严格执行 SSRF 阻断（禁止内网/回环/元数据地址与跨站跳转）、不执行 `@js:` / `<js>` 任意脚本、不转发 Cookie / Authorization，且不内置任何第三方书源站点。

## 来源与授权
规则导入解析与覆盖合并逻辑移植自 [Aminark/legado-ios](https://github.com/Aminark/legado-ios)（GPL-3.0，见 `THIRD_PARTY_LICENSES/`）。
