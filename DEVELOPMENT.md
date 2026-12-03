# Developer setup and API contract

## Environment

Install Node.js 20+, Flutter (see `app/pubspec.yaml`, current version 2.0.0+1), Android SDK, and Codex CLI. Log in with your own Codex account. This repository does not include credentials, tokens, databases or SDK installations.

There is no `.env.example`; server configuration is via environment variables (see `server/README.md`, e.g. `CODEXF_TOKEN`, `CODEXF_PORT`, `CODEXF_DATA_DIR`, `CODEXF_PROJECTS_ROOT`) or the generated `~/.codex-flutter-server/config.json`. The server does not load a root `.env`.

Run `npm install` in `server/`, then `npx tsc --noEmit`, `npm test` (vitest) and `npm run dev` (`tsx watch src/index.ts`). Production: `npm start` (`tsx src/index.ts`, listens on 0.0.0.0:3005). Run `flutter pub get` in `app/`, then `flutter run` or `flutter build apk --release`.

## Authentication

There is no username/password auth and no `POST /api/auth/register|login`. The server generates a single access token on first start, stored in `~/.codex-flutter-server/config.json` (`CODEXF_TOKEN` overrides it). Send `Authorization: Bearer <token>` on REST calls. WebSocket: connect to `ws://<host>:3005`, then send `{"type":"auth","token":"..."}` as the first message; the server replies `{"kind":"authenticated"}` or `{"kind":"error","content":"unauthorized"}` and closes the connection. A 401 from REST (or `unauthorized` over WS) means the token is wrong or stale — re-enter the token on the login page.

## REST

All paths below are under `http://<host>:3005` and require the Bearer token except `GET /api/health`.

- GET /api/health: server health (version, uptime, running sessions, weak-token flag). No auth.
- GET /api/models, GET /api/models/grouped: model catalog / grouped catalog. `?engine=` defaults to `codex` (invalid values → 400). Codex reads the local `models_cache.json` and entries carry effort options; presence is not a guarantee of account availability. `?engine=opencode` probes `opencode models` (bounded timeout, ~30s cache): `/api/models` returns `string[]` (default first), grouped returns `{groups:[{id,label,models:[{id,label,description?}]}], engine:'opencode', available, error?, version?}` with no `efforts` on OpenCode entries. Codex grouped keeps `{groups}` and adds `engine:'codex', available:true`.
- GET /api/sessions: session list (with `isRunning` / `awaitingApproval` badges). Every row carries `engine: 'codex'|'opencode'` (existing sessions migrate/default to `codex`).
- POST /api/sessions: `{"title","cwd","model","engine"}` → new session; `engine` defaults to `codex`, invalid values → 400. Engine is immutable: PATCH with a different/invalid `engine` → 400.
- GET/PATCH/DELETE /api/sessions/:id: detail / update (title, isPinned, model, permissionMode, cwd, archived, tags) / delete.
- POST /api/sessions/import-local: import local Codex CLI sessions from disk.
- POST /api/sessions/batch-delete: `{"ids":[...]}` → `{deleted, missing}`.
- GET /api/sessions/:id/messages?limit=&offset= / &beforeSeq=: paged history. Rows carry the full outbound event (including `seq`) in `meta`; user image messages carry the `images` data-URI list there.
- POST /api/sessions/:id/reload: rebuild history from the on-disk CLI transcript (idempotent), returns `{ok, merged}`. OpenCode sessions are DB-authoritative: reload is a no-op `{ok:true, merged:0}` and never reads Codex rollouts.
- GET /api/sessions/:id/export: session as Markdown, returns `{filename, markdown}`.
- POST /api/sessions/:id/fork: copy a session (messages + config, including `engine`); OpenCode forks use the provider id with `--fork` on the first turn when the CLI supports it.
- POST /api/sessions/:id/files: single-shot file upload, JSON fileName/dataB64 (base64), max 50MB decoded (bodyLimit 72MB); stored under the session cwd's uploads/ and returns ok/path/fileName/size. This is the 5MB-and-under fast path.
- Chunked resumable upload v1 (self-built, 4MiB chunks, 1GB cap, no tus): POST /api/sessions/:id/uploads (init, 201 with uploadId/chunkSize/totalChunks/have/expiresAt; 507 when disk free is under size x 1.2; max 2 concurrent uploads per session), GET /api/sessions/:id/uploads/:uploadId (status, have computed from chunk files on disk), PUT .../chunks/:index (octet-stream, bodyLimit 5MiB, 60s timeout), POST .../complete (409 missing chunks, 422 SHA-256 mismatch, renames into cwd/uploads/), DELETE .../:uploadId (idempotent cancel), GET /api/sessions/:id/uploads (list). Temp state lives in <dataDir>/upload-tmp/<uploadId>/ (meta.json + offset-written .part + chunk-<i> markers); incomplete uploads expire after 24h (startup + hourly sweep); deleting a session also removes its upload-tmp entries and cwd/uploads/.
- POST /api/sessions/:id/ask: phone-bridge `AskUserQuestion` long-poll (409 when the session is not running).
- GET /api/sessions/:id/usage: per-session usage (tokens / cost / context).
- GET /api/sessions/:id/backgrounds, GET /api/sessions/:id/subagents, GET /api/sessions/:id/subagents/:agentId/messages: background tasks, subagent list and subagent transcript (subagents are Codex-rollout only; OpenCode returns empty).
- GET /api/projects, POST /api/projects, PATCH/DELETE /api/projects/:name: project directories (subfolders of the projects root).
- GET/POST /api/crons, GET /api/crons/:id/runs, PATCH /api/crons/:id, DELETE /api/crons/:id, POST /api/crons/:id/run, POST /api/crons/:id/restart: cron tasks (the server scheduler scans every 30s; a one-shot task is only marked fired after a successful trigger, a skipped run is retried on the next scan).
- GET /api/usage?range=today|1d|7d|30d|all: global usage aggregation (calendar-day boundaries).
- POST /api/server/restart: self-restart (replies 202 first, then the process restarts in ~5–10s).

