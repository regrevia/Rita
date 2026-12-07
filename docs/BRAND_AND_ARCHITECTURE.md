# Rita — 独立品牌规范与去 Docker 化架构路线图

## 1. 品牌定位与视觉识别（与原 Symate 彻底区分）

| 维度 | Rita（独立个人开源项目） |
| --- | --- |
| **品牌名** | **Rita** |
| **一句话定位** | 原生、安静、零容器的 macOS 本地多 Agent 编程工作台 |
| **目标用户** | 使用 macOS 并同时驾驭多款本地 CLI Agent 与自定义 API 模型的独立开发者 / 工程师 |
| **Bundle ID** | `app.rita.desktop`（独立域名/签名，完全不共用旧标识符） |
| **安装路径** | `~/Applications/Rita.app`（本机只保留唯一最新版） |
| **数据目录** | `~/Library/Application Support/Rita/`（SQLite + 附件 + 日志） |
| **密钥存储** | macOS Keychain（Service: `app.rita.desktop`） |
| **视觉调性** | 深石板靛蓝（Deep Slate-Indigo）+ 暖珠光银（Warm Pearl-Silver）+ 语义状态绿/橙/红；克制的 Apple Liquid Glass；零网页圆角卡片堆砌 |
| **图标意象** | 极简几何光带构成的抽象「R」轨道环，象征多 Agent 平滑编排与精准秩序（详见 `brand/rita-icon.jpg`） |

---

## 2. 版权与净室隔离清单（Clean-Room Boundary）

为确保 Rita 后续可无顾虑地独立开源、商业分发或签名公证发布：
1. **代码零拷贝**：不从原团队版仓库复制后端多租户表结构（110 张表）、企业鉴权、组织权限或品牌文案；Rita 的 SwiftUI 壳、SQLite Schema、事件总线与插件内核全部从零净室编写。
2. **品牌零混淆**：不使用任何旧项目名称、图标、Logo、环境变量前缀（全部统一为 `RITA_*`）、Bundle ID 或协议命名空间。
3. **开源协议清晰**：Rita 独立采用 MIT / Apache-2.0（由你发版前最终选定），所有第三方开源依赖（如 SwiftPM / npm 包）正常记录在 `THIRD_PARTY_NOTICES.md`。

---

## 3. 去 Docker 化单机原生架构

```text
┌──────────────────────────────────────────────────────────┐
│  Rita.app (Native SwiftUI · macOS 26/27 Golden Gate)     │
│  ├─ NavigationSplitView (Full-Height Sidebar + 820pt)    │
│  ├─ Floating Liquid Glass Composer & Quota Ring Popover  │
│  └─ Embedded Local Runtime (UDS / 127.0.0.1 Ephemeral)   │
│     ├─ SQLite (WAL mode, 8 core tables)                  │
│     ├─ In-Process EventBus (Zero Redis)                  │
│     ├─ Local CLI Adapters (Codex/Claude/Agy/DSH/WB)      │
│     ├─ OpenAI-Compatible API Bot Runner (Chat/Responses) │
│     ├─ On-Demand Git Worktree Manager                    │
│     └─ Typed UI Slot Registry + Monotonic Tool Guard     │
└──────────────────────────────────────────────────────────┘
```

### 相比旧版 Docker 架构的核心减重
- **零 Docker Desktop**：打开 `Rita.app` 即用，冷启动 < 1 秒，内存占用降低 70%+。
- **零 PostgreSQL（110 表 → 8 张核心 SQLite 表）**：`projects`、`threads`、`messages`、`agents`、`api_bots`、`runs`、`attachments`、`plugin_state`。
- **零 Redis**：单进程内存事件总线 + Keychain 密钥，彻底消除跨进程票据与端口冲突。
- **分发方式**：Apple Developer ID 签名 + 公证 DMG + Homebrew Cask + Sparkle 自动更新（避开 Mac App Store 沙盒对本地 CLI / 代码目录访问的限制）。

---

## 4. 分阶段开发路线图

- **Phase 0（已完成）**：独立目录 `/Users/apple/Desktop/2027/Rita`、品牌与图标方案、净室边界与四层 UI 规范落盘。
- **Phase 1（单机内核 MVP）**：搭建 `runtime/`（SQLite WAL + In-Process EventBus + 5 大 CLI 探测与执行 + API Bot 双协议 Runner + 本地 Unix Socket/HTTP 通信）。
- **Phase 2（原生 macOS 26/27 壳）**：搭建 `app/`（SwiftUI `NavigationSplitView`、全高侧栏、820pt 居中阅读流、悬停操作、环形额度圈、`ccswitch` Codex 适配、API Bot 配置面板）。
- **Phase 3（插件与并发安全）**：接入按需 Git Worktree 隔离、Diff 批注审阅插件、Monotonic Tool Guard。
- **Phase 4（独立打包与开源发布）**：生成 `.icns` 图标、一键本地部署脚本、Developer ID 公证 DMG 与 GitHub 开源首版 `v0.1.0`。
