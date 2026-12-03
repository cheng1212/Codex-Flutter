# WorkBuddy Remote 接入交接（2026-12-04）

## 用户决定与分工

用户希望在现有 CodeX Remote 安卓客户端中增加 WorkBuddy 遥控能力。先做 WorkBuddy，zCode / zRemote 暂不纳入本轮。云端开发者负责调研、实现、测试及提交功能分支；本机接手者负责审核、必要修复、合并、数据库备份、部署与 APK 打包。本文是任务交接，不是已实现或已验证成功的声明。

## 从这里开始

仓库：https://github.com/cheng1212/Codex-Flutter 。先 fetch 全部分支并读取最新 main、AGENTS.md、README.md、DEVELOPMENT.md；develop 落后 main 时先同步，再从 develop 创建 feature/workbuddy-engine。当前应用品牌 CodeX Remote，包名 com.codexflutter.app，三引擎为 codex / opencode / claude，最近发布 v2.4.0。旧 HANDOFF.md 仍保留早期架构说明，以当前代码和本文为准。

目标是在现有 UI 与协议下增加第四引擎 workbuddy，复用会话、聊天、Markdown、上传和状态交互，不另起一套客户端或重做现有主题。引擎字段是会话不可变归属，任何 provider session ID、历史导入、模型、删除操作不能跨引擎解读。

## 已确认事实与尚未确认事项

本机确实运行 WorkBuddy 桌面端：D:\Program Files\wb\WorkBuddy\WorkBuddy.exe；resources 中有 app.asar、app.asar.unpacked、vendor、wb-guest-sdk、workbuddy-editor-sdk-supervisor.exe。未发现 PATH 上有 codebuddy 命令。没有做桌面会话 API 探测、SDK 实际请求或登录复用验证。

官方站点同时展示 WorkBuddy 桌面产品、WorkBuddy Code CLI、Enterprise；命名相近不代表安装、凭据、套餐、模型与会话互通。不能把 CodeBuddy/WorkBuddy Code 文档直接当作此桌面版本的接口证明。

正式资料（2026-12-04 查询，实施时再核实版本）：

- Agent SDK：https://www.workbuddy.ai/docs/zh/cli/sdk 。TypeScript 包 @tencent-ai/agent-sdk，文档标注 Preview，支持流式消息、多轮、恢复会话、工具权限与 MCP。SDK 的配置加载行为需要单独核实，不要假定与直接运行 CLI 相同。
- CLI HTTP API：https://www.workbuddy.cn/docs/cli/http-api 。Beta；包含 POST /api/v1/runs、GET /api/v1/runs/:runId/stream（SSE）、POST /api/v1/runs/:runId/cancel、会话、文件与模型等相关接口。鉴权示例需 X-CodeBuddy-Request: 1 和 Bearer 凭据。仅本机调用可以使用的权限选项不能当作局域网调用也支持。
- 官方 Remote Control：https://www.codebuddy.cn/docs/cli/remote-control 。CLI Gateway 提供远程访问，Beta。
- 桌面助理说明：https://cloud.tencent.com/document/product/1831/134392 。描述 IM 渠道远程任务；这不是自定义 Android 客户端可直接复用接口的证明，远程任务和普通桌面会话也存在差异。

## 实现前必须给出的可行性结论

先验证以下两条路径，选有证据支持的方案：

1. SDK / CLI 适配：由我们的 Node 服务驱动 WorkBuddy Code，APP 作为第四引擎使用。这不自动等于接管已打开的 WorkBuddy 桌面会话。
2. 桌面 Gateway / 正式本地接口：确认本机安装版本确实提供可用接口，能否共享桌面登录、模型、现有会话和执行环境。

交接中必须明确：实际控制的是哪种产品/进程，是否复用桌面登录和会员，能否读取与续聊桌面会话，哪些能力尚未验证。优先正式受支持的接口；不要用屏幕点击来代替聊天引擎。若桌面接管做不到，可以交付明确标注的 CLI/SDK 引擎适配，但不能宣称完整桌面遥控已实现。

云端缺少用户本机环境时，提供可运行的本机探测脚本与验证步骤，输出版本、可执行路径、能力和脱敏错误，不输出 token、API key、密码或完整凭据内容。不要臆造桌面可执行文件路径、SDK 参数、模型和权限模式。

## 接入位置与行为要求

