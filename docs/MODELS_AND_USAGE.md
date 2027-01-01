# 会话模型与供应商额度

## 在 Rita 里选择模型

在输入框下点「模型」。单聊选中后自动关闭，群聊选中后返回成员列表，可继续设置其他成员。选择立即生效，仅影响当前会话中该成员的后续请求。选「默认模型」恢复项目偏好或供应商默认值。自定义 ID 可点铅笔展开，输入后按回车生效。要点名请在输入框使用 @。

Rita 用会话 ID 和 Agent ID 保存模型选择。点名、并行请求和接力均按实际执行者取值。会话显式选择优先于接力中的模型别名，其次沿用项目或供应商默认值。新建 API 成员时探测的列表在本次启动期间可用，重启后保留默认模型和已保存的会话选择。新模型会重新建立 CLI 会话，按已有历史补充上下文。供应商是否接受模型 ID 取决于账号和渠道。DSH headless 使用本机默认模型。

## 为 Agent 配置额度

在左下角打开「用量」，点右上方的调节图标打开配置目录。默认路径为
`~/Library/Application Support/Rita/usage`。修改 `sources.json` 后点刷新。配置仅用于显示，不改变路由或自动停机条件。

可把以下需求交给本地 Agent，替换其中的插件名、目标和字段名。

> 先读取 usage 目录下的 sources.json，保留其他映射。把已启用的 my-balance 插件返回的 wallet.available 显示为 WorkBuddy 剩余积分，wallet.limit 作为总量。核对单位。只用非敏感数值，禁止读取或复制登录凭据。

```json
{
  "engine:workbuddy": {
    "plugin": "my-balance",
    "remaining": "wallet.available",
    "total": "wallet.limit",
    "unit": "积分"
  },
  "api:BOT_ID": { "remaining": "data.balance", "unit": "元" },
  "engine:claude": { "remaining": "remaining_percent", "unit": "%" }
}
```

- 目标可以是 engine:codex、engine:claude、engine:antigravity、engine:dsh、engine:workbuddy 或 api:加上实际 Bot ID。
- 使用余额字段。百分比按 0 到 100 的剩余量提供。金额和积分可省略 total，这时只显示数字。不要把消费额当作余额。鼠标悬停在数字上可查看来源和时间。
- 不填 plugin 时读取同目录下的快照。文件名将目标中的冒号换成连字符，再加 .json。上例的自定义 Bot 读取 api-BOT_ID.json。初始 WorkBuddy 配置读取 engine-workbuddy.json 的 credits 字段。快照由可信的供应商导出工具更新。快照文件不超过 256 KiB。
- 插件在 plugin.json 的 hooks 中声明 quota，按 Rita 插件管理流程启用。刷新时每个已映射的插件收到一次 JSON-RPC 请求，方法为 hook/quota，参数为空对象。3 秒内向标准输出写出一行 JSON，沿用请求 id，例如下方的测试响应。插件可用自己的字段结构，同一份结果可映射给多个 Agent。
- 只启用信任的插件。配置、快照和插件输出不能包含密钥、授权头、Cookie 或登录数据。需要认证的供应商应使用受支持的本机安全代理。不要要求 Agent 提取其他应用的登录状态。

```json
{"jsonrpc":"2.0","id":1,"result":{"wallet":{"available":36,"limit":100}}}
```

Codex 和 Antigravity 沿用内置查询。Claude Code 仅在本次运行中明确报告用量比例和重置时间时，显示最近 15 分钟内有效窗口中最少的剩余百分比。WorkBuddy 优先显示余额，缺少余额时显示 CLI 明确报告的上次消耗，未知时点击「同步积分」打开独立的 WebKit 网页，登录后仅识别明确标注的剩余积分，保留最近一次数值及同步时间，登录状态由独立 WebKit 存储保留。同步满五分钟后再次打开用量面板会尝试刷新，失败时保留带时间标记的旧值。右键积分旁的按钮可清除登录状态和同步值。用量页也可在浏览器中打开[官方套餐与用量](https://www.workbuddy.cn/profile/plans-usage)，不读取网页登录信息。单轮消耗不能推算余额。首次使用即支持 usage/engine-workbuddy.json 快照。无自动来源时右键查询链接可手动记录，铅笔标记表示手动值。可用的插件或快照数据优先。留空保存会清除手动记录。
