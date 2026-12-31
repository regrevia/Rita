# Rita 开发约定

独立开源 macOS 原生项目，净室开发。禁止引入外部团队版多租户代码、Docker 编排和旧品牌。环境变量用 `RITA_*`，Bundle ID 为 `app.rita.desktop`。

## 开发与验收
- 有歧义时先用一个具体输入和预期结果说明理解。能从代码和测试核实的先自行核实。
- 可重复检查的约束优先写进测试或 lint。按 [.github/workflows/ci.yml](.github/workflows/ci.yml) 验证。改交互要实际点击并核对结果，未验证项明确说明。
- 每次开发完成后运行 `./scripts/deploy-local.sh --launch`，编译签名、原子替换并清理旧版，仅保留 `~/Applications/Rita.app`。公开提交排除本机状态。

## UI（按优先级）
1. UI-Guard 禁用 `·`、`|`、`/` 分隔元数据。只读数字不用 accentColor，错误用语义红，数字、百分比和积分用 monospacedDigit 或 tabular-nums。支持降低透明度。
2. Golden Gate 采用一体化窗口、全高侧栏、原生工具栏、820pt 居中阅读栏，零结构卡片。
3. Liquid Glass 仅用于系统 Chrome、浮层和紧凑控件。macOS 26+ API 用 `#available(macOS 26, *)` 门控，旧系统降级，尊重减少动态效果。
4. 默认只显示核心信息，次级操作与细节通过悬停或折叠展示。

## 凭据
API Key、Token、Webhook URL 禁入聊天、CLI 参数、日志和报错。仅原生隐藏输入直写 Keychain（`app.rita.desktop`）。Agent 零接触，SQLite 与插件仅存引用和脱敏标识。仅 RitaRuntime 在出站最后一跳注入，禁止批量传入子进程环境。详见 [密钥安全](docs/SECRET_SECURITY.md)。
