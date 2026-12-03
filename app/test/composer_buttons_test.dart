import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/ui/chat_page.dart';

void main() {
  testWidgets('运行中发送弹窗直接提供排队和打断', (tester) async {
    BusySendChoice? selected;
    final selections = <BusySendChoice?>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              selected = await showBusySendDialog(context);
              selections.add(selected);
            },
            child: const Text('发送'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.text('会话正在回复'), findsOneWidget);
    expect(find.text('打断并发送'), findsOneWidget);
    expect(find.text('排队'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(selections, isEmpty, reason: '不能在用户选择前发送或排队');
    await tester.tap(find.text('排队'));
    await tester.pumpAndSettle();
    expect(selected, BusySendChoice.queue);

    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打断并发送'));
    await tester.pumpAndSettle();
    expect(selected, BusySendChoice.interrupt);

    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(selections, [BusySendChoice.queue, BusySendChoice.interrupt, null]);
  });

  group('remainingAfterSent:只清已发附件,等待期间新加的保留', () {
    test('移除已发项,保留新加项', () {
      expect(remainingAfterSent(['a', 'b', 'c'], ['a', 'b'], (x, y) => x == y), ['c']);
    });
    test('重复项只移除已发的个数', () {
      expect(remainingAfterSent(['a', 'a'], ['a'], (x, y) => x == y), ['a']);
    });
    test('已发项不在列表里不报错', () {
      expect(remainingAfterSent(['x'], ['y'], (x, y) => x == y), ['x']);
    });
    test('按身份匹配:同值不同对象不误删', () {
      final sent = Object();
      final other = Object();
      expect(remainingAfterSent([sent, other], [sent], identical), [other]);
    });
  });
}
