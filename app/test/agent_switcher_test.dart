import 'package:codex_flutter/api.dart';
import 'package:codex_flutter/session_utils.dart';
import 'package:codex_flutter/ui/agent_switcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('WorkBuddy model response from old backend cannot reuse Codex', () async {
    final api = ZApi(
      baseUrl: 'http://localhost:3005',
      token: 'test',
      http: (method, path, body) async {
        expect(path, '/api/models/grouped?engine=workbuddy');
        return {'groups': [{'id': 'codex'}]};
      },
    );
    final result = await api.modelGroupsInfo(engine: kEngineWorkbuddy);
    expect(result.available, isFalse);
    expect(result.groups, isEmpty);
  });

  test('WorkBuddy does not expose unverified modes or thinking settings', () {
    expect(engineOf({'engine': 'workbuddy'}), kEngineWorkbuddy);
    expect(kEngines, isNot(contains(kZCodeRemoteDestination)));
    expect(permissionModesFor(kEngineWorkbuddy).map((e) => e.$1), ['default']);
    expect(permissionModeLabel('plan', engine: kEngineWorkbuddy), 'CLI 权限');
    expect(supportsThinking(kEngineWorkbuddy), isFalse);
  });

  testWidgets('one hand can find ZCode on a narrow phone via the fixed menu',
      (tester) async {
    tester.view.physicalSize = const Size(342, 738);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AgentSwitcher(
          selected: kEngineCodex,
          onSelected: (id) => picked = id,
        ),
      ),
    ));
    await tester.tap(find.byTooltip('全部 Agent'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'zcode');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'ZCode'));
    await tester.pumpAndSettle();
    expect(picked, kZCodeRemoteDestination);
  });
}
