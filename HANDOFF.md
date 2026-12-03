# Codex Flutter 交接文档（2026-12-01）

> 给接手的 agent / 开发者。先读本文件，再读 `AGENTS.md`（开发规范）和 `README.md`（部署与已知限制）。

## 1. 目标与原则

- 目标：Codex Flutter 在**功能和交互细节**上完全复刻 [Claude-Flutter](https://github.com/cheng1212/Claude-Flutter)（zCode，基准版本 v1.5.41，develop 分支 `981853f`），**只换底层 SDK**：Claude Agent SDK → `@openai/codex-sdk`。
- 先做功能，外观以后再说。
- **不要**补 Claude-Flutter 自己缺的功能（用户明确：以后再说），只把 Codex 这边做完整、做扎实。
- 提交风格：中文，`server:` / `app:` / `server+app:` 前缀 + 一句话动机；边做边提交。
- 编译 APK 由用户那边的人负责。

## 2. 当前状态

- 分支：`feature/align-claude-flutter`，基于 `main`（`59d7074`，旧的 CloudCLI 拆分版），共 17 个提交，已推到 GitHub。
- 尚未合入 `main`，`develop` 分支还不存在。
- server：`npx tsc --noEmit` 干净，`npx vitest run` 156/156 通过；用真实 codex-cli 0.146.1 + 本地假 Responses 服务器端到端跑过：聊天、工具卡、计划、定时任务与问询工具、放开沙箱卡、中止、`/compact`、会话复制。
- app：**没有编译过**（工作环境没有 Flutter），只做了逐行审读。接手第一步：

  ```bash
  cd app && flutter pub get && flutter analyze && flutter test
  ```

### 提交历史（旧 → 新）

| 提交 | 内容 |
|---|---|
| 1e465de | 以 Claude-Flutter v1.5.41 的 `app/` + `server/` 原样导入，替换 `mobile/` 与旧 server |
| 55eb75c | Codex 事件映射层（`codex-transform.ts`）+ rollout 补齐；删 Claude transform / litellm 代理 / 别名槽 |
| 11ac4d4 | SessionRuntime 换成 Codex SDK（对外 API 不变） |
| 51a9e30 | 本地会话导入/重载/子代理面板读 `~/.codex/sessions` |
| 21b21d3 | 模型目录（`models_cache.json` + `codex-routes.json`）、手机桥 MCP、`CODEXF_*` 变量、端口 3005 |
| 2c07847 | App 换 Codex 身份：`com.codexflutter.app`，版本 2.0.0+1 |
| 42d56d1 | 思考等级 → Codex 推理强度（取服务端每个模型的 efforts） |
| 393b435 | Reducer：同 toolId 的 tool_use 原地更新 |
| 571d280 | 权限模式收成四档 |
| 77c405d | 删除定时任务只提示「已删除」 |
| bb4311d | 清 Claude 残留（费用/缓存写/模型锁 UI、诊断脚本、端口文案） |
| 599fbc6 | README / server README 重写，新增 AGENTS.md 与 CI |
| b90f9e9 | 审核修复：问询卡 5 分钟失联（fetch 300s 超时 → node:http）；无人接收的卡撤卡广播 |
| 00a9aac | 审核修复：丢线程标记每轮清零；强裁后丢弃迟到事件并收子进程；PATCH 不清推理强度；错误原文落日志 |
| 866f066 | 性能：rollout 首行元数据缓存、读到换行即止 |
| 7326cb6 | 性能：活跃度检查 5s 内最多全扫一次 |
| d796b4d | 问询卡等待上限对齐 codex 1 小时工具超时（提前 60s 撤卡） |

## 3. 架构速览

```
app (Flutter)  ←─ WebSocket + REST ─→  server (Fastify + ws + SQLite)  ─→  @openai/codex-sdk → codex CLI
                                              └─ server/mcp/codex-flutter-mcp.mjs（每轮挂给 codex 的手机桥）
```

- 协议、seq 锁步、1000 条环形缓冲 replay、纯函数 reducer、代际令牌，全部沿用 Claude-Flutter。
- Claude 专属层被替换的位置：
  - `server/src/protocol/sdk-client.ts`：驱动 Codex SDK（startThread / resumeThread / runStreamed）
  - `server/src/protocol/codex-transform.ts`：ThreadEvent → App 事件词汇
  - `server/src/protocol/rollout.ts`：从 rollout 文件补齐 SDK 流里没有的用量、上下文、补丁、沙箱拦截
  - `server/src/protocol/codex-options.ts`：权限模式 → sandboxMode / approvalPolicy
  - `server/src/local-sessions.ts`：读 `~/.codex/sessions`
- 默认值：端口 3005，数据目录 `~/.codex-flutter-server`，项目根 `~/codex-projects`，变量前缀 `CODEXF_`，登录方式「服务器地址 + 令牌」。

### 事件映射

| Codex item | App 收到 |
|---|---|
| agent_message | 正文 |
| reasoning | thinking |
| command_execution | `Bash` 工具卡（剥掉 `bash -lc` 外壳，带输出和退出码） |
| file_change | `apply_patch` 卡（补丁从 rollout 读，彩色 diff） |
| mcp_tool_call | `mcp__<server>__<tool>` 卡 |
| web_search | `WebSearch` 卡 |
| todo_list | `update_plan`，同 id 重发，计划面板原地更新 |
| collab（spawn_agent） | `Task` 卡 + 子代理面板 |
| 未知类型 | 通用工具卡 |

用量：Codex 报线程累计值，每轮取差值；缓存 token 单独拆出；费用恒为 0，已在 UI 隐藏。

### 权限四档

| 值 | 名称 | 行为 |
|---|---|---|
| `default` | 工作区沙箱 | workspace-write；被拦截的操作在回合末弹「放开沙箱」卡，允许则整轮以完全访问重跑，「本会话总是允许」保持完全访问 |
| `plan` | 计划模式 | 只读 + 只出计划；结束弹 `ExitPlanMode` 卡，批准后切 default 执行，驳回附意见则改计划 |
| `dontAsk` | 沙箱不提权 | 同沙箱，不弹卡 |
| `bypassPermissions` | 完全访问 | 无沙箱；用户自己的 MCP 自动批准 |

旧值 `acceptEdits` / `auto` 在 App、服务端 PATCH、数据库迁移三处都归一成 `default`。

## 4. 已知限制（Codex 本身决定的）

- `codex exec` 没有逐个工具的审批回调：只能回合后整轮提权重跑。
- 没有逐字流式，Codex 整条消息一起发。
- 费用、缓存写入、最大输出 token 不报。
- todo_list 只有完成/未完成，「进行中」取第一个未完成项。
- 中途改模型/权限从下一个 exec 阶段起生效。
- fork 靠复制 rollout 文件；手动压缩靠 `model_auto_compact_token_limit=1` 的特殊回合。
- `collab_tool_call` 还不在 SDK 类型里，按 codex-cli 0.146.1 实测格式解析，升级后要复查。
- 后台任务面板实际不会有内容（Codex 不发 `task_*` 事件）。
- 中止会杀 codex，但它起的子命令（如 `sleep`）可能残留。
- 定时任务/问询工具藏在 Codex 的 `tool_search` 后面，真实模型要先搜才会用。
- 桌面 Codex 占用线程的检查只在 Windows 上生效。

## 5. 待用户拍板 / 建议项（未动）

1. **令牌暴露**：服务端主令牌通过 `--config …env.CODEXF_TOKEN=…` 出现在 codex 命令行，同机其他用户 `ps` 可见。建议改成只能调 `/api/crons` 和 `/ask` 的会话级桥令牌（要改鉴权 hook）。
2. **Claude 残留**：`cron-links.ts`、`recordCronToolUse`、gateway 里的后台任务钩子，Codex 永远用不到。删除需要改 gateway 及其测试。
3. **子代理**：`spawn_agent` 创建即完成，卡片马上显示「已完成」；事件不带 `parentToolUseId`，活动数恒为 0。要读子会话 rollout 才能修，属设计改动。
4. **图片清理**：`<data>/chat-images` 从不清理，但重载会话要用，需要清理策略。
5. **「放开沙箱」误报**：`Permission denied`、`Operation not permitted`、网络错误等模式也会匹配 ssh / git 的普通失败；用户自己开了网络时也可能误触发。可收紧。
6. **计划卡「本会话总是允许」**：会自动批准之后所有计划，与 Claude 版一致，但体验可能出乎意料。
7. **其他决定**：登录从用户名密码改成令牌；包名改了会装成新 App（旧包 `ai.cloudcli.mobile`）；客户端目录 `app/` 而非 `mobile/`；提交作者目前是「Codex Flutter Port」。

## 6. App 侧风险（未编译）

- 审读未发现会挂 `flutter analyze` 的问题，但以下改动从未跑过：reducer 原地更新及其 3 个新测试、session_utils 的推理强度与权限模式测试、`chat_page.dart` 用量区的 collection-if 和 `const modes = kPermissionModes`、`chat_panels.dart`、`crons_sheet.dart`、`api.dart` / `zapp.dart` 的 `deleteCron` 改 `Future<void>`、`panel_utils_test.dart` 夹具。
- 部分测试夹具还用 5190 端口、`deepseek-*` 模型名、`zcode.*` 存储键，无害；内部 `zcode` 标识符（偏好键、类名、通知渠道 id）有意保留以贴近基准。
- 登录页默认局域网 IP 保留了 Claude-Flutter 的 `192.168.31.194`。
- `.github/workflows/ci.yml` 还没在 GitHub 上跑过。

## 7. 建议的下一步

1. 跑 `flutter analyze && flutter test`，修掉报错。
2. 真机连真实 codex 走一遍：登录、新建会话、聊天流、工具卡、计划模式、放开沙箱、中止、定时任务、问询卡、上传、用量、通知。
3. 用户确认第 5 节的决定后再处理对应项。
4. 验证通过后：从 main 切 `develop`，`--no-ff` 合入本分支，再按 AGENTS.md 发版。

## 8. 参考

- 基准仓库：`cheng1212/Claude-Flutter`（develop），其 README / AGENTS.md 有完整功能列表。
- 推送注意：在工作环境里 `git push` 到 github.com 没有凭证；之前是通过 GitHub API（Git Data API）原样推送提交的。在自己机器上正常 `git push` 即可。

## 2026-12-04 WorkBuddy 接入交接
新增任务请先读 [WORKBUDDY-HANDOFF.md](WORKBUDDY-HANDOFF.md)。用户指定云端负责实现，本机负责审核、部署和打包；尚未实现 WorkBuddy 适配。
