# Developer setup and API contract

## Environment

Install Node.js 20+, Flutter compatible with mobile/pubspec.yaml, Android SDK, and Codex CLI. Log in with your own Codex account. This repository does not include credentials, tokens, databases or SDK installations.

Copy server/.env.example to the repository root as .env. The server loads the root .env even when launched from server/. Configure CODEX_CLI_PATH to the local Codex executable used by the SDK. Use a CLI that supports your desired models and reasoning levels; the SDK bundled executable may be older than the desktop executable. Never copy the WindowsApps path from another computer without checking it.

Run npm install in server/, then npm run typecheck, npm test and npm run dev. Production: npm start. Run flutter pub get in mobile/, then flutter run or flutter build apk --release.

## Authentication

First installation: POST /api/auth/register with JSON {"username":"admin","password":"your-own-password"}. POST /api/auth/login uses the same fields and returns a token. Send Authorization: Bearer <token> on REST calls. Connect WebSocket /ws?token=<url-encoded-token>.

## REST

- GET /health: server health.
- GET /api/projects?skipSynchronization=1: project list.
- POST /api/providers/sessions: {"provider":"codex","projectPath":"/absolute/project/path","summary":"Title"}.
- GET /api/providers/sessions/:sessionId/messages: normalized history.
- GET /api/providers/codex/models: model catalog and effort options. The catalog reads the local Codex models_cache.json; presence is not a guarantee of account availability.
- POST /api/assets/uploads: {"name":"file.bin","size":123,"mimeType":"application/octet-stream"}; returns uploadId, chunkSize, offset. Maximum 1 GiB.
- GET /api/assets/uploads/:id: committed offset.
- PUT /api/assets/uploads/:id/chunks/:index: ordered binary chunk, Content-Type application/octet-stream and exact Content-Length, up to 4 MiB.
- POST /api/assets/uploads/:id/complete: returns attachment; completion can be retried.
- DELETE /api/assets/uploads/:id: cancel.

REST responses may use {success:true,data:...}; inspect the existing mobile request() wrapper for unwrapping and token refresh handling.

## WebSocket

Send {"type":"chat.send","sessionId":"...","content":"Hello","options":{"model":"gpt-6.1-sol","effort":"low","attachments":[]}}.

Incoming kinds:
- message_accepted: server accepted the request, not a promise of successful model execution.
- status with text=model_routed and model: effective routed model.
- stream_delta/content, stream_end: reply text stream. Incremental granularity depends on CLI events.
- thinking/content: reasoning summary exposed by CLI, not hidden internal reasoning.
- tool_use, permission_request, error, protocol_error, complete.

Use chat.subscribe with sessions:[{sessionId,lastSeq}] to reconnect. Ignore duplicate sequence numbers. New run cursors remain increasing. Model/effort choices are stored per session in mobile secure storage; server records selections when sending. Cross-device preference synchronization is not implemented.

## Remote access

Another developer should run their own backend and log into Codex locally. Your machine's 192.168.x.x address is reachable only on a suitable local network/VPN. Sharing source on GitHub does not publish a running API. To access your server externally requires an explicitly configured reachable endpoint, authentication and HTTPS.

## Validation and limits

Recent backend build and regression run: 348 passed, 2 skipped. Later chat changes passed TypeScript checks and Codex history tests. Two sequential real WebSocket calls confirmed gpt-6.1-sol then gpt-5.6-sol routing and accepted/stream/end/complete events. Latest Android version is 1.5.0+7; no physical-device UI acceptance test has been completed. Development dependency audit still reports issues; production-only audit reported zero at review time.

## Mobile chat (1.6.0)

The chat screen lives in mobile/lib/chat/ and follows the interaction design of Claude-Flutter's chat page while talking only to this repository's own server API.

- chat_state.dart: pure Dart timeline (no Flutter). Converts REST history and WebSocket events into rows: user bubbles with a delivery state (queued, waiting for connection, sending, delivered, failed), assistant Markdown, thinking, tool cards (same toolId updates in place), notices. Covered by test/chat_state_test.dart.
- cloud_client.dart: run phase (idle, sending, accepted, working, replying, stopping), 15 s acknowledgement timeout that turns a bubble into "failed, retry", an outbox that queues messages while a run is active or the socket is down and flushes them on complete / reconnect, interrupt-and-send, exponential reconnect (1–10 s) with resubscribe, per-session model / effort / permissionMode saved in secure storage and sent with every chat.send.
- chat_page.dart / chat_widgets.dart: reverse list anchored at the newest message, day separators, "n new messages" jump button, working indicator with elapsed time, connection banner with manual reconnect, permission card, model sheet (grouped, with descriptions and effort chips) and permission sheet (default / acceptEdits / bypassPermissions, the last one behind a confirmation).

Run flutter analyze and flutter test in mobile/. If the test runner fails with a WebSocket 404 behind an HTTP proxy, set NO_PROXY=127.0.0.1,localhost.
