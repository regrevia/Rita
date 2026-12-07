# Rita 凭据安全与零泄露代理规范（Secret Security & Brokering）

## 核心原则：秘密永不进入 Agent 上下文

在 Rita 中，任何 API Key、Webhook URL（整条 URL 均视为秘密）、OAuth Token 或密码都必须遵守**零接触（Zero-Knowledge）链路**：

```text
用户本机隐藏输入框（SwiftUI SecureField / macOS 原生 hidden answer 弹窗）
   ↓ 仅进程内内存 / 一次性静默管道（不进聊天、不进 CLI 参数、不进 Shell 历史）
RitaRuntime SecretBroker（格式校验 + HTTPS/白名单校验）
   ↓
macOS Keychain（Service: app.rita.desktop，零明文 .env 落盘）
   ↓ 出站请求的最后一跳由 Runtime 注入（绝不批量注入子进程 env）
目标 HTTPS 服务端（仅向 UI/Agent 返回 { ok, ref, masked }）
```

## 1. 禁止事项（硬红线）
- **禁止**要求用户把 Token、API Key、Webhook URL 发送到聊天框中。
- **禁止**通过 CLI 命令行参数（`argv`）传递任何密钥。
- **禁止**在 Git 仓库内或同步盘中保存明文 `.env` / 密钥文件。
- **禁止**把 Keychain 中的密钥批量注入子 CLI 进程环境变量（防止 Prompt Injection 诱导 `env` 泄密）。
- **禁止**在日志、错误信息、UI 报错或 Agent 回执中回显原始密钥或带 token 的原始 URL。

## 2. 跨平台采集与存储矩阵（`SecretPromptProvider` + `SecretStore`）

`SecretBroker` 将「采集」与「存储」完全抽象为平台无关接口，确保 macOS、Windows、Linux、Web 与 Headless 模式共用同一套 **Agent 零接触代理协议**：

| 平台 | 隐藏采集（`SecretPromptProvider`） | 安全存储（`SecretStore`） | 约束 |
| --- | --- | --- | --- |
| **macOS** | `SecureField` / `/usr/bin/osascript`（`with hidden answer giving up after 120`） | **macOS Keychain**（`Security.framework`，`app.rita.desktop`） | 零明文 `.env` |
| **Windows** | WinUI 3 `PasswordBox` / PowerShell WinForms `UseSystemPasswordChar` | **Windows Credential Manager / DPAPI** | 严禁 `Read-Host` 明文或 CLI 参数 |
| **Linux 桌面** | GTK4 `PasswordEntry` / `zenity --password` / `kdialog --password` | **Secret Service API（libsecret / GNOME Keyring / KWallet）** | 需检测桌面会话（`DISPLAY` / `WAYLAND_DISPLAY`） |
| **Web 控制台** | 受控本机设置页 `<input type="password">` → 直连同机后端 `POST` | 宿主机系统钥匙串 | 禁请求体访问日志、禁 URL query 传 token、仅回显脱敏状态 |
| **Headless / SSH / CI** | 无回显 TTY（`tcsetattr` 关闭回显）或报告 `PROMPT_UNAVAILABLE` | 受控 `0600` 仓外路径 / 企业 Secret Manager | **绝不自动降级为 CLI 明文参数** |

失败统一返回稳定非敏感错误码（`USER_CANCELLED`、`TIMEOUT`、`EMPTY_INPUT`、`FORMAT_INVALID`、`PROMPT_UNAVAILABLE`）。

## 3. Agent 如何安全使用凭据（Secret Brokering）
- Agent 与插件只持有逻辑引用（如 `api-bot:<id>`、`webhook:<name>`），**永远无法读取 Keychain 原文**。
- 当 Agent 或插件发起受控出站请求（如自定义 API 对话、Webhook 烟雾测试）时，由 `RitaRuntime` 在出站前二次校验协议（强制 `https:`）与目标域名白名单，并在最后一步注入真实凭据。
- 所有返回给 Agent 的错误文本与回执均经过 `SecretBroker.redact(...)` 脱敏过滤。
