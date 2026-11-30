# Codex Flutter

Codex 的安卓客户端 + 配套服务端，从 [CloudCLI](https://github.com/cheng1212/CloudCLI) 中单独拆出，只保留 Codex 相关功能，后续只维护本仓库。

| 目录 | 内容 | 技术 |
| --- | --- | --- |
| `mobile/` | 安卓客户端：Codex 会话、流式输出、工具调用与权限请求、模型选择、分块续传附件、项目文件与 Git Diff | Flutter |
| `server/` | 服务端：登录鉴权、项目、Codex 会话与模型、附件上传、文件树、Git、WebSocket 聊天通道 | Node.js ≥ 20 + Express + ws + SQLite |

和 CloudCLI 相比，去掉了网页前端 `web/`，服务端去掉了 Claude / Cursor / OpenCode 供应商以及 Task Master、浏览器、语音、定时任务、用量统计、worktree、Agent API 等客户端用不到的模块。

## 服务端

```bash
cd server
npm install
npm run dev            # 开发模式（tsx）
# 或
npm start              # 编译后运行
```

默认端口由 `SERVER_PORT` 环境变量决定（本项目惯例 3005），手机需能访问这台电脑的局域网地址。本机需已安装并登录 Codex CLI（`codex login`）。

首次使用先注册管理员账号（只能注册一次）：

```bash
curl -X POST http://localhost:3005/api/auth/register \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"你的密码"}'
```

电脑上用 Codex 打开过的目录会自动同步成项目；也可以手动添加：

```bash
curl -X POST http://localhost:3005/api/projects/create-project \
  -H "Authorization: Bearer <登录拿到的 token>" \
  -H "Content-Type: application/json" \
  -d '{"path":"/path/to/your/project"}'
```

健康检查：`GET /health`。

## 安卓客户端

```bash
cd mobile
flutter pub get
flutter run                  # 调试
flutter build apk --release  # 打包 APK
```

登录时填服务端地址（如 `http://192.168.1.10:3005`）、用户名和密码。局域网可用 HTTP，公网请配 HTTPS。

## 客户端用到的接口

- `POST /api/auth/login`
- `GET /api/projects`
- `GET /api/providers/codex/models`
- `GET|POST|PATCH|DELETE /api/providers/sessions…`
- `/api/assets/uploads…`（4 MiB 分块、断点续传）
- `GET /api/file-tree/projects/:id/files|file`
- `GET /api/git/status|diff`
- WebSocket `/ws`：`chat.send` / `chat.abort` / `chat.subscribe` / `chat.permission-response`

## 测试

```bash
cd server
npm run typecheck
npm test
```
