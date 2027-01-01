# Rita for iPhone

iOS 17 及以上。使用 XcodeGen 在本目录运行 `xcodegen generate`，打开 Rita.xcodeproj，在 Signing & Capabilities 选择开发团队。真机需要相机权限。没有 Mac 时可点「查看示例」浏览本地演示。

在 Mac 选择会话，点击左侧栏齿轮旁的二维码，在手机点「扫码连接」。临时二维码有效期两分钟，扫码完成后两端切换到独立的长期连接，设备密钥只保存在各自的本机钥匙串。只支持一对一。切换会话时在 Mac 的二维码菜单点「共享当前会话」。

Mac 需保持运行并联网。手机退到后台时暂停连接，回到前台自动重连。Mac 休眠、网络中断以及共享会话被删除均保留配对。在线解绑会通知另一端。若对方离线，请在对方设备上也执行一次「解除配对」。换机需重新配对。

手机展示最近 32 条消息，每条最多约 6 KB，支持向在线 CLI 成员发消息、停止手机发起的任务和查看共享会话下已启用的只读声明式插件面板。Agent 在 Mac 上执行，沿用其模型和工作区权限。

## 中转

两端用 WSS 连接 `rita.regrevia.com/link`。自托管时同步修改共享 DeviceLink.swift 的地址和 Caddy 站点配置，按 relay 目录中的服务文件安装 Node 服务并在服务目录执行 `npm ci --omit=dev`。中转仅转发加密帧，单房间最多一个 Mac 和一个手机连接，不提供离线消息队列。

## 商店资料草案

- 名称 Rita
- 副标题 Mac 上的 AI 助手，随身对话
- 价格 免费
- 简介 用 iPhone 扫码连接你的 Mac，随时查看对话、指定 AI 助手继续工作，或停止从手机发起的任务。完整远程功能需要 Mac 版 Rita 保持在线。
- [支持](https://rita.regrevia.com/) 和 [隐私说明](https://rita.regrevia.com/#privacy)
