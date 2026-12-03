# Codex Flutter

用手机操作电脑上的 **Codex CLI**、**OpenCode CLI**、**Claude Code** 和 **WorkBuddy CLI**，也可从会话页打开 **ZCode 官方远控**。Agent 栏可横滑，右侧「全部 Agent」能搜索切换；不会随着接入数量增加而挤窄标签。原生引擎各自保存会话、模型和权限，ZCode 网页不混入这些数据。本仓库包含 **Flutter 安卓客户端**（`app/`）与 **Node.js 服务端**（`server/`）。

功能与交互和 [Claude-Flutter](https://github.com/cheng1212/Claude-Flutter)（v1.5.41）保持一致，只是底层从 Claude Agent SDK 换成了 [`@openai/codex-sdk`](https://www.npmjs.com/package/@openai/codex-sdk)。

## 功能一览

- **多会话管理**：会话列表（按当前原生引擎过滤）/ 置顶 / 归档 / 标签 / 批量操作 / 按项目过滤 / 复制会话 / 导出 Markdown，手机与电脑端实时同步；存量会话默认归 Codex
- **电脑端旧会话导入**：自动读 `~/.codex/sessions` 下的 rollout，手机上能看到也能接着聊电脑上的 Codex 对话
- **流式对话**：text / reasoning 增量渲染、命令与补丁工具卡、计划面板（`update_plan`）、子代理面板（`spawn_agent`）
- **权限模式**：工作区沙箱 / 计划模式 / 沙箱不提权 / 完全访问（见下文）；被沙箱拦下的操作回合末弹「放开沙箱」卡
- **问询卡与定时任务**：服务端给 Codex 挂了一个手机桥 MCP，补上 `AskUserQuestion`（手机弹问询卡）与 `CronCreate / CronDelete / CronList`（服务端 30s 扫描调度）
- **模型与推理强度**：Codex 模型目录读 `~/.codex/models_cache.json`，思考等级 = 该模型支持的 reasoning effort，可用 `codex-routes.json` 接第三方端点；OpenCode 模型目录来自 `opencode models`（provider/model 分组），不带思考等级选项
- **文件上传**：手机相册/文件 → 电脑项目目录，自研分块断点续传（4MiB 块，单个文件最大 1GB，≤5MB 走整包快路径；图片最多 30 张，点发送才开始传）
- **用量统计**：按会话 / 全局的 token 与上下文占用图表（Codex 不回报费用，只统计 token）
- **通知**：息屏/锁屏全屏弹出，亮屏顶部 heads-up

## 架构要点

```
app (Flutter)  ←─ WebSocket + REST ─→  server (Fastify + ws + SQLite)  ─→  @openai/codex-sdk (codex exec)
                                                                          └→  opencode run --format json (NDJSON)
```

- **事件映射层**：Codex 的 `ThreadEvent`（agent_message / reasoning / command_execution / file_change / mcp_tool_call / web_search / todo_list / collab_tool_call）翻译成 App 已有的事件词汇；SDK 流里缺的用量、上下文、补丁 diff、沙箱拦截信息从 rollout 文件补齐
- **seq 锁步**：服务端事件序号与 SQLite 严格一致，客户端按 `lastSeq` 去重；断线重连由环形缓冲 replay 补齐
- **纯函数 Reducer**：对话状态机 = `（状态, 事件）→ 状态`，全路径可单测

## 权限模式

`codex exec`（SDK 底层）是非交互进程，**没有逐次审批回调**，所以手机上的权限模式对应的是 Codex 的沙箱：

| 模式 | Codex 沙箱 | 行为 |
|---|---|---|
| 工作区沙箱（`default`） | `workspace-write` | 工作区内读写自动跑；越界写或联网被拦时，回合结束弹「放开沙箱」卡，批准后以完全访问重试这一轮；可选「本会话总是允许」 |
| 计划模式（`plan`） | `read-only` | 只读调研并出计划，回合末弹「批准计划」卡；批准后会话切回工作区沙箱执行，不批准可写反馈让它改计划 |
| 沙箱不提权（`dontAsk`） | `workspace-write` | 同工作区沙箱，但被拦就算了，不弹卡 |
| 完全访问（`bypassPermissions`） | `danger-full-access` | 不设沙箱，MCP 工具自动批准，慎用 |

旧版本存下的 `acceptEdits` / `auto` 一律按工作区沙箱处理。

OpenCode 会话的权限语义不同（没有沙箱，也没有逐次审批卡）：

| 模式 | OpenCode agent | 行为 |
|---|---|---|
| 默认（`default`）/ 不询问（`dontAsk`） | `build`，不自动批准 | 非交互运行里需要询问（ask）的权限会被 OpenCode 拒绝，工具错误如实显示 |
| 计划模式（`plan`） | `plan` | 只读调研出计划 |
| 完全访问（`bypassPermissions`） | `build` + 自动批准 flag（探测 `--auto`，旧版 `--dangerously-skip-permissions`） | 自动批准非 deny 的权限；显式 deny 规则始终生效。CLI 不支持该 flag 时整轮报错，不悄悄降级 |

## 快速开始

### 1. 准备 Codex CLI（电脑上）

服务端直接复用本机 Codex 的登录与配置（`~/.codex/`，可用 `CODEX_HOME` 改位置）。先确保命令行能正常用：

```bash
codex login        # ChatGPT 账号或 API key 均可
codex exec "hi"    # 能正常回复即可
```

### 1b.（可选）准备 OpenCode CLI

要用 OpenCode 页签，服务端电脑上需安装 OpenCode 并登录（`opencode --version`、`opencode models` 能正常输出）。服务端每轮以 `opencode run --format json` 非交互运行，prompt 走 stdin；Windows 上会自动定位真 `opencode.exe`（npm 的 `.cmd` shim 也能处理），找不到时可用环境变量 `OPENCODE_BIN` 指向可执行文件。CLI 缺失/未登录/模型不可用会在手机上显示可读错误，不会挂起或静默空回复。

### 1c.（可选）准备 Claude Code

Claude Code 接在现有会话页第三个页签，使用服务端依赖中的 Claude Agent SDK `0.3.335`（对应 Claude Code `2.1.335`）。默认使用 SDK 配套的 CLI；请用运行服务端的同一系统用户完成 Claude Code 登录，或为该用户配置 Anthropic 凭据。需要使用另一个本机 CLI 时可显式设置 `CLAUDE_CLI_PATH`。模型选项沿用 Claude Code 的默认、Sonnet、Opus、Haiku 别名，各账号能用哪些模型以运行结果为准。已有兼容 `claude-routes.json` 可通过 `CODEXF_CLAUDE_ROUTES_PATH` 配置。

Claude Code 会话复用当前 App 的流式聊天、工具卡、原生审批/问询、模型/权限选择和停止入口；默认仅使用其自身的记录续聊。不会自动导入旧 Claude-Flutter 的数据库，不移植旧项目的代理服务。App 刷新以当前服务端存储为准，不读取 Codex 转录；不把 Codex 的账户额度或压缩按钮显示在 Claude 会话上。

> 部署试用前保留数据库备份。旧版服务端不认识新的 Claude 引擎值，不要在已创建 Claude 会话的数据库上直接来回切换旧版服务端。

### 2. 启动服务端

要求 Node.js ≥ 20（CI 用 22）。

```bash
cd server
npm install
npm start          # tsx src/index.ts,监听 0.0.0.0:3005
```

首次启动会在 `~/.codex-flutter-server/config.json` 生成随机访问令牌，并打印监听地址。手机登录需要 **电脑局域网 IP + 该令牌**。

常用环境变量（完整列表见 [server/README.md](server/README.md)）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `CODEXF_PORT` | `3005` | HTTP + WebSocket 端口 |
| `CODEXF_TOKEN` | 自动生成 | 访问令牌（显式指定优先） |
| `CODEXF_DATA_DIR` | `~/.codex-flutter-server` | 数据/配置目录（令牌、SQLite） |
| `CODEXF_PROJECTS_ROOT` | `~/codex-projects` | 项目根目录（子文件夹 = 项目） |
| `CODEXF_CODEX_ROUTES_PATH` | `~/litellm/codex-routes.json` | 自定义模型路由表（可选） |
| `OPENCODE_BIN` | 自动定位 | OpenCode 可执行文件覆盖（Windows 找不到真 exe 时用） |

### 3. 安装手机客户端

自行构建 APK（需 Flutter SDK）：

```bash
cd app
flutter pub get
flutter build apk --release
```

安装后在登录页填入 `http://<电脑IP>:3005` 与令牌即可。

## 开发与验证

合入 develop 前必须全绿（CI 同款，见 `.github/workflows/ci.yml`）：

```bash
# server
cd server && npx tsc --noEmit && npx vitest run

# app
cd app && flutter analyze && flutter test
```

分支模型与提交规范见 [AGENTS.md](AGENTS.md)。

## 已知限制

- **没有逐次审批**：exec 模式下工具调用不能在执行前拦下来问你；越界操作由沙箱先拦，回合结束后再通过「放开沙箱」卡整轮重试
- **不回报费用**：Codex 只给 token，用量面板不显示费用；也没有「缓存写入」和「单轮输出上限」
- **计划进度是推断的**：Codex 的 todo_list 只有完成/未完成，「进行中」取第一个未完成项
- **换模型 / 换权限模式在下一阶段生效**：每阶段是一个新的 `codex exec` 进程，正在跑的那一段不会被热切换
- **没有后台任务面板数据**：Codex 不产生 Claude Code 那种后台 Bash / task 事件，后台任务面板通常为空
- **复制会话**靠拷贝 rollout 文件实现（SDK 没有 fork），**手动压缩**靠一轮带压缩阈值的特殊回合实现
- 多代理协作事件（`collab_tool_call`）尚未进 SDK 类型，按 codex-cli 0.146.1 实测格式解析，CLI 升级后可能需要跟进
- **OpenCode 经 CLI 非交互运行**（`opencode run --format json`）：服务端电脑必须装好并登录 OpenCode CLI（`OPENCODE_BIN` 可覆盖定位）；本版本没有交互式权限审批卡——需要询问的权限在非交互运行里会被拒绝，除非用完全访问的自动批准（显式 deny 仍生效）
- **OpenCode 本地旧会话暂不导入**：只管理经本服务创建的 OpenCode 会话（历史以服务端 DB 为准，重载为 no-op）；剩余额度、子代理面板是 Codex 专属
- **手机桥 MCP 是 Codex 专属**：`AskUserQuestion` / `CronCreate` 等桥工具 OpenCode 调不了；但服务端已排定的定时任务可以触发 OpenCode 会话
- OpenCode 的确切 CLI 版本以服务端电脑实装为准：自动批准 flag 与 `--fork` 按 `opencode run --help` 探测，不支持时如实报错

## ⚠️ 安全提醒

访问令牌是唯一凭证：持有令牌 = 可通过 Codex 在你的电脑上执行任意命令（尤其是完全访问模式）。服务默认监听 `0.0.0.0`，**请只在可信局域网使用，不要裸暴露到公网**；如需公网访问，请套反向代理 + TLS 并使用强令牌。

## License

[MIT](LICENSE)

## ZCode 远控（Android 官方网页入口）

在「会话 → ZCode」粘贴由桌面 ZCode 新生成的 `/remote/v4` 链接。应用用 Android Custom Tabs 打开 ZCode 官方远控网页（[官方使用说明](https://zcode.z.ai/cn/docs/remote-control)），没有支持 Custom Tabs 的浏览器时按 Android 标准行为交给默认浏览器。请在官方页面使用与桌面相同账号、相同地区登录，桌面端保持在线并开启远控。

旧 zRemote 依赖 `hash` 和 `t` 配对；新版按账号授权。这里不搬用旧握手、不读取浏览器凭据，也不把连接链接写入应用设置、发给 CodeX 服务或输出到诊断日志。项目、会话、聊天及模型／权限等可用操作以 ZCode 网页为准；它们不进入其他原生引擎的会话同步、模型目录、上传与统计。不是原生协议适配。

审核时，请用独立测试会话验证：有效链接能打开；未登录时同账号授权后能继续连接；打开测试会话并续聊、按页面可用项验证模型／权限；返回 CodeX 后原生引擎的会话、筛选和新建入口保持不变。不要将真实连接链接放进测试或截图。

## WorkBuddy CLI（独立会话）

WorkBuddy 通过服务端启动本机 CLI，不会接管已经打开的 WorkBuddy 桌面会话。桌面应用已登录不代表 CLI 已登录；请在运行 CodeX 服务的同一系统用户下完成 WorkBuddy CLI 登录。仅检测到 CLI 不证明登录或当前模型可用。CLI 未配置、认证失败或协议不兼容时，客户端会显示实际错误。

在服务端环境配置 `CODEXF_WORKBUDDY_CLI`（官方 WorkBuddy CLI 的绝对路径；可用 `.exe` 或实际 JS 入口，不填桌面启动器），使用 JS 入口且需要指定 Node 时设置 `CODEXF_WORKBUDDY_NODE`。以运行 CodeX 服务的系统用户完成 CLI 登录后，重启服务，在「会话 → 全部 Agent → WorkBuddy」新建测试会话。CLI 和接入规范见 [官方 ACP 文档](https://www.workbuddy.cn/docs/cli/acp)。

当前以默认模型和文本对话为起点。若上游发出兼容的审批请求，手机会显示审批卡；不会自动放行。未验证的附件、模型切换和额外权限档位不伪装成可用；[WorkBuddy Desktop 开放平台](https://open.workbuddy.cn/docs/openapi)路线需独立的官方应用和授权，不复用 PC 桌面令牌。

## 运行中发送

会话正在生成时，点「发送」会先弹出选择框：将消息加入队列，或打断当前回合并发送；取消则保留输入。没有正在运行的回合时，仍直接发送。此操作适用于原生聊天；ZCode 网页内的交互由官方页面处理。
