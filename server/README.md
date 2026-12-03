# codex-flutter-server

手机上用 Codex / OpenCode 的本地后端：Codex 包装 [`@openai/codex-sdk`](https://www.npmjs.com/package/@openai/codex-sdk)（底层 `codex exec`），OpenCode 每轮起 `opencode run --format json` 子进程（prompt 走 stdin），两者都翻译成同一套 App WebSocket 事件。会话带不可变 `engine`（`codex`/`opencode`，存量默认 codex），服务端按引擎选 runtime，App 不需要按 SDK 分支。

## 前提

- Node.js ≥ 20
- 本机 Codex CLI 已登录：`codex login`（ChatGPT 账号或 API key）。服务端复用 `~/.codex/` 下的登录、`config.toml`、`models_cache.json` 与 `sessions/`（`CODEX_HOME` 可改位置）
- SDK 自带对应平台的 codex 可执行文件；要用自己装的版本可设 `CODEX_CLI_PATH`
- （可选）OpenCode 页签：本机装好 OpenCode CLI 并登录（`opencode models` 能列模型）。Windows 自动定位真 `opencode.exe`（npm `.cmd` shim 旁找 node_modules 真 exe，实在只有 shim 经 `cmd.exe` 严格引用调用）；`OPENCODE_BIN` 可覆盖

## 启动

```bash
cd server
npm install
npm start          # tsx src/index.ts,监听 0.0.0.0:3005
npm run dev        # tsx watch
```

- **令牌**：首次启动随机生成，存 `~/.codex-flutter-server/config.json`（`CODEXF_TOKEN` 覆盖）。App 登录页填 `http://<电脑IP>:3005` + 令牌；弱令牌（如 `123456`、不足 24 位）启动时告警
- **数据库**：`~/.codex-flutter-server/codex-flutter.db`（SQLite WAL：会话 / 消息 / run / 定时任务）
- **本机会话导入**：启动后异步扫描 `~/.codex/sessions` 的 rollout，导入为 `source=local` 会话；子代理按 `parent_thread_id` 归到父会话

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `CODEXF_PORT` | `3005` | HTTP + WebSocket 端口（同一端口） |
| `CODEXF_TOKEN` | 自动生成 | 访问令牌 |
| `CODEXF_DATA_DIR` | `~/.codex-flutter-server` | 数据/配置目录 |
| `CODEXF_PROJECTS_ROOT` | `~/codex-projects` | 项目根目录：子文件夹 = 项目 |
| `CODEXF_PUBLIC_DIR` | `<data>/public` | 免鉴权静态分发（`/download/:name`，放 APK） |
| `CODEXF_WEB_DIR` | `<data>/web` | 可选：目录非空则挂 SPA 静态托管 |
| `CODEXF_CODEX_ROUTES_PATH` | `~/litellm/codex-routes.json` | 自定义模型路由表（可选） |
| `CODEXF_APPROVAL_TIMEOUT_MS` | `600000` | 「放开沙箱」卡超时与静默看门狗间隔（问询卡 / 计划卡不超时） |
| `CODEXF_ALLOWED_ORIGINS` | `http://localhost:*,http://127.0.0.1:*` | CORS 白名单（只影响浏览器；App 不受限），逗号分隔，`*` 全放行 |
| `CODEX_HOME` | `~/.codex` | Codex CLI 目录 |
| `CODEX_CLI_PATH` | SDK 自带 | codex 可执行文件覆盖 |
| `OPENCODE_BIN` | 自动定位 | OpenCode 可执行文件覆盖 |

`CODEXF_URL` / `CODEXF_SESSION_ID` 由服务端注入给手机桥 MCP 子进程，不需要手动设。

## 模型

- **默认**：不传 `--model`，用 `~/.codex/config.toml` 的 `model`
- **官方目录**：读 `~/.codex/models_cache.json`（含每个模型支持的 reasoning effort）；缓存没生成时退回内置目录
- **自定义路由**：`codex-routes.json` 的 `routes` / `providers`，只有显式列出的模型才注入 `model_provider`，按 provider 分组显示
- App 的「思考等级」= `model_reasoning_effort`，选项取该模型声明的 efforts
- **OpenCode**（`?engine=opencode`）：`opencode models` 按 provider 分组（首组「默认」= 不传 `--model`），条目无 efforts；探针超时封顶 + 30s 缓存，CLI 缺失/未登录回 `available:false` + 可读 `error`（分组响应带 `engine/available/error?/version?`）

## 权限模式 → 沙箱

`codex exec` 没有逐次审批回调（approval policy 只能是 never），所以权限模式映射为沙箱：

| permissionMode | 沙箱 | 回合末 |
|---|---|---|
| `default` | `workspace-write` | 有操作被沙箱拦下（读 rollout 判定）→ 弹「放开沙箱」卡；允许则以 `danger-full-access` 重跑一轮，「本会话总是允许」后整个会话都给完全访问（内存态，重启即清） |
| `plan` | `read-only` + 计划前缀 | 弹「批准计划」卡（`ExitPlanMode`）；批准后会话落库切回 `default` 执行，拒绝带反馈则重新出计划 |
| `dontAsk` | `workspace-write` | 被拦就算了，不弹卡 |
| `bypassPermissions` | `danger-full-access` | 无；MCP 工具自动批准 |

旧库 / 旧客户端的 `acceptEdits`、`auto` 归一成 `default`（启动迁移 + PATCH 归一）。

OpenCode 映射（无沙箱、无假审批卡）：`default`/`dontAsk` = `build` agent 不自动批准（非交互 ask 被拒，工具错误如实上屏）；`plan` = `plan` agent；`bypassPermissions` = `build` + 按 `opencode run --help` 探测的自动批准 flag（`--auto` 优先，旧版 `--dangerously-skip-permissions`），探不到整轮报错不降级；显式 deny 始终生效。

## 手机桥 MCP

每轮 `codex exec` 的 `--config` 挂上 `mcp/codex-flutter-mcp.mjs`（零依赖 stdio JSON-RPC），给模型补上（**桥是 Codex 专属，OpenCode 调不了**；服务端已排定的定时任务仍可触发 OpenCode 会话）：

- `AskUserQuestion`：手机弹问询卡，阻塞到作答
- `CronCreate` / `CronDelete` / `CronList`：定时任务存进 `crons` 表，服务端调度器每 30s 扫描到点触发（会话在跑则跳过本轮，一次性任务触发即删）

## REST（Bearer token）

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | /api/health | 免鉴权：版本、在跑数、弱令牌标记 |
| GET | /api/models · /api/models/grouped | 模型列表 / 分组；`?engine=codex\|opencode`（缺省 codex，非法 400），Codex 带 efforts，OpenCode 分组带 available/error/version |
| GET/POST | /api/sessions | 列表 / 新建 `{title, cwd, model, engine}`（行带 `engine`；engine 创建定死，PATCH 改引擎 400） |
| GET/PATCH/DELETE | /api/sessions/:id | 详情 / 改（title, isPinned, model, permissionMode, cwd, archived, tags）/ 删除 |
| GET | /api/sessions/:id/messages | 分页历史 |
| POST | /api/sessions/:id/reload · /fork · /ask | 从 rollout 重载（OpenCode 为 DB 权威 no-op）/ 复制会话（带 engine，OpenCode 首轮 `--fork`）/ 问询应答（Codex 专属） |
| GET | /api/sessions/:id/export · /usage · /subagents · /backgrounds | 导出 Markdown / 会话用量 / 子代理 / 后台任务 |
| POST | /api/sessions/:id/files | 文件上传（整包 base64 单次上传，≤50MB 快路径；>5MB 走分块上传） |
| POST | /api/sessions/:id/uploads | 分块上传 init（4MiB 块，≤1GB，201 `{uploadId, chunkSize, totalChunks, have, expiresAt}`；507 磁盘不足） |
| GET | /api/sessions/:id/uploads/:uploadId · /api/sessions/:id/uploads | 分块上传状态（`have` 以磁盘落盘块为准）/ 列表 |
| PUT | /api/sessions/:id/uploads/:uploadId/chunks/:index | 发一块（octet-stream，60s 超时，400 长度不符） |
| POST | /api/sessions/:id/uploads/:uploadId/complete | 拼装完成（409 缺块，422 SHA-256 不符，落盘 `<cwd>/uploads/`） |
| DELETE | /api/sessions/:id/uploads/:uploadId | 取消上传（幂等，不存在也 200） |
| POST | /api/sessions/import-local · /api/sessions/batch-delete | 导入本机会话 / 批量删除 |
| GET/POST | /api/projects · PATCH/DELETE /api/projects/:name | 项目目录 |
| GET/POST/PATCH/DELETE | /api/crons… | 定时任务（含立即运行、运行记录） |
| GET | /api/usage | 全局用量统计（token） |
| POST | /api/server/restart | 远程重启服务 |

## WebSocket 协议（ws://host:3005）

客户端 → 服务端：

```jsonc
{ "type": "auth", "token": "..." }
{ "type": "ping" }
{ "type": "chat.subscribe", "sessions": [{ "sessionId": "...", "lastSeq": 0 }] }
{ "type": "chat.send", "sessionId": "...", "content": "...", "images": ["data:image/..."],
  "options": { "model": "...", "permissionMode": "...", "thinking": "high" } }
{ "type": "chat.send", "sessionId": "...", "content": "...", "imagePaths": ["/abs/path/uploads/1234_photo.jpg"] } // 已落盘图片(分块上传产物):服务端校验 uploads//chat-images/ 前缀,最多 30 张,不与 images 混发
{ "type": "chat.permission-response", "sessionId": "...", "requestId": "...", "allow": true, "message": "", "rememberTool": false }
{ "type": "chat.abort", "sessionId": "..." }
```

服务端 → 客户端事件（持久化事件带 `seq`，跨 run 单调递增）：

| kind | 说明 |
|---|---|
| authenticated / pong / subscribed / replay | 握手与重连补发（`subscribed.pending` 带待审批清单） |
| session_created | provider 会话 id（Codex 线程 / OpenCode ses_，落库，resume 用） |
| text / thinking / tool_use / tool_result / error | 消息体（持久化）。同一 `toolId` 的 `tool_use` 重发 = 原地更新（todo_list → `update_plan`） |
| stream_delta / thinking_delta | 增量流（不持久化） |
| permission_request / permission_resolved | 「放开沙箱」/「批准计划」/ 问询卡 |
| usage / context_usage / context_compacted | 用量（`totalCostUsd` 恒 0）、实时上下文、压缩边界 |
| complete | 终态 `{exitCode, aborted}`，每 run 恰好一条 |
| sessions_dirty | 无 seq 广播：会话列表变了 |

## Codex → App 事件映射

| Codex item | App 工具卡 |
|---|---|
| agent_message / reasoning | text / thinking（增量走 delta） |
| command_execution | `Bash` |
| file_change | `apply_patch`（结果为补丁 diff，取自 rollout） |
| mcp_tool_call | `mcp__<server>__<tool>` |
| web_search | `WebSearch` |
| todo_list | `update_plan`（同 id 重发） |
| collab_tool_call: spawn_agent | `Task`（子代理面板） |

OpenCode NDJSON（`{type,sessionID,part}`）映射：text→text（同 part 去重/增量 delta）、reasoning→thinking、tool_use 按工具名翻译（bash→`Bash`、todowrite→`update_plan`、task→`Task`、question→`AskUserQuestion`、edit/write 保留原生名）、step_finish 聚合 usage/cost（contextWindow 未知记 0）、error→error；每轮恰好一条 complete，resume 目标不存在且无有用事件时 fresh 重试一次。

## 测试

```bash
npx tsc --noEmit && npx vitest run
node scripts/smoke.mjs <sessionId>         # 对活服务端跑一轮(读 ~/.codex-flutter-server/config.json)
node scripts/smoke-abort.mjs <sessionId>   # 中止冒烟
```

## 已知限制

- 没有逐次审批：越界操作先被沙箱拦下，回合结束后整轮提权重试
- 不回报费用、缓存写入、单轮输出上限；`maxOutputTokens` 恒 0
- 换模型 / 权限模式从下一个 exec 阶段生效（`setModelLive` / `setPermissionModeLive` 为空操作）
- todo_list 无「进行中」状态，按第一个未完成项推断
- 复制会话 = 拷贝 rollout；手动压缩 = 一轮 `model_auto_compact_token_limit=1` 的特殊回合
- `collab_tool_call` 不在 SDK 类型里，按 codex-cli 0.146.1 实测格式解析
- 不产生后台任务事件（`task_*`），后台任务面板通常为空
- OpenCode 经 CLI `run --format json` 非交互运行：服务端电脑须装好并登录 OpenCode（`OPENCODE_BIN` 覆盖定位）；无交互式权限审批卡（ask 被拒，除非完全访问自动批准，显式 deny 仍生效）；暂不导入 OpenCode 本地旧会话（DB 历史权威）；剩余额度/子代理面板 Codex 专属；桥 MCP 工具 Codex 专属（服务端定时任务可触发 OpenCode 会话）；删除 OpenCode 会话仅 best-effort 删 provider 会话，失败不挡 App 删除；确切 CLI 版本以服务端电脑实装为准，未实机验证前自动批准/`--fork` 按 help 探测、缺失如实报错

### WorkBuddy CLI（ACP）

WorkBuddy 入口使用 **独立 CLI 会话**，不接管已打开的桌面会话，不复用桌面登录。
在运行 CodeX Remote server 的同一 Windows 用户下设置：

- `CODEXF_WORKBUDDY_CLI`：实际支持 ACP 的官方 CLI 绝对路径；不要填写 .cmd/.bat。
  支持官方 npm 包的无扩展名 Node 启动器 `bin/codebuddy`（校验 Node shebang，
  由 Node 运行），保留发行版自身的初始化逻辑。
  本机桌面 5.11.3.0 内置 `codebuddy-lite-wb.mjs` 虽列出 ACP 帮助，实测
  初始化请求后却正常退出且没有协议响应，暂不能据此作为可用入口。
- `CODEXF_WORKBUDDY_NODE`：可选，执行 .mjs/.js/.cjs 的 Node 绝对路径。
  未设置时使用当前运行 server 的 Node。
- 先在同一 Windows 用户下手动打开该 CLI 完成 `/login`，再重启本服务。
  模型目录「可用」仅指 CLI 路径通过检查，不能证明账号登录或真模可用。
  本机另装的正式 CLI 2.188.1 已完成 ACP 1 握手，宣告支持会话恢复；
  通过项目适配器发送测试消息得到明确的未登录错误，仍需用户完成 CLI 登录。
  这不证明桌面会话或会员额度与独立 CLI 互通，真实模型回复尚待验证。

运行时通过参数数组启动 `--acp --permission-mode default`，Ubuntu/Windows
均不拼接 shell 命令。每轮新进程，按现有 CLI 会话 ID 恢复；收到复读历史不会
再次写入手机记录。没有恢复能力或原会话报错时不自动创建替代会话。
审批使用 CLI 提供的本轮授权选项，不自动批准，不写入记住权限。
当前只支持文字及 CLI 默认模型；图片、文件、分叉、任意桌面历史导入和
切换权限档均未开放。已进入 CLI 的会话暂不支持移动工作目录；应用删除
本地会话不会删除上游 CLI 历史。

真机验收：用独立测试会话确认先出现回复、第二轮记得第一轮、重启服务后
能续聊、拒绝及取消都能收尾。若 CLI 能打开但提示认证失败，先按原样检查
实际运行用户，不要修改桌面登录或提取桌面凭据。PC 本地助理 OAuth 开放平台
是另一条授权接入，不在这版 CLI 适配中。
[CLI ACP 官方文档](https://www.workbuddy.cn/docs/cli/acp)
