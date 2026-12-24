# 在线书源

在图书中心选择“在线书源”。粘贴 JSON、订阅地址或阅读的 legado / yuedu 导入链接。支持文件选择的内嵌浏览器也可以选择本地 JSON。导入会按 bookSourceUrl 更新同名网址，选择启用的站点后搜索，进入目录后按章阅读。“继续阅读”恢复本机最近一章。书源清单与进度仅存于本机 glass-engine.db。

## 兼容范围

仅支持 UTF-8、公开 HTTP(S) 标准端口、同源 GET、{{key}} 与 {{page}}、CSS、基础 class/tag/id 与 @text/ownText/href、简单 JSON 属性与数组。书源站点会收到搜索词和访问请求。请只使用可信并有权访问的来源。没有内置资源站点。不执行用户脚本，不传用户 Cookie。动态请求、登录、口令、验证码、多页正文合并、正则替换及复杂 JSONPath 暂不支持。导入成功仅代表结构检查通过。

## 来源

移植自 [Aminark/legado-ios](https://github.com/Aminark/legado-ios/tree/f56ce1fa4db595832d58ce4ec67f3963e8ebe631/Sources/LegadoCore/Import) 的 RuleImportInput.parse、isDeepLink 与 BookSourceImporter.prepare 的覆盖策略，保留上游作者版权，遵循上游 [GPL-3.0](https://github.com/Aminark/legado-ios/blob/f56ce1fa4db595832d58ce4ec67f3963e8ebe631/LICENSE)。Glass 将这些 Swift 逻辑改为共享 Web 脚本，规则执行与本机网络接口另行实现。未引入整个 LegadoCore。