REST responses are plain JSON objects (no `{success:true,data:...}` envelope); the app's `ZApi` client (`app/lib/api.dart`) is the reference wrapper, including the 20s default timeout (60s per upload chunk, 120s for the legacy fast-path file upload) and the `onUnauthorized` callback. `chat.send` accepts optional `imagePaths: string[]` (server-validated: must live under the session `uploads/` or `chat-images/`, max 30, over-limit returns an error rather than truncating; never combined with data-URI `images`).

## WebSocket

Connect to `ws://<host>:3005`, authenticate with `{"type":"auth","token":"..."}` (see Authentication), then:

```jsonc
{ "type": "chat.subscribe", "sessions": [{ "sessionId": "...", "lastSeq": 0 }] }
{ "type": "chat.send", "sessionId": "...", "content": "Hello", "images": ["data:image/..."],
  "options": { "model": "...", "permissionMode": "...", "thinking": "high" } }
{ "type": "chat.permission-response", "sessionId": "...", "requestId": "...", "allow": true, "message": "", "rememberTool": false }
{ "type": "chat.abort", "sessionId": "..." }
{ "type": "ping" }
```

Incoming kinds:
- authenticated / pong / subscribed / replay: handshake and reconnect catch-up (`subscribed.pending` carries pending approval requests; `replay` re-sends events after `lastSeq`). Ignore duplicate sequence numbers; run cursors keep increasing.
- text / thinking / tool_use / tool_result / error / usage / complete: persisted events (each with `seq`). `complete` is the terminal event of a run (`{exitCode, aborted}`).
- stream_delta / thinking_delta: incremental stream (not persisted).
- permission_request / permission_resolved: sandbox-release / plan-approval / AskUserQuestion cards.
- session_created: Codex thread id (persisted, used for resume).
- sessions_dirty: seq-less broadcast that the session list changed.
- context_usage / context_compacted: live context usage and compaction boundary.

