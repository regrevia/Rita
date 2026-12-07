# Rita 开发约定

## 1. 项目边界
- Rita 是完全独立的个人开源 macOS 原生项目（`/Users/apple/Desktop/2027/Rita`），采用**净室开发（Clean-Room）**，不引入任何外部团队版企业多租户代码、Docker 编排或旧品牌标识。
- 环境变量统一使用 `RITA_*`，Bundle ID 为 `app.rita.desktop`，本机安装路径唯一为 `~/Applications/Rita.app`。

## 2. 四层协同 UI 规范（所有界面改动必须遵守）
1. **Layer 1 · UI-Guard（最高硬约束）**：严禁使用 `·`/`|`/`/` 作为元数据分隔符；严格颜色语义隔离（只读数字不用 `accentColor`，错误态必须使用语义红、绝不用 `.secondary`）；所有数字/百分比/积分使用 `.monospacedDigit()` / `tabular-nums`；强制支持 `accessibilityReduceTransparency` 降级。
2. **Layer 2 · macOS Golden Gate Design**：结构化卡片预算为零（Structural Card Budget = 0），一体化窗口、全高侧栏、原生工具栏与 820pt 居中阅读栏宽，消除网页感。
3. **Layer 3 · YordiLorenzo Liquid Glass Skills**：所有 macOS 26+ API 必须 `#available(macOS 26, *)` 门控并带旧系统降级，仅用于系统 Chrome、浮层 Popover 与紧凑控件，尊重 `accessibilityReduceMotion`。
4. **Layer 4 · OpenAI Plugins 风格**：「Simpler by default」，默认只保留核心信息（如账号名 + 额度圈/积分），次级细节（重置倒计时、消息操作按钮、高级参数）通过悬停或折叠渐进披露。

## 3. 本机交付约定
- 每次开发完成后编译签名并原子替换 `~/Applications/Rita.app`，清理旧版残留，确保本机仅保留唯一最新版。

## 4. 凭据与密钥安全红线（Secret Brokering）
- 严禁让用户将 API Key、Token 或 Webhook URL 发到聊天记录或作为 CLI 参数传入；所有凭据必须经由原生隐藏输入框（GUI `SecureField` 或 macOS 原生 `with hidden answer` 弹窗）直接写入 macOS Keychain（`app.rita.desktop`）。
- 遵循 **Agent 零接触原则**：SQLite 与插件配置中仅保存 Keychain 引用句柄与脱敏标识（如 `sk-***9a2f`），由 `RitaRuntime` 在出站请求最后一跳代理注入；严禁将 Keychain 密钥批量暴露给子进程环境变量或在日志/报错中回显原文（详见 `docs/SECRET_SECURITY.md`）。
