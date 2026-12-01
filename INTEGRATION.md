# Integration review

The feature/align-claude-flutter branch replaces the old mobile/Express stack with the paired app/Fastify stack. feature/chat-ux is included in merge ancestry; its old-protocol mobile client is superseded by app/, which already supplies delivery state, queuing, reasoning/tool cards and model controls. Do not deploy the old mobile client against the new server.

SQLite was upgraded to 12.x for Node 24 compatibility. The CI runtime remains Node 22. App and server CI passed on GitHub Actions run 46700236539 before publication. Local Windows app-control policies block flutter_tester.exe and Rollup's native module, so local execution was not counted as a pass. Flutter analysis under the newer local SDK reported deprecation notices; CI uses the project's pinned Flutter 3.44.

The new backend uses token login and CODEXF_ settings; migrate deployment explicitly, do not reuse the previous username/password UI or assume database compatibility. See HANDOFF.md and README.md.

