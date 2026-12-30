# ParcelHelper 问题反馈

## Cloudflare 网页部署

1. 在 GitHub 创建自用 GitHub App，关闭 Webhook，仓库权限只选 Issues 读写，保留默认 Metadata 读取。把 App 安装到 O96u/ParcelHelper，记录数字 App ID，生成并安全保存私钥。工单作者由实际安装的 App 决定。不要上传私钥到仓库、客户端、工单或聊天。
2. 创建私有 R2 桶 parcelhelper-feedback，在 Worker 的绑定页添加 R2 存储桶，变量名 FEEDBACK。为 limits/ 添加 1 天到期规则，为 requests/ 添加 7 天到期规则。images/ 按隐私说明约定的保留期处理，过期将使旧工单的截图失效。
3. 在 Worker 的「设置 → 变量和机密」设置下列项目。所有名称区分大小写。

| 名称 | 类型 | 内容 |
| --- | --- | --- |
| GITHUB_APP_ID | 文本 | 数字 App ID，不是 Client ID |
| GITHUB_PRIVATE_KEY | 机密 | 完整 PEM，含首尾标记，支持 GitHub 下载的 PKCS#1 和 PKCS#8 |
| GITHUB_INSTALLATION_ID | 文本，可省略 | 安装 ID。省略时自动向 GitHub 查询 |
| ENABLED | 文本 | true 启用，false 暂停新反馈 |

4. 复制本目录 worker.mjs 全文，替换 Cloudflare 在线编辑器中的 worker.js，保存并部署。无需安装依赖、开启 Node.js 兼容模式或绑定 LIMIT。删除不再使用的 GITHUB_TOKEN，如果曾为此创建个人令牌，请在 GitHub 撤销。
5. 浏览器打开 https://issue.muxui.workers.dev/ 应看到 JSON。enabled 只反映开关，不能证明私钥或权限有效。App 使用 POST https://issue.muxui.workers.dev/feedback。成功返回 HTTP 201 和工单编号。正式联调会创建公开 Issue，避免提交个人信息。

## 验证和维护

使用 Node.js 22 或更高版本执行 `node worker.test.mjs`。测试使用临时密钥、模拟 GitHub 和模拟 R2，不创建真实工单。若改用 Wrangler，需在 wrangler.toml 对齐现有 Worker 名称、变量及桶配置，避免覆盖控制台设置。

- 400/413/415 表示内容、大小或格式有误。409 表示该请求正在处理或上次结果未知。429 表示已限流。503 请核对开关、R2 绑定、App ID、私钥、安装范围及权限。502 请检查 R2 或 GitHub 服务。不要在日志中打印请求正文、私钥或令牌。
- R2 每个来源 IP 每个自然分钟最多接受 3 次格式有效的提交尝试，包括重试。限流使用条件写入，键中保存按分钟计算的摘要。写入会产生 R2 操作费用，不能防止分布式滥用。必要时增加 Cloudflare 边缘防护。
- 工单以机器人身份公开，截图通过随机地址公开读取。自动遮盖可能遗漏，提交前请检查预览。删除图片时按链接中的 images/ 路径删除对象，并处理 GitHub 上的引用。
- 遇到不确定的发布结果，先检查工单列表，再决定是否重试。requests/ 用于防止相同请求重复发布。
- 将 ENABLED 改为 false 停止新提交，旧图片仍可读取。Resources/AppInfo.plist 中的 FeedbackEnabled 控制下次构建是否显示入口，FeedbackEndpoint 留空则改用 GitHub 网页确认。
