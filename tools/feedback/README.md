# 应用内问题反馈

设置入口由 Resources/AppInfo.plist 的 FeedbackEnabled 控制。设为 false 后下次构建隐藏入口。FeedbackEndpoint 留空时，应用只在用户确认后打开 GitHub 工单编辑页，截图需手动粘贴。用户可检查和修改内容，登录 GitHub 后自行发布。

## 启用免登录提交

1. 在本目录运行 `node worker.test.mjs`，测试使用模拟存储和 GitHub 响应。
2. 登录 Cloudflare 并开通 R2。执行 `npx wrangler r2 bucket create parcelhelper-feedback`，保持存储桶私有。建议配置生命周期规则，requests/ 保留 7 天，images/ 使用项目明确告知用户的保留期。删除图片会使已发布工单的对应图片链接失效。
3. 使用专门的 GitHub 机器人账号签发仅限 O96u/ParcelHelper 的细粒度令牌，仅授予 Issues 读写和默认元数据读取权限。运行 `npx wrangler deploy` 部署默认关闭的服务，然后用 `npx wrangler secret put GITHUB_TOKEN` 交互输入令牌。不要把令牌写入仓库、App 或构建参数。
4. 核对 wrangler.toml 里的限流命名空间未与其他服务共用，再将 ENABLED 改为字符串 true 并重新部署。将 FeedbackEndpoint 设置为部署的 HTTPS 地址加 /feedback，然后在下一版构建前检查配置。
5. 联调请先使用测试仓库和相应机器人权限，调整测试副本中的固定仓库地址。检查取消、重复点击、部分字段为空、图片预览、网络超时、限流及返回工单编号。正式环境不会根据客户端参数改变目标仓库。

## 数据与停用

反馈将以机器人身份公开发帖。上线前更新隐私说明，明确平台、设备信息、用户填写的文字和可选截图会经 Cloudflare 发送至 GitHub，截图通过随机链接公开访问。截图脱敏依赖本地识别，仍需人工检查。不要记录请求正文、图片、凭据或用户 IP。限制每个来源每分钟 3 次，属于边缘限流，不能保证防止分布式滥用。对大量滥用应在 Cloudflare 加入额外限制或暂停接收。

将 ENABLED 改为字符串 false 并重新部署可暂停新提交，旧图片链接仍然可读。如需删除某张截图，按工单中的 images/ 路径删除对应 R2 对象并处理 GitHub 上的公开引用。若 GitHub 创建结果不确定，Worker 保留请求标识，防止自动重复提交。确认未发布后再清理对应 requests/ 记录或重新编辑后提交。
