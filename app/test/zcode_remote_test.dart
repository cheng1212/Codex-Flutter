import 'package:codex_flutter/ui/zcode_remote_panel.dart';
import 'package:codex_flutter/zcode_remote_link.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _link = 'https://zcode.z.ai/remote/v4'
    '?sid=example-desktop&mid=example-client&name=%E6%B5%8B%E8%AF%95&app_version=4.1.2';

void main() {
  test('account-based link does not require the old hash and timestamp', () {
    final url = parseZCodeRemoteLink('  $_link  ');
    expect(url?.queryParameters['app_version'], '4.1.2');
    expect(url?.queryParameters['name'], '测试');
    expect(url.toString(), _link);
  });

  test('rejects invalid destinations, missing IDs and ambiguous pairing IDs', () {
    for (final input in [
      'http://zcode.z.ai/remote/v4?sid=demo&mid=demo',
      'https://zcode.z.ai.example.com/remote/v4?sid=demo&mid=demo',
      'https://user@zcode.z.ai/remote/v4?sid=demo&mid=demo',
      'https://zcode.z.ai:8443/remote/v4?sid=demo&mid=demo',
      'https://zcode.z.ai/remote/v3?sid=demo&mid=demo',
      'https://zcode.z.ai/remote/v4?mid=demo',
      'https://zcode.z.ai/remote/v4?sid=demo&mid=',
      'https://zcode.z.ai/remote/v4?sid=demo&mid=demo&sid=again',
      '$_link#not-a-pairing-parameter',
    ]) {
      expect(parseZCodeRemoteLink(input), isNull, reason: input);
    }
  });

  testWidgets('a valid link is sent only after tapping Open', (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ZCodeRemotePanel(openRemote: (uri) async {
        opened.add(uri);
      })),
    ));
    final field = find.byKey(const ValueKey('zcode-remote-link'));
    await tester.enterText(field, _link);
    expect(opened, isEmpty);
    final open = find.text('打开官方远控');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(opened.single.toString(), _link);
  });

  testWidgets('a launch error does not display pairing data', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ZCodeRemotePanel(openRemote: (_) async {
        throw PlatformException(code: 'no_browser', message: _link);
      })),
    ));
    await tester.enterText(find.byKey(const ValueKey('zcode-remote-link')), _link);
    final open = find.text('打开官方远控');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(find.text('打不开远控页面。请检查手机是否安装了可用浏览器。'), findsOneWidget);
  });
}
