# WorkBuddy 本机接入实测与云端开发交接

验证日期：2026-12-04（北京时间）。本文更新此前仅检查 PATH 的结论。**能做 Remote 集成，但本机尚未完成可用的端到端聊天；不能宣称已接管桌面。**

## 本轮集成后的追加实测

### 后续修复：正式 CLI 的 ACP 已通

已通过官方 npm 安装方式隔离安装 `@tencent-ai/codebuddy-code@2.188.1` 至
`D:\Tools\WorkBuddyCLI`。有效入口为
`D:\Tools\WorkBuddyCLI\node_modules\@tencent-ai\codebuddy-code\bin\codebuddy`，
由 `D:\Tools\Node\node-v24.22.3-win-x64\node.exe` 执行。

真实 initialize 返回 `protocolVersion=1`、`loadSession=true`，并提供中国站、
国际站等登录方式；通过本项目 WorkBuddyRuntime 发最小消息已返回准确的
未授权错误并正常收尾。已修复路径规划器不接受官方无扩展名 Node 启动器的问题，
补充回归测试。当前剩余卡点是用户在官方页面完成正常 CLI 登录；不能把握手成功
写成模型回复成功，也不能声称独立 CLI 会共享 WorkBuddy 桌面会话和会员额度。

以下为较早的桌面精简包失败记录，仍保留用于对照。

已审核云端 `02dcb42` 的 ACP 适配器，并在本机直接测试：内置 CLI 使用
`--acp --permission-mode default` 收到 ACP 1 initialize 请求后退出码为 0，
没有返回 JSON-RPC 响应。相同入口的帮助虽列出 ACP，并不代表这个桌面裁剪包
可以独立运行该模式。新适配器正确报告失败、发出 complete(exitCode=1)，
没有保存虚假的 provider 会话 ID；已补充“未返回 ACP 协议响应”的具体诊断。

下一步应在本机验证正式独立 CLI 或 SDK 支持的发行入口，完成该入口的登录，
再验收 ACP 初始化与聊天；不能只完成 /login 就认定目前内置入口能够工作。
发布部署暂不配置该已失败的内置入口。APP 提供 WorkBuddy 入口及配置提示，
但 WorkBuddy 真实回复、恢复和取消仍未验收。ZCode 此版是官方网页远控入口，
不是在 CodeX Remote 服务里实现的第五个聊天引擎。

## 本机事实

| 项目 | 本机结果 |
|---|---|
| 操作系统与部署用户 | Windows，用户 84381 |
| 桌面程序 | `D:\Program Files\wb\WorkBuddy\WorkBuddy.exe`，ProductVersion 5.11.3.0 |
| Node | `D:\Tools\Node\node-v24.22.3-win-x64\node.exe`，24.22.3 |
| 内置 CLI | `D:\Program Files\wb\WorkBuddy\resources\app.asar.unpacked\cli\dist\codebuddy-lite-wb.mjs` |
| CLI 包元数据 | `@genie/agent-cli`，2.176.0；不在 PATH，但安装目录中实际存在 |
| CodeX Remote 服务 | 本机 Node 服务，端口 3005；仓库 `Codex-Flutter/server` |

直接执行内置 CLI 的 `--help` 成功。该版本列出 `--acp`、`--serve`（默认 loopback）、`--resume`、`--output-format stream-json`、`--include-partial-messages`、`--model`、`--effort`。这证明入口存在，不证明认证、桌面共享或每项协议均运行成功。内置文件属于桌面安装产物，升级可能移动路径，不能把这个路径硬编码给所有用户。

## 实际聊天测试

在部署用户下以真实网络权限启动内置 CLI，发送唯一目的为连接验证的提示：`Reply exactly WB_REMOTE_OK. Do not use tools.`，使用 `-p`、`--output-format stream-json`、`--verbose`、`--max-turns 1`、`--no-session-persistence`。

观测到的事件顺序：

