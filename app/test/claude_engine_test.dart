import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/session_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('旧服务端的停用引擎不会被误显示为 Codex', () {
    final sessions = [
      {'id': 'legacy'},
      {'id': 'retired', 'engine': 'workbuddy'},
      {'id': 'remote', 'engine': 'zcode'},
    ];
    expect(
      filterSessions(sessions, filter: SessionFilter.all, engine: kEngineCodex)
          .map((row) => row['id']),
      ['legacy'],
    );
  });

  test('Claude 会话与 Codex/OpenCode 是三个独立归属', () {
    expect(kEngines, ['codex', 'opencode', 'claude']);
    expect(engineLabel('claude'), 'Claude Code');
    expect(permissionModeLabel('default', engine: 'claude'), '默认审批');
    expect(permissionModeLabel('default', engine: 'codex'), '工作区沙箱');
    expect(engineOf({}), 'codex');
    expect(filterSessions([
      {'id': 'ce', 'title': 'Claude', 'engine': 'claude'},
      {'id': 'oc', 'title': 'OpenCode', 'engine': 'opencode'},
      {'id': 'cx', 'title': 'Codex'},
    ], filter: SessionFilter.all, engine: kEngineClaude).single['id'], 'ce');
  });

  test('旧服务端即便有默认模型，也不能冒充 Claude 模型目录', () async {
    final api = ZApi(baseUrl: 'http://localhost:3005', token: 'test',
        http: (method, path, body) async {
      expect(path, '/api/models/grouped?engine=claude');
      return {'groups': [{'id': 'codex'}]};
    });
    final result = await api.modelGroupsInfo(engine: kEngineClaude);
    expect(result.available, isFalse);
    expect(result.groups, isEmpty);
  });
}
