# Codex Flutter 安卓客户端

Flutter 客户端连接本仓库 `server/` 的服务端，操作 Codex 会话。先启动服务端并注册管理员（见根目录 README），然后在本目录运行：

    flutter pub get
    flutter run

登录时输入电脑在局域网中的地址、管理员用户名与密码。会话页可查看流式输出、工具调用和权限请求；项目页可查看文件和 Git Diff。

聊天输入框左侧的加号可选择图片、视频和其他文件。图片每次最多 30 张；单文件上限 1 GiB。文件按 4 MiB 分块上传，失败时查询服务端偏移量重试。上传队列按会话保存在手机上，重新打开会话会尝试续传。上传完成后，附件随消息发送给 Codex。

构建可安装的 APK：

    flutter build apk --release

首次使用需让手机能访问 Codex Flutter 服务端。局域网可使用 HTTP；公网连接应配置 HTTPS。
