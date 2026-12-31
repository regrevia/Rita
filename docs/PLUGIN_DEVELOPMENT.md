# 开发第一个 Rita 插件

在设置的「内置插件」中打开「插件市场」。从侧栏进入「插件」，点右上角的「…」，打开「开发者模式」。这个开关只显示开发工具，不会启用插件。

1. 在「已安装」确认项目名，点「新建插件」，输入 `hello-panel`。Rita 在项目的 `plugins/hello-panel` 生成 `plugin.json` 和 `run.py`，已有目录不会被覆盖。
2. 从插件行的「…」选择「在访达中显示」。检查源码，修改 `run.py` 中的问候语。示例需要 Python 3。
3. 点刷新图标重新检查并加载。也可以用「检查目录」在导入前做静态检查。检查不会执行脚本，也无法判断代码是否可信。
4. 确认信任代码后打开该行开关，点播放图标预览。Rita 向插件进程发送 `ui/renderPanel`，用原生控件渲染返回值。只有声明式面板提供这个入口。
5. 在预览窗口打开「实时预览」，保存 `run.py` 即可重跑。关闭窗口会停止监听。它只监听入口文件，修改依赖后请点刷新，修改 `plugin.json` 后请关闭预览并重新检查。

## 在聊天中生成静态面板

在目标项目中选择支持只读调用的 Agent，单独发送 `/plugin release-list 做一份发布前检查清单`。也可在项目根目录运行以下命令。

```sh
rita chat -e claude "/plugin release-list 做一份发布前检查清单"
```

桌面端在聊天中显示清单，CLI 向标准输出写入面板 JSON。两端都在当前工作目录创建 `plugins/release-list`，保留已有目录。生成结果默认停用。先在「已安装」检查源码，再手动启用并预览。若会话使用独立工作树，请在该工作树中检查插件。

- 支持 Codex、Claude Code、独立 codebuddy 和桌面端 API Agent。生成使用当前模型，只发送本次要求，不附带历史、引用或附件。普通聊天不触发生成。
- 模型只提供 1 到 16 行展示文本，每行最多 240 个字符。Rita 生成固定的 Python 入口和清单文件，文本保存在 `panel.json`。编辑文本后点刷新预览。
- 适合发布清单、操作说明等静态内容。实时指标、工具调用和外部服务需要另写插件逻辑。

## CLI

在项目根目录运行以下命令。若已在桌面端创建，跳过第一行。

```sh
rita plugins init hello-panel
rita plugins check plugins/hello-panel
rita plugins list
```

检查遇到阻断问题时会返回非零退出码。审阅源码后用 `rita plugins enable hello-panel` 启用，用 `rita plugins disable hello-panel` 停用。插件通过标准输入接收一行 JSON-RPC，标准输出只写响应。要检查多 Agent 流程的产物，见[插件验收](RITA_CLI_PIPELINE.md#插件验收)。

### 验证面板

启用后执行 `rita plugins preview hello-panel`，标准输出为桌面端渲染的 JSON 描述。多个声明式面板时，先用 `rita plugins list` 查看 ID，再执行 `rita plugins preview hello-panel preview`。例如示例面板应返回以下内容。

```json
{"label":{"text":"Hello from hello-panel","tone":"neutral"}}
```

预览会运行入口文件，不会自动启用插件。JSON-RPC 响应需匹配请求 ID，且不超过 64 KiB。未启用、面板不存在、响应无效或超时时，命令以非零状态退出。

## 源码与安装副本

- 开发时直接使用项目目录。导入会创建用户级副本，后续编辑源码不会同步到副本。卸载只处理用户级副本。
- 同 ID 的项目插件优先于用户副本。启用记录按 ID 保存并绑定目录，同名插件换目录后需重新确认。旧项目插件升级后可能需要重新启用。
- 预览会执行本机代码。进程外运行没有提供操作系统沙箱。请勿在源码、清单或日志中放入凭据。
