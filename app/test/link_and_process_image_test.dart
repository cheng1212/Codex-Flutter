import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:codex_flutter/core/external_link.dart';
import 'package:codex_flutter/state/reducer.dart';
import 'package:codex_flutter/ui/rows.dart';

const _png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=';

void main() {
  testWidgets('Markdown 链接可点击 → 调外部浏览器(原生通道优先 Chrome)', (tester) async {
    final opened = <String>[];
    final prev = openExternalUrl;
    openExternalUrl = (url) async {
      opened.add(url);
      return true;
    };
    addTearDown(() => openExternalUrl = prev);

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: MemoMarkdown(text: '- [下载 V4 原画字幕版](http://192.168.31.194:8000/v4.mp4)'),
        ),
      ),
    ));
    await tester.tap(find.textContaining('下载 V4 原画字幕版'));
    await tester.pump();
    expect(opened, ['http://192.168.31.194:8000/v4.mp4']);
  });

  testWidgets('工具卡结果带图片 → 过程里显示缩略图,点开全屏查看器', (tester) async {
    final row = ToolRow(
      toolId: 't1',
      toolName: '查看图片',
      toolInput: const {'path': 'preview.png'},
      result: const ToolResult(content: '', isError: false, images: ['data:image/png;base64,$_png']),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ToolCallCard(row: row))),
    ));
    await tester.pump();
    expect(find.byType(Image), findsWidgets);
    await tester.tap(find.byType(Image).first);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close_rounded), findsOneWidget); // 全屏查看器的关闭按钮
  });
}