- server/src/engine.ts、db.ts：新增 workbuddy，旧会话默认归属和迁移需保持兼容；SQLite 迁移必须有测试。
- server/src/index.ts 与 gateway/ws-gateway.ts：运行时工厂、模型与权限更新、取消、会话广播正确分流。恢复/复制/删除只调用本引擎。
- 参考 server/src/opencode/ 和 server/src/claude/ 增加独立适配目录；复用现有 ProtocolEvent 与 RunRegistry，避免全局变量串会话。
- server/src/models.ts、http-routes.ts：模型列表及真实可用状态。目录静态可见与账号可调用要区分；凭据缺失/CLI 缺失返回清晰错误，不假装已登录。
- app/lib/session_utils.dart、api.dart、state/slices/models_slice.dart、state/zapp.dart 和 UI：增加引擎栏、模型分组与引擎状态；会话模型与权限持久化；不向不支持的引擎展示虚假的推理强度、额度或审批。
- 发送后持续显示等待连接、已发送/已接收、生成/思考、失败原因、完成；只有后端确认才能标已接收。错误和取消都须结束 busy 状态。
- 流式文字/公开思考摘要/工具调用映射到现有渲染；Markdown、代码块、问答顺序、消息去重、历史恢复保持一致。每轮恰好一个 complete，断线可重连，旧请求不能覆盖新会话。
- 用户重视 20–30 张图片与 1 GiB 文件。沿用现有分块续传链路；先确认 WorkBuddy 能读取哪些附件、大小限制和存储路径。超过上游能力明确报错，不能静默截断或假装模型已读大视频/大文件。
- 权限模式按上游真实能力映射；无法交互审批要明确，不能把工作区模式暗中提升成完全访问。审批超时/中止/断线要清理等待卡和子进程。

## 本机环境约束

运行服务为 Windows、Node 在 D 盘，主服务端口 3005，数据目录 D:\Tools\CodexFlutter\data。登录是账号密码换 token，凭据只在本机，不在仓库。模型调用通过用户真实登录和配置，不能假定云端环境有相同凭据。

已有经验：SDK 自带 CLI 与桌面 CLI 可能版本不同；OpenCode 曾因独立 XDG 数据目录丢失桌面登录，另因 run --dir 在 v2.4.4 不受支持导致无法发送。WorkBuddy 同样必须核对版本、真实路径、工作目录参数、配置加载和账号来源。

代码和配置应可跨机器部署，不写死本机 CLI 路径。新工具/缓存优先放 D 盘，路径由环境变量配置。不要动用户桌面数据库或重新登录/退出其现有账号来试错；先备份并提供步骤。

## 测试与交付门槛

云端运行并保留结果：server 下 npx tsc --noEmit、npx vitest run；app 下 flutter analyze、flutter test。mock 测试不能作为真实登录/真实模型可调用的证据。

新增测试覆盖：引擎迁移隔离、模型目录缺失/超时、流增量与最终文本去重、两轮对话、会话恢复、切模型生效、断线重放、取消与恰好一次完成、权限批准/拒绝/超时、附件路径边界。对 SDK/CLI 传参做真实版本探测，不只对照 fake 参数。

本机验证脚本应能执行：健康检查 → 登录/能力检查 → 新建测试会话 → 连续两轮最小回复 → 改模型 → 取消 → 重新加载历史；报告实际引擎、CLI/SDK 版本、模型、事件类型和结果。没有凭据时把它标为待本机验证，不能报告通过。

提交到 feature/workbuddy-engine（或明确命名的 review 分支），不要直接更新 main、不要 force push。提交说明包括：基于哪个 commit、所选接入路径、模型/权限映射、配置变量、迁移、测试结果、真实验证与已知限制。代码行为变化要同时更新文档与测试。

版本号由本机审核发布时统一递增；云端无需部署本机服务或生成 APK。用户确认的分工是：云端写实现 → 本机审核修复/合并 → 备份与部署 → ARM64 APK → 桌面及下载目录。当前本机 Windows 应用控制会阻止部分编译/测试工具，跨环境 CI 是审核门禁；最近 APK 为 ARM64 专用包。

## 可直接转给云端开发者的话

请先读 WORKBUDDY-HANDOFF.md 和 AGENTS.md，在最新 main 基础上同步 develop 后建功能分支。先验证用户安装的 WorkBuddy 桌面端与官方 WorkBuddy Code CLI/SDK 是否互通，再给 CodeX Remote 接入 workbuddy 第四引擎。不要把“SDK 能请求模型”说成“已经接管桌面端”。完成实现、测试、配置说明和本机验证脚本后推送功能分支，告知分支与 commit。后续由本机负责审核、合并、部署和 APK，不需要你直接发布 main。
