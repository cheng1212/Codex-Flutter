# WorkBuddy 第四引擎：选路与本机验证

基线：CodeX Remote 2.4.0 后的 `main`，`488c609`。PR #4 的 Claude Code 集成已合入，当前无需重做三引擎。本文和探测脚本只做接入前验证，不新增引擎、不部署、不改数据库。

## 两条路径

| 路径 | 已证实 | 尚未证实 |
|---|---|---|
| WorkBuddy Code CLI | 官方公开 HTTP API 有会话列表、运行流、取消；完整有状态交互另有 ACP。官方 Agent SDK 也提供创建／恢复会话和流式能力。 | 本机 CLI 是否安装、登录、可用模型、版本实际暴露的能力；桌面会员及会话是否互通。 |
| Windows WorkBuddy 桌面 | 官方有 WorkBuddy 移动端「连接电脑」，能续接桌面会话。 | 这一功能是否为第三方提供受支持的本地接口，用户当前安装版本是否暴露该接口，以及其现有会话能否由 CLI 或 SDK 接续。 |

2026-12-03 UTC：npm 的 `latest` 为 `@tencent-ai/agent-sdk@0.3.309` 和 `@tencent-ai/codebuddy-code@2.188.1`。这是发布元数据，不是本机版本或实测登录结果。云电脑未发现 CLI 入口，无法替 Windows 验证桌面会话或账号。

资料：[CLI HTTP API](https://www.workbuddy.cn/docs/cli/http-api) • [Agent SDK](https://www.workbuddy.ai/docs/zh/cli/sdk) • [CLI Remote Control](https://www.codebuddy.cn/docs/cli/remote-control) • [桌面多端协同](https://www.codebuddy.cn/docs/workbuddyapp/features/Multidevice)

## 在 Windows 上先运行只读探测

在部署服务的同一 Windows 用户下、仓库根目录执行（要求 Node ≥18）。先只查路径和版本；桌面路径用实际安装位置。

```powershell
node server/scripts/probe-workbuddy.mjs --desktop "<WorkBuddy.exe 的绝对路径>"
```

如有官方安装的 CLI，可用 `--cli-entry` 显式指定实际 `.exe` 或 npm 入口 JS（不是 `.cmd` shim）。只调用 `--version`，不登录。若已经有经用户开启的官方 CLI Gateway，重复上面的命令，加 `--gateway http://127.0.0.1:<实际端口>`。可选凭据只经此进程的 `CODEXF_WB_PROBE_TOKEN` 环境变量传入；不要在聊天、命令参数、仓库或报告里贴凭据。探测不启动 Gateway，不访问非 loopback 地址，也不跟随重定向。

只有需要检验桌面和 CLI 是否共享会话时，创建一个不含隐私内容的桌面测试会话；若官方 UI 或受支持的导出功能提供了会话 ID，可把该测试 ID 通过 stdin 交给脚本，加 `--desktop-session-stdin`。脚本只记录是否列到，不报告 ID、会话名、正文、凭据或原始错误。

- `reportedOk` 只证明服务回应，不证明用户已登录或模型可调用。
- `openapi.declared` 只说明该服务公布的方法，不代替实测。
- `listed: true` 只证明列表能看到同一个已知测试 ID；不能单凭列表宣称能续聊。若 API 返回未识别结构则为 `null`。未列出也不等于已证明不互通，需核对账户、工作目录等边界。

## 选路门槛

1. **桌面接管**：只有确认公开、受支持的能力后，再用同一测试会话核实：桌面先发送一轮；服务端续一轮；桌面重新打开看到这轮，且能够取消与区分失败。分别确认账号来源、模型可用性和权限语义。不接私有 IPC、不读桌面数据库、不复用未公开授权。
2. **CLI 独立引擎**：如果不能证明桌面接管，采用 **WorkBuddy Code (CLI)** 名称，明确独立安装和登录，默认不导入桌面会话。对完整聊天（双向流、恢复、审批）优先评估正式 ACP；仅在证明所需能力后才选 REST 或 SDK。附件与超大文件先按上游实测能力开放；未知或不支持明确报错，不跳过。
3. **两条路径都未通过时**：不要往 2.4.0 的三引擎 UI 塞一个只会报错的选项卡。先拿上述探测结果，再做真实账号下的两轮、恢复、取消和新旧引擎隔离验证。

探测脚本在云端执行过语法检查、帮助及无参数入口；没有运行 Windows 分支，没有登录、请求模型或执行运行时测试，也没有编译或打包 CodeX Remote。