Model / permissionMode choices are sent with every `chat.send` and stored per session on the server. Cross-device preference synchronization is not implemented. The server picks the runtime by the session's `engine` (Codex SDK vs `opencode run --format json` with the prompt on stdin) and refreshes config from the DB on every send; thinking level is ignored for OpenCode. `GET /api/rate-limits?engine=opencode` returns empty windows with `available:false` (rate limits are a Codex rollout snapshot). Deleting an OpenCode session best-effort deletes the provider session via CLI without blocking or failing the app delete, and never writes a Codex import tombstone.

## Remote access

Another developer should run their own backend and log into Codex locally. Your machine's 192.168.x.x address is reachable only on a suitable local network/VPN. Sharing source on GitHub does not publish a running API. To access your server externally requires an explicitly configured reachable endpoint, authentication and HTTPS.

## Validation and limits

Before merging, run the checks from `AGENTS.md`: server `npx tsc --noEmit && npm test` (`vitest run`), app `flutter analyze && flutter test`. OpenCode runs through the installed CLI on the server machine (Windows included; `OPENCODE_BIN` overrides resolution, `.cmd` shims are handled): it must be installed and logged in there. There is no interactive permission approval card for OpenCode in this version (ask is rejected in non-interactive runs unless bypass auto-approve is on; explicit deny rules still apply), no OpenCode local-session import yet, and bridge MCP tools are Codex-only although server-scheduled crons can trigger OpenCode sessions. The exact OpenCode CLI version on the user's machine is unverified until his run. The current app version is 2.0.0+1 (`app/pubspec.yaml`); bump `version: X.Y.Z+build` on every release. No physical-device UI acceptance test has been completed. Development dependency audit still reports issues; production-only audit reported zero at review time.

## App chat (2.0.0)

The chat screen lives in `app/lib/` (not `mobile/`):

- `state/reducer.dart`: pure Dart timeline. Converts REST history and WebSocket events into rows: user bubbles (with `images` data-URI thumbnails rebuilt from REST `meta`), assistant Markdown, thinking, tool cards (same `toolId` updates in place), notices. Covered by `app/test/reducer_test.dart`.
- `state/zapp.dart`: app state (`ZApp`). Run phase, send queue (messages sent while a run is active wait and flush on complete / reconnect; queued messages carry `filePaths`/`imagePaths` fields, file paths are baked into the message text only at dispatch, image paths go out as WS `imagePaths`), `sendChat` / `enqueue`, chunked resumable upload (`UploadTask` state machine pending/running/paused/processing/ready/failed/cancelled, 4MiB streaming chunks via `File.openRead`, server-confirmed progress, per-chunk retry with backoff, pause/resume/cancel, `SharedPreferences` persistence so App-kill/restart resumes from `status`; 5MB and under still uses the legacy `/files` fast path). `state/slices/` holds the extracted slices (queue, chat history).
- `ui/chat_page.dart` / `ui/chat_panels.dart` / `ui/rows.dart`: reverse list anchored at the newest message, day separators, working indicator with elapsed time, connection banner, permission card, model sheet and permission sheet.
- `ws.dart`: WebSocket client — auth → subscribe (seq resume) → heartbeat → exponential-backoff reconnect with resubscribe.
- `api.dart`: REST client (`ZApi`, Bearer token, 20s default timeout, 60s per upload chunk, 120s for the legacy fast-path file upload); chunked-upload methods `uploadInit`/`uploadStatus`/`uploadChunk`/`uploadComplete`/`uploadCancel`/`uploadList`, with a raw-binary channel (`RawBody`, octet-stream) separate from the JSON-only `_call`.

Run `flutter analyze` and `flutter test` in `app/`. If the test runner fails with a WebSocket 404 behind an HTTP proxy, set `NO_PROXY=127.0.0.1,localhost`.
