# Codex Flutter 开发规范（AGENTS）

## 仓库结构

两端单仓库：

| 路径 | 用途 |
|---|---|
| `app/` | Flutter 安卓客户端（包名 `com.codexflutter.app`，Dart 包 `codex_flutter`） |
| `server/` | Node.js 服务端（Fastify + ws + SQLite），包装 `@openai/codex-sdk`，默认端口 3005 |
| `server/mcp/` | 手机桥 MCP（AskUserQuestion / CronCreate 等），每轮 codex exec 自动挂载 |

**对齐原则**：功能与交互以 Claude-Flutter（v1.5.41）为基准，只换 SDK。不在这里加 Claude-Flutter 没有的功能；Codex 做不到的地方按 Codex 的真实语义改写（如权限模式 → 沙箱），并在 README 的「已知限制」里写明。

## 分支模型（git-flow 简化版）

- `main`：发布线（仓库默认分支）。只接受 develop 的 `--no-ff` 合并 + 版本 tag `vX.Y.Z`（版本号取 `app/pubspec.yaml`）。部署/发版只从 main。
- `develop`：集成线。功能验证通过后合入（还没有时从 main 切出）。
- `feature/<主题>`：从 develop 切出，一个主题一个分支，做完即合即删。
- 例外：文档/CI 类杂项可直接提交 main。

## 日常流程

1. **开工**：`git checkout develop && git checkout -b feature/<主题>`（main 有新提交如文档/热修复时先 `git merge main`）
2. **提交**：中文消息，对齐现有风格：`server:` / `app:` / `server+app:` 前缀 + 一句话讲清动机。改了行为就同时改/补测试
3. **验证**（合入 develop 前必须全绿；CI 同款门禁见 `.github/workflows/ci.yml`）：
   - server：`cd server && npx tsc --noEmit && npx vitest run`
   - app：`cd app && flutter analyze && flutter test`
4. **合入**：`git checkout develop && git merge --no-ff feature/<主题>`
5. **发布**：`git checkout main && git merge --no-ff develop` → 打 tag `v<版本>` → 重启 server → 需要时构建 APK（`cd app && flutter build apk --release`，可放进 `~/.codex-flutter-server/public/` 供手机经 `/download/<文件名>` 下载）
   - **版本号纪律**：每次发版 `app/pubspec.yaml` 的 `version: X.Y.Z+build` 必须**同时递增**（语义化 X.Y.Z + 递增 build 号），不允许同版本号重复发包；版本号在 App 汉堡菜单底部可见

## 改动时的注意点

- **事件词汇以 App 为准**：服务端把 Codex 的 ThreadEvent 翻译成 App 已有的事件（`server/src/protocol/codex-transform.ts`），rollout 补齐的字段在 `rollout.ts`；新增 Codex item 类型先在映射层兜底成通用工具卡，别静默丢
- **Reducer 是纯函数**：`app/lib/state/reducer.dart` 的每个分支都要有单测（`app/test/reducer_test.dart`）
- **权限模式只有四个值**：`default` / `plan` / `dontAsk` / `bypassPermissions`；归一函数在 `server/src/protocol/codex-options.ts` 与 `app/lib/session_utils.dart` 各一份，改一边记得改另一边
- **Codex CLI 升级**：`collab_tool_call` 与 rollout 格式按 codex-cli 0.146.1 实测，升级 `@openai/codex-sdk` 后先跑测试并对拍一轮真实会话

## 禁止

- force push / 改写 main 与已打 tag 的历史
- 把令牌、`~/.codex-flutter-server/` 下的数据库、`codex-routes.json` 里的 API key 提交进仓库

## 其他约定

- 自定义模型路由 `codex-routes.json`（默认 `~/litellm/codex-routes.json`，`CODEXF_CODEX_ROUTES_PATH` 可改）不在 git 内
- Codex 登录与全局配置在 `~/.codex/`，服务端只读复用，不改写 `config.toml`
