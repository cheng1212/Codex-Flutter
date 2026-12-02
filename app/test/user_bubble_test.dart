import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_flutter/state/reducer.dart';
import 'package:codex_flutter/ui/rows.dart';

// 图片消息气泡:自动补的默认指令只发给模型,界面上只显示图片;
// 用户自己打的文字照常显示。pending 时发送中指示保留。
void main() {
  Future<void> pumpBubble(WidgetTester tester, UserRow row) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: UserBubble(row: row)),
      ),
    );
    await tester.pump();
  }

  testWidgets('默认指令 + 图片:不显示文字气泡和复制按钮', (tester) async {
    for (final text in kAutoAttachmentInstructions) {
      await pumpBubble(
        tester,
        UserRow(text, images: const ['/nonexistent/photo.jpg']),
      );
      expect(find.text(text), findsNothing, reason: text);
      expect(find.byType(MiniCopyButton), findsNothing, reason: text);
    }
  });

  testWidgets('默认指令 + 图片 + pending:保留发送中指示', (tester) async {
    await pumpBubble(
      tester,
      const UserRow(
        '请查看我上传的图片，并确认你能打开它们。',
        pending: true,
        images: ['/nonexistent/photo.jpg'],
      ),
    );
    expect(find.text('请查看我上传的图片，并确认你能打开它们。'), findsNothing);
    expect(find.text('发送中'), findsOneWidget);
  });

  testWidgets('用户自己打的文字 + 图片:照常显示文字和复制按钮', (tester) async {
    await pumpBubble(
      tester,
      const UserRow('看下这张图', images: ['/nonexistent/photo.jpg']),
    );
    expect(find.text('看下这张图'), findsOneWidget);
    expect(find.byType(MiniCopyButton), findsOneWidget);
  });
}
