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
5. Mac 工具栏和重复操作优先使用单色 SF Symbols。图标按钮复用 `RitaIconButton`，自定义控件用 `actionHint` 同步提供原生悬停提示和读屏名称。提示用简短的动作名称，随状态更新。关键状态、错误、确认和难以辨认的操作保留可见文字，触屏操作不依赖悬停。

## 凭据
API Key、Token、Webhook URL 禁入聊天、CLI 参数、日志和报错。仅原生隐藏输入直写 Keychain（`app.rita.desktop`）。Agent 零接触，SQLite 与插件仅存引用和脱敏标识。仅 RitaRuntime 在出站最后一跳注入，禁止批量传入子进程环境。详见 [密钥安全](docs/SECRET_SECURITY.md)。

## 云端发布
每次推送 main 由 Rita CI 完成检查、测试、离线冒烟和 macOS arm64 打包，通过后发布 GitHub Release v0.3.<run_number>。PR 只读验证。失败先查日志定位根因，修复后核对 tag 对应提交、下载包和 SHA256SUMS.txt，不能把排队或本地通过当成云端发布成功。重跑保留已发布包。
regrevia/Rita 的 main 推送和 Run workflow 默认使用本机 rita-mac-arm64，手动运行仅检查并生成构建产物。PR 仅使用托管 macos-15，禁止批准请求调用本机节点的外部 PR 工作流。发布仍由独立的 ubuntu-latest 节点执行。