1. `system/init`，模型 `auto`，`apiKeySource` 为 `www.workbuddy.cn`。
2. `assistant` 文本：`Authentication required. Please use /login command to sign in to your account`。
3. `result`：`subtype=error_during_execution`、`is_error=true`，输入和输出 token 均为 0。

**没有得到 WB_REMOTE_OK，没有模型调用成功证据，也没有实际工具调用。** 未导出桌面令牌、未读取桌面私有数据库。这个结果只证明独立启动此 CLI 时认证不足，不证明桌面用户未登录，不证明桌面产品无法遥控。测试 PowerShell 管道的退出码为 0，开发者必须解析结果事件，不能把外层进程/管道正常结束当作聊天成功。

本机复现（先帮助；登录须在用户本机交互完成）：

```powershell
$wbNode = 'D:\Tools\Node\node-v24.22.3-win-x64\node.exe'
$wbCli = 'D:\Program Files\wb\WorkBuddy\resources\app.asar.unpacked\cli\dist\codebuddy-lite-wb.mjs'
& $wbNode $wbCli --help
# 交互界面提示使用 /login；完成后再执行最小测试。
& $wbNode $wbCli -p 'Reply exactly WB_REMOTE_OK. Do not use tools.' --output-format stream-json --verbose --max-turns 1 --no-session-persistence
```

云电脑无法替代本机完成桌面账号验证。不要把 WorkBuddy 密码或凭据提交到 GitHub，也不要把 CodeX Remote 的登录账号密码当作 WorkBuddy 认证。

## 开发者怎么接

### 目标一：独立 WorkBuddy CLI 引擎

可开展实现。优先评估该版本明确提供的 ACP stdio，以现有服务作为进程适配器：手机 → 已认证的 CodeX Remote 服务 → 本机 CLI 子进程。通过配置指定 CLI 入口及 Node 路径；使用参数数组启动，禁止拼接 shell 命令。服务进程应以实际完成 CLI 登录的 Windows 用户运行。

先处理认证检测与不可用提示，不能默认复用桌面账号。取得登录后依次实测：最小回复、连续两轮、恢复同一会话、逐段文本、取消、权限请求及模型选择。通过后再开放引擎。思考内容只显示上游实际公开的事件；模型列表不能直接把其他引擎的模型复制过来。CLI 帮助中的能力不能代替运行时验证。

REST Gateway 是备选：`--serve`、loopback 绑定、保留认证，由本机服务转发；不要为方便开放无认证公网端口。本轮没有启动 Gateway，也没有验证 REST 或 ACP 往返。CLI 独立会话与桌面会话是否互通仍未知。

### 目标二：遥控已有 WorkBuddy PC 本地助理

**官方提供了这类接口，并非只能模拟点击桌面。** [Open API](https://open.workbuddy.cn/docs/openapi) 的“本地助理 API”覆盖 PC 助理状态、消息发送和历史；[第三方应用接入](https://open.workbuddy.cn/docs/third-party-app) 说明需创建具备相应权限的应用、审核启用并进行 OAuth 2.1 用户授权。

应先完成应用申请，配置回调和所需 scope，服务端保管 client secret、换取/刷新用户授权，再按官方 API 查询 PC 助理状态、发送测试消息和读取历史。云任务的 ACP 通道不能直接当作 PC 本地助理的流式接口；必须分别核实。已有任意桌面会话的续聊、实时增量、取消和模型切换，不能因“有本地助理 API”就宣称全部支持。

本轮没有已配置的第三方应用凭据和该应用用户授权，因此没有请求受保护业务 API。开放平台路线的具体权限获批及本机 5.11.3.0 兼容性仍需实际验证。

## 交付与验收边界

推荐先实现隔离的 CLI 适配器及认证诊断，随后交回本机验证；若用户要求接管现有桌面助理，则优先补齐开放平台授权路线。不要用私有 IPC 或提取桌面令牌来掩盖当前登录缺口。

云端提交时附：准确启动参数、需要的配置名、认证步骤、最小验收脚本和预期事件。不得把“程序存在/帮助成功”写成“聊天成功”。本次只提交交接文档，没有上线第四引擎、部署服务或生成 APK。
