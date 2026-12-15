// 聊天行渲染:typed ChatRow → widget。流式 append 只重排本行(MemoMarkdown)。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../core/external_link.dart';
import '../core/markdown_plain.dart';
import '../image_echo_map.dart';
import '../state/reducer.dart';
import '../theme.dart';
import 'row_actions.dart';


/// 统一入口:按行类型分发。
Widget buildChatRow(ChatRow row) {
  return switch (row) {
    UserRow(:final createdAt) => UserBubble(row: row, createdAt: createdAt),
    TextRow(:final createdAt) => AssistantBlock(text: row.content, images: row.images, createdAt: createdAt),
    ThinkingRow() => ReasoningCard(text: row.content),
    ToolRow() => ToolCallCard(row: row),
    ErrorRow() => ErrorBlock(content: row.content, neutral: row.neutral),
    SystemRow() => SystemLine(text: row.content),
  };
}

/// 系统提示行:居中淡色小字(不占气泡)。
class SystemLine extends StatelessWidget {
  final String text;
  const SystemLine({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 24),
      child: Center(
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: ZT.inkFaint, height: 1.5),
        ),
      ),
    );
  }
}

/// ISO 时间 → HH:mm(解析失败返回原串截断)。
String chatTimeLabel(String? iso) {
  if (iso == null || iso.isEmpty) return '';
  final t = DateTime.tryParse(iso)?.toLocal();
  if (t == null) return iso.length > 5 ? iso.substring(0, 5) : iso;
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// data URI 缩略图:data: scheme 移动端 Image.network 拉不到,解 base64 走内存。
/// 解不开(坏图)给占位图标,不让气泡崩。聊天页预览条与用户气泡共用。
Widget chatImageThumb(String uri, {double size = 64, int? cacheWidth}) => chatImageBox(uri, size, size, cacheWidth: cacheWidth);

/// 指定尺寸的图片盒子(data URI 解码,坏图给占位图标)。
/// cacheWidth 让解码器把原图降采样到 2 倍显示宽再进纹理:1280px 拍照直接
/// 原样解进 GPU 是缩略图的十几倍内存。全屏查看器不用这个,缩放要全分辨率。
Widget chatImageBox(String uri, double width, double height, {int? cacheWidth}) {
  // 文件路径:服务端路径先经回显映射换成本地副本(没映射的原样读,
  // 读不到走占位);本地路径直接读文件,不走 base64。
  if (!uri.startsWith('data:')) {
    return Image.file(File(ImageEchoMap.resolve(uri)),
        width: width,
        height: height,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        cacheWidth: cacheWidth ?? (width * 2).round(),
        errorBuilder: (_, _, _) => Container(
              width: width,
              height: height,
              color: ZT.line,
              alignment: Alignment.center,
              child: Icon(Icons.broken_image_rounded, size: 20, color: ZT.inkSoft),
            ));
  }
  final Uint8List? bytes = _tryDecodeDataUri(uri);
  if (bytes == null) {
    return Container(
      width: width,
      height: height,
      color: ZT.line,
      alignment: Alignment.center,
      child: Icon(Icons.broken_image_rounded, size: 20, color: ZT.inkSoft),
    );
  }
  return Image.memory(bytes,
      width: width,
      height: height,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      filterQuality: FilterQuality.low,
      cacheWidth: cacheWidth ?? (width * 2).round());
}

/// 全屏图片查看器:左右滑动翻看该消息的全部图片,双指缩放,页码角标,点关闭退出。
void showChatImageViewer(BuildContext context, List<String> images, {int initialIndex = 0}) {
  Navigator.of(context).push(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _ImageViewerPage(images: images, initialIndex: initialIndex),
  ));
}

class _ImageViewerPage extends StatefulWidget {
  final List<String> images;
  final int initialIndex;

  const _ImageViewerPage({required this.images, this.initialIndex = 0});

  @override
  State<_ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<_ImageViewerPage> {
  late final PageController _page;
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.images.length - 1).toInt();
    _page = PageController(initialPage: _index);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(children: [
        PageView.builder(
          controller: _page,
          itemCount: widget.images.length,
          onPageChanged: (i) => setState(() => _index = i),
          itemBuilder: (context, i) {
            final uri = widget.images[i];
            // 文件路径:服务端路径先经回显映射换本地副本;data URI 走老路
            final Widget child = uri.startsWith('data:')
                ? _viewerDataImage(uri)
                : Image.file(File(ImageEchoMap.resolve(uri)),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Icon(Icons.broken_image_rounded, size: 48, color: Colors.white38));
            return Center(
              child: InteractiveViewer(
                maxScale: 4,
                panEnabled: false, // 单指横滑留给翻页,双指缩放
                child: child,
              ),
            );
          },
        ),
        Positioned(
          top: MediaQuery.of(context).padding.top + 8,
          right: 12,
          child: IconButton(
            icon: const Icon(Icons.close_rounded, size: 26, color: Colors.white70),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        if (widget.images.length > 1)
          Positioned(
            bottom: MediaQuery.of(context).padding.bottom + 18,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(999)),
                child: Text('${_index + 1} / ${widget.images.length}',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.white70)),
              ),
            ),
          ),
      ]),
    );
  }
}

Widget _viewerDataImage(String uri) {
  final bytes = _tryDecodeDataUri(uri);
  if (bytes == null) return const Icon(Icons.broken_image_rounded, size: 48, color: Colors.white38);
  return Image.memory(bytes, fit: BoxFit.contain);
}

/// 用户气泡里的图片:一张一张独立块(对齐 zremote imageBlocks 微信式编排)——
/// 等比显示、无边框无底色,竖图高 340 封顶收窄,横图随宽等比;
/// 点任意一张画廊滑动看全部。
class _UserImageCard extends StatelessWidget {
  final List<String> images;

  /// 用户气泡右对齐;助手生成图左对齐。
  final bool alignEnd;

  const _UserImageCard(this.images, {this.alignEnd = true});

  @override
  Widget build(BuildContext context) {
    final maxW = MediaQuery.of(context).size.width * 0.88;
    return Column(
      crossAxisAlignment: alignEnd ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < images.length; i++)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: GestureDetector(
              onTap: () => showChatImageViewer(context, images, initialIndex: i),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxW, maxHeight: 340),
                  child: _chatImageAuto(images[i]),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 等比回显:约束内 contain(竖图高 340 封顶,横图随宽等比),不裁剪。
  Widget _chatImageAuto(String uri) {
    // 文件路径:乐观行是本地副本,历史行是服务端路径——后者经回显映射
    // 换成本地副本再读,没映射的(别的设备发的图)读不到走占位。
    if (!uri.startsWith('data:')) {
      return Image.file(File(ImageEchoMap.resolve(uri)),
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.low,
          errorBuilder: (_, _, _) => Container(
                width: 160,
                height: 120,
                color: ZT.line,
                alignment: Alignment.center,
                child: Icon(Icons.broken_image_rounded, size: 20, color: ZT.inkSoft),
              ));
    }
    final bytes = _tryDecodeDataUri(uri);
    if (bytes == null) {
      return Container(
        width: 160,
        height: 120,
        color: ZT.line,
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_rounded, size: 20, color: ZT.inkSoft),
      );
    }
    return Image.memory(
      bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.low,
      errorBuilder: (_, _, _) => Container(
        width: 160,
        height: 120,
        color: ZT.line,
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_rounded, size: 20, color: ZT.inkSoft),
      ),
    );
  }
}

/// data URI → 字节解码缓存:同一张图随滚动/重建被反复 build,base64 解码是
/// 纯 CPU 活,主线程每帧来一遍必掉帧。FIFO 上限 64,最旧的先淘汰。
final Map<String, Uint8List> _imgDecodeCache = <String, Uint8List>{};
const int kMaxDecodeCache = 64;

Uint8List? _tryDecodeDataUri(String uri) {
  final hit = _imgDecodeCache[uri];
  if (hit != null) return hit;
  final match = RegExp(r'^data:image/[^;]+;base64,(.+)$').firstMatch(uri);
  if (match == null) return null;
  final Uint8List bytes;
  try {
    bytes = base64Decode(match.group(1)!);
  } on FormatException {
    return null;
  }
  _imgDecodeCache[uri] = bytes;
  while (_imgDecodeCache.length > kMaxDecodeCache) {
    _imgDecodeCache.remove(_imgDecodeCache.keys.first);
  }
  return bytes;
}

/// 测试钩子:私有解码入口/缓存量/清缓存(debug 前缀,生产不调用)。
Uint8List? debugDecodeDataUri(String uri) => _tryDecodeDataUri(uri);
int debugImageCacheSize() => _imgDecodeCache.length;
void debugClearImageCache() => _imgDecodeCache.clear();

// ------------------------------------------------------------- memoized md

/// 流式预览用:未闭合的代码围栏自动补上闭合行,只作用于渲染文本、不改动原文本。
/// 没有这步,流式中途 ``` 刚输出还没等到闭合行的几十秒里,后续正文会被
/// markdown 包整体当成代码块渲染,视觉上像整条回复"糊"了。
/// 规则:逐行识别 ```/~~~ 围栏标记(同字符、不少于开栏长度才闭合),
/// 结束时若仍在栏内,补一行与开栏同字符的闭合标记。
String balanceFences(String src) {
  final lines = src.split('\n');
  String? open; // 开栏字符(``` 或 ~~~)
  int openLen = 0;
  for (final line in lines) {
    final m = RegExp(r'^\s{0,3}(`{3,}|~{3,})').firstMatch(line);
    if (m == null) continue;
    final marker = m.group(1)!;
    final ch = marker[0];
    if (open == null) {
      open = ch;
      openLen = marker.length;
    } else if (ch == open && marker.length >= openLen) {
      open = null; // 同字符且够长 → 闭合
    }
  }
  if (open == null) return src;
  return '$src\n${open * 3}';
}

/// MarkdownBody 的记忆化包装:文本没变就不重排(流式 append 只重排本行)。
/// [streaming] 为 true 时(回复还在吐字)重排节流到 200ms 一帧——长回复尾部
/// 全量 parse 是 O(n),每个 delta 都重排会打满 UI 线程;流式结束翻 false 时
/// 绕过节流立即终渲染,不丢尾字。
///
/// 流式期间只渲染尾部 [kStreamingTailChars] 字:全文 parse/布局随字数线性变贵,
/// 实测几千字后单次重排就能把主线程卡住数百毫秒(adb logcat「Skipped 277 frames」
/// =「回复过程中卡死」的根因)。头部折叠成一行提示,落定后完整渲染一次。
class MemoMarkdown extends StatefulWidget {
  final String text;
  final TextStyle? baseStyle;
  final bool streaming;

  const MemoMarkdown({super.key, required this.text, this.baseStyle, this.streaming = false});

  /// 测试 seam:可注入假时钟(ws.dart clock 同款手法),单测里推动节流窗口。
  static int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  /// 测试观察点:真实发生 Markdown parse 的次数(缓存命中不计数)。
  static int parseCount = 0;

  /// 流式期间渲染的尾部字符数上限:parse 成本被钉死在常数级。
  static const int kStreamingTailChars = 3000;

  @override
  State<MemoMarkdown> createState() => _MemoMarkdownState();
}

class _MemoMarkdownState extends State<MemoMarkdown> {
  String? _built;
  Widget? _cached;
  int _lastBuildAtMs = 0;
  Timer? _tailFlush;
  static const _throttleMs = 200;

  @override
  void didUpdateWidget(covariant MemoMarkdown old) {
    super.didUpdateWidget(old);
    if (_built != null && _built == widget.text && old.streaming == widget.streaming) return;
    if (widget.streaming &&
        _built != null &&
        MemoMarkdown.nowMs() - _lastBuildAtMs < _throttleMs) {
      // 节流窗口内沿用旧缓存。尾沿补刷:若跳过的这版是最后一版(之后不再有
      // delta),没有这个定时器预览会停在旧内容直到下一个事件才追上。
      _tailFlush?.cancel();
      _tailFlush = Timer(const Duration(milliseconds: _throttleMs), () {
        if (!mounted || _built == widget.text) return;
        setState(() {
          _built = null;
          _cached = null;
        });
      });
      return;
    }
    _tailFlush?.cancel();
    _built = null;
    _cached = null;
  }

  @override
  void dispose() {
    _tailFlush?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_cached != null) return _cached!;
    _tailFlush?.cancel(); // 已重排,尾沿补刷不再需要
    _built = widget.text;
    _lastBuildAtMs = MemoMarkdown.nowMs();
    MemoMarkdown.parseCount++;
    var data = widget.text;
    Widget? headHint;
    if (widget.streaming && widget.text.length > MemoMarkdown.kStreamingTailChars) {
      // 只喂尾部给 Markdown:parse/布局成本与总字数解耦(「回复时卡死」修复)
      final hidden = widget.text.length - MemoMarkdown.kStreamingTailChars;
      headHint = Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text('… 前文 $hidden 字已收起,回复结束后显示全文',
            style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
      );
      data = widget.text.substring(widget.text.length - MemoMarkdown.kStreamingTailChars);
    }
    final body = MarkdownBody(
      data: widget.streaming ? balanceFences(data) : data,
      // 行内文字**不可选中**:长按手势要让给列表层的行级菜单(见 chat_page._list),
      // 否则长按文字会被 SelectableText 自己的识别器抢走,变成「长按文字出选字菜单、
      // 长按空白出我们的菜单」这种看运气的行为。要选段走菜单里的「选择文字」二级页
      // ——那是全 App 唯一保留 SelectableText 的地方(不在回收列表里,选中不会被
      // 重建冲掉,见 flutter#124787)。
      selectable: false,
      softLineBreak: true,
      // 链接直接点开:走原生通道优先调 Chrome,没装 Chrome 回退系统默认浏览器。
      onTapLink: (text, href, title) {
        final url = href?.trim() ?? '';
        if (url.isNotEmpty) openExternalUrl(url);
      },
      builders: {'pre': _CodeBlockBuilder()},
      // 紧凑开发者风(用户规格 2026-09-12):正文 13.5/h1.55 w400 sans;
      // 标题降级(17/15.5,w600,h1.3,上下距收紧)——**加粗**降为 w600 而非 bold;
      // 行内 code 中性化(轻墨底+墨字,去掉刺眼橙字);bullet 缩进收窄;
      // 表格/引用保持细线。信息密度优先:同 1000 字占用高度明显下降。
      styleSheet: MarkdownStyleSheet(
        p: widget.baseStyle ??
            TextStyle(
                fontSize: AgentText.bodySize,
                height: AgentText.bodyHeight,
                color: ZT.ink),
        h1: TextStyle(
            fontSize: AgentText.heading1Size,
            fontWeight: FontWeight.w700,
            height: AgentText.headingHeight,
            color: ZT.ink),
        h1Padding: EdgeInsets.only(top: AgentSpace.lg, bottom: AgentSpace.xs),
        h2: TextStyle(
            fontSize: AgentText.heading2Size,
            fontWeight: FontWeight.w700,
            height: AgentText.headingHeight,
            color: ZT.ink),
        h2Padding: EdgeInsets.only(top: 10, bottom: 3),
        h3: TextStyle(
            fontSize: AgentText.heading3Size,
            fontWeight: FontWeight.w600,
            height: AgentText.headingHeight,
            color: ZT.ink),
        h3Padding: EdgeInsets.only(top: AgentSpace.sm, bottom: 2),
        strong: const TextStyle(fontWeight: FontWeight.w600),
        em: const TextStyle(fontStyle: FontStyle.italic),
        code: TextStyle(
          fontSize: 12,
          fontFamily: ZT.mono,
          backgroundColor: ZT.ink.withValues(alpha: 0.06),
          color: ZT.ink,
        ),
        codeblockDecoration: BoxDecoration(
          color: ZT.ink,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(width: 1.4, color: ZT.ink),
        ),
        codeblockPadding: const EdgeInsets.all(10),
        blockquoteDecoration: BoxDecoration(
          border: Border(left: BorderSide(width: 2, color: ZT.primary)),
          color: ZT.surface,
        ),
        blockquotePadding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
        listBullet: TextStyle(
            fontSize: AgentText.bodySize,
            height: AgentText.bodyHeight,
            color: ZT.ink),
        listIndent: 14,
        tableBorder: TableBorder.all(width: 1, color: ZT.line),
        tableHead: TextStyle(
            fontSize: 12.5, fontWeight: FontWeight.w600, color: ZT.ink),
        tableBody: TextStyle(fontSize: 12.5, height: 1.4, color: ZT.ink),
        a: TextStyle(color: ZT.primaryText, fontWeight: FontWeight.w600),
        horizontalRuleDecoration: BoxDecoration(
          border: Border(top: BorderSide(width: 1, color: ZT.line)),
        ),
      ),
    );
    _cached = headHint == null
        ? body
        : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [headHint, body]);
    return _cached!;
  }
}

/// 代码块 builder,挂在 'pre' 标签上:顶部语言标签 + 复制按钮,正文横向滚动。
/// visitText 返回 null 避免默认路径重复渲染正文。
class _CodeBlockBuilder extends MarkdownElementBuilder {
  @override
  Widget? visitText(md.Text text, TextStyle? preferredStyle) => null;

  @override
  Widget visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final classValue = element.attributes['class'] ?? '';
    final lang = RegExp(r'language-([\w+#.-]+)').firstMatch(classValue)?.group(1) ?? '';
    final code = element.textContent.replaceFirst(RegExp(r'\n$'), '');
    return _CodeBlock(code: code, language: lang);
  }
}

class _CodeBlock extends StatefulWidget {
  final String code;
  final String language;

  const _CodeBlock({required this.code, required this.language});

  @override
  State<_CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<_CodeBlock> {
  bool _copied = false;
  Timer? _resetTimer;

  void _copy() {
    Clipboard.setData(ClipboardData(text: widget.code));
    setState(() => _copied = true);
    _resetTimer?.cancel();
    _resetTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 规格 6.8:ink 深底 + 圆角 10 + 描边 1.4;头部语言名 onInk 55% + 复制钮
    // + white12 分隔线;正文 12px mono h1.55 onInk 完整软换行(无横向内滚)。
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: ZT.ink,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(width: 1.4, color: ZT.ink),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(width: 1, color: Colors.white12)),
            ),
            padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
            child: Row(children: [
              Expanded(
                child: Text(
                  widget.language.isEmpty ? '代码' : widget.language,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.8,
                    color: ZT.onInk.withValues(alpha: 0.55),
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(3),
                onTap: _copy,
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    _copied ? Icons.check_rounded : Icons.content_copy_rounded,
                    size: 15,
                    color: _copied ? ZT.aqua : ZT.onInk.withValues(alpha: 0.7),
                  ),
                ),
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: Text(
              widget.code,
              style: TextStyle(
                  fontSize: 12, height: 1.55, fontFamily: ZT.mono, color: ZT.onInk),
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------------- rows

/// 一键复制小图标(zremote 移植):点击复制全文,1.2s 后回落(对勾=已复制)。
/// 48dp 触控热区,视觉只有 30dp —— 不挤版面也要好按。此前是 13px 图标 +
/// 3px padding(≈19dp 热区),用户点不中,"复制功能非常不好用"的直接原因。
class MiniCopyButton extends StatefulWidget {
  final String text;

  const MiniCopyButton({super.key, required this.text});

  @override
  State<MiniCopyButton> createState() => _MiniCopyButtonState();
}

class _MiniCopyButtonState extends State<MiniCopyButton> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () async {
        await Clipboard.setData(ClipboardData(text: widget.text));
        if (!mounted) return;
        setState(() => _copied = true);
        Future.delayed(const Duration(milliseconds: 1200), () {
          if (mounted) setState(() => _copied = false);
        });
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: SizedBox(
          width: 48,
          height: 30,
          child: Icon(
            _copied ? Icons.check_rounded : Icons.copy_rounded,
            size: 15,
            color: _copied ? ZT.aqua : ZT.inkFaint,
          ),
        ),
      ),
    );
  }
}

/// 只发附件不写字时自动补的默认指令(与 chat_page 的 _send 三种文案一致)。
/// 这句话仍照常发给模型,只是图片消息在界面上不露出来——只显示图片,
/// 和 Muse / ChatGPT 的图片消息一样。用户自己打的文字不受影响。
const Set<String> kAutoAttachmentInstructions = {
  '请查看我上传的图片，并确认你能打开它们。',
  '请查看我上传的文件，并确认你能打开它们。',
  '请查看我上传的图片和文件，并确认你能打开它们。',
};

/// 用户消息:右侧气泡。纯文字 = ink 深色气泡;
/// 带图片 = 白卡即气泡(无深色底/描边,参考 zremote),文字另起 ink 小气泡。
class UserBubble extends StatefulWidget {
  final UserRow row;

  /// ISO 时间:气泡下方右侧显示 HH:mm(pending 发送中不显示)
  final String? createdAt;

  const UserBubble({super.key, required this.row, this.createdAt});

  @override
  State<UserBubble> createState() => _UserBubbleState();
}

class _UserBubbleState extends State<UserBubble> {
  static ShapeDecoration _inkDeco() => ShapeDecoration(
        color: ZT.ink,
        shadows: ZT.hard(dx: 2.5, dy: 2.5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.only(
            topLeft: Radius.circular(ZT.radius),
            topRight: Radius.circular(4),
            bottomLeft: Radius.circular(ZT.radius),
            bottomRight: Radius.circular(ZT.radius),
          ),
          side: ZT.inkSide(w: 1.6), // 规格 6.6:气泡描边 1.6
        ),
      );

  Widget _sending({Color? color}) => Row(mainAxisSize: MainAxisSize.min, children: [
        SizedBox(
          width: 9,
          height: 9,
          child: CircularProgressIndicator(
              strokeWidth: 1.6, color: color ?? ZT.onInk),
        ),
        const SizedBox(width: 5),
        Text('发送中',
            style: TextStyle(
                fontSize: 12,
                color: (color ?? ZT.onInk).withValues(alpha: 0.8))),
      ]);

  Widget _inkChild() => Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.row.content.isNotEmpty)
            Text(
              widget.row.content,
              style: TextStyle(
                  fontSize: 14, height: 1.45, color: ZT.onInk, fontFamily: ZT.mono),
            ),
          if (widget.row.pending) ...[
            const SizedBox(height: 4),
            _sending(),
          ],
        ],
      );

  @override
  Widget build(BuildContext context) {
    final hasImages = widget.row.images.isNotEmpty;
    final time = (!widget.row.pending && widget.createdAt != null)
        ? chatTimeLabel(widget.createdAt)
        : '';
    Widget bubble = Container(
      constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.82),
      padding: const EdgeInsets.fromLTRB(13, 9, 13, 10),
      decoration: _inkDeco(),
      child: _inkChild(),
    );
    if (!hasImages) {
      return Align(
        alignment: Alignment.centerRight,
        child: Opacity(
          opacity: widget.row.pending ? 0.72 : 1,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              bubble,
              // 一键复制自己发的消息:ChatGPT 式小图标,点了变对勾即完成
              MiniCopyButton(text: widget.row.content),
              if (time.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 1, right: 2),
                  child: Text(time,
                      style: TextStyle(
                          fontSize: 12, color: ZT.inkFaint, fontFamily: ZT.mono)),
                ),
            ],
          ),
        ),
      );
    }
    // 图片消息:白卡直接当气泡,外面不再套深色底。内容正好是自动补的
    // 默认指令时只显示图片,不挂文字气泡和复制按钮(pending 指示保留)。
    final hideAutoText =
        kAutoAttachmentInstructions.contains(widget.row.content);
    return Align(
      alignment: Alignment.centerRight,
      child: Opacity(
        opacity: widget.row.pending ? 0.72 : 1,
        child: Container(
          margin: const EdgeInsets.only(top: 8, left: 44),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              _UserImageCard(widget.row.images),
              if (!hideAutoText &&
                  (widget.row.content.isNotEmpty || widget.row.pending)) ...[
                const SizedBox(height: 6),
                Container(
                  constraints: BoxConstraints(
                      maxWidth: MediaQuery.of(context).size.width * 0.82),
                  padding: const EdgeInsets.fromLTRB(13, 9, 13, 10),
                  decoration: _inkDeco(),
                  child: _inkChild(),
                ),
                if (widget.row.content.isNotEmpty)
                  Align(alignment: Alignment.centerRight, child: MiniCopyButton(text: widget.row.content)),
              ] else if (hideAutoText && widget.row.pending) ...[
                const SizedBox(height: 6),
                _sending(color: ZT.inkFaint),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 助手回复:Markdown;空文本不占位。
class AssistantBlock extends StatefulWidget {
  final String text;

  /// 助手生成图(data URI),显示在正文下方,点开全屏查看。
  final List<String> images;

  /// ISO 时间:气泡下方右侧显示 HH:mm(空则不显示)
  final String? createdAt;

  const AssistantBlock({super.key, required this.text, this.images = const [], this.createdAt});

  @override
  State<AssistantBlock> createState() => _AssistantBlockState();
}

class _AssistantBlockState extends State<AssistantBlock> {
  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    if (text.trim().isEmpty && widget.images.isEmpty) return const SizedBox.shrink();
    final time = chatTimeLabel(widget.createdAt);
    return Padding(
      padding: const EdgeInsets.only(top: 8, right: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (text.trim().isNotEmpty) MemoMarkdown(text: text),
          if (widget.images.isNotEmpty) _UserImageCard(widget.images, alignEnd: false),
          const SizedBox(height: 4),
          Row(mainAxisSize: MainAxisSize.min, children: [
            // ChatGPT 移动端模式:助手消息下方常驻一键复制。
            // 口径 = 纯文本(markdownToPlain):贴到微信/备忘录不带 ** 记号;
            // 要 Markdown 原文走长按菜单(两口径都保留)。纯图行无可复制文本,不出按钮。
            if (text.trim().isNotEmpty) MiniCopyButton(text: markdownToPlain(text)),
            if (time.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(time,
                  style: TextStyle(fontSize: 12, color: ZT.inkFaint, fontFamily: ZT.mono)),
            ],
          ]),
        ],
      ),
    );
  }
}

/// 思考过程:紫色折叠卡。
class ReasoningCard extends StatefulWidget {
  final String text;

  const ReasoningCard({super.key, required this.text});

  @override
  State<ReasoningCard> createState() => _ReasoningCardState();
}

class _ReasoningCardState extends State<ReasoningCard> {
  /// 展开状态按**内容哈希**存在 static 里,而不是 State 字段:
  /// ListView 会回收滚出屏幕的 widget,State 随之销毁重建 —— 存在实例里的话,
  /// 展开后稍微一滚(卡片被回收)就自动收起,用户感受就是"展不开"。
  /// 用内容哈希做键,卡片重建后仍认得自己那段思考。
  static final Set<int> _expandedKeys = <int>{};

  bool get _open => _expandedKeys.contains(widget.text.hashCode);

  void _toggle() => setState(() {
        final key = widget.text.hashCode;
        if (!_expandedKeys.remove(key)) _expandedKeys.add(key);
      });

  @override
  Widget build(BuildContext context) {
    final text = widget.text.trim();
    if (text.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 8, right: 24),
      decoration: BoxDecoration(
        color: ZT.surface,
        borderRadius: BorderRadius.circular(ZT.radius),
        border: Border.all(width: 1.2, color: ZT.grape.withValues(alpha: ZT.palette.neoShadow ? 1 : 0.5)),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: _toggle,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  PulseDot(color: ZT.grape, size: 5),
                  const SizedBox(width: 6),
                  Text('思考过程',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: ZT.grape,
                        letterSpacing: 0.4,
                      )),
                  const Spacer(),
                  Icon(_open ? Icons.expand_less : Icons.expand_more,
                      size: 16, color: ZT.inkFaint),
                ]),
                if (_open)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      text,
                      style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: ZT.inkSoft,
                          fontStyle: FontStyle.italic,
                          fontFamily: ZT.mono),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          color: ZT.inkFaint,
                          fontStyle: FontStyle.italic,
                          fontFamily: ZT.mono),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 工具调用:折叠卡;运行中转圈,失败红勾,完成青勾。
class ToolCallCard extends StatefulWidget {
  final ToolRow row;

  const ToolCallCard({super.key, required this.row});

  @override
  State<ToolCallCard> createState() => _ToolCallCardState();
}

/// 工具名 → 操作类型图标(Activity Row:读/改/写/搜/跑/任务一眼可扫)。
IconData _activityIcon(String toolName) {
  final n = toolName.toLowerCase();
  if (n.contains('read') || n == 'view') return Icons.description_outlined;
  if (n.contains('edit') || n.contains('multiedit') || n.contains('patch')) {
    return Icons.edit_outlined;
  }
  if (n.contains('write') || n.contains('create') || n.contains('notebook')) {
    return Icons.note_add_outlined;
  }
  if (n.contains('glob') || n.contains('grep') || n.contains('search')) {
    return Icons.search_rounded;
  }
  if (n.contains('bash') || n.contains('shell')) return Icons.terminal_rounded;
  if (n.contains('task') || n.contains('agent')) return Icons.hub_outlined;
  if (n.contains('webfetch') || n.contains('websearch')) return Icons.language_rounded;
  if (n.contains('cron')) return Icons.schedule_rounded;
  if (n.contains('图片') || n.contains('image')) return Icons.image_outlined;
  return Icons.build_outlined;
}

class _ToolCallCardState extends State<ToolCallCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final streaming = row.result == null;
    final failed = row.result?.isError ?? false;
    final input = _prettyInput(row.toolInput);
    final output = row.result?.content ?? '';
    final images = row.result?.images ?? const <String>[];
    final accent = failed ? ZT.rose : (streaming ? ZT.primary : ZT.aqua);

    return Container(
      margin: const EdgeInsets.only(top: 8, right: 20),
      decoration: ShapeDecoration(
        color: ZT.surface,
        shadows: ZT.hard(dx: 2, dy: 2),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZT.radius),
          side: ZT.inkSide(w: 1.3, color: accent),
        ),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  if (streaming)
                    SizedBox(
                      width: 11,
                      height: 11,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: ZT.primary),
                    )
                  else if (failed)
                    Icon(Icons.close_rounded, size: 13, color: ZT.rose)
                  else
                    Icon(_activityIcon(widget.row.toolName),
                        size: 13, color: ZT.aqua),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      row.toolName.isEmpty ? '工具' : row.toolName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: accent == ZT.aqua ? ZT.ink : accent,
                        fontFamily: ZT.mono,
                      ),
                    ),
                  ),
                  if (streaming) ...[
                    _ElapsedTicker(row.startedAt),
                    const SizedBox(width: 6),
                  ],
                  Icon(_open ? Icons.expand_less : Icons.expand_more,
                      size: 15, color: ZT.inkFaint),
                ]),
                if (!_open && input.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      input.trim().split('\n').first,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          fontFamily: ZT.mono,
                          color: ZT.inkFaint),
                    ),
                  ),
                if (_open) ...[
                  if (input.trim().isNotEmpty) _MonoSection(title: '输入', body: input),
                  if (output.trim().isNotEmpty)
                    _isDiffTool(row.toolName)
                        ? _DiffView(body: output)
                        : _MonoSection(title: '输出', body: output),
                ],
                // 过程图片(查看图片 / 返回图的 MCP 工具):不管展开与否都出缩略图,点开全屏。
                if (images.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: _ToolImages(images),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 展示口径与「复制调用」共用一份实现(见 row_actions.prettyToolInput)。
  String _prettyInput(Map<String, dynamic> input) => prettyToolInput(input);
}

/// 工具卡里的过程图片缩略图:最多铺 8 张,多余的收成 +N;点任意一张进全屏查看器。
class _ToolImages extends StatelessWidget {
  final List<String> images;
  const _ToolImages(this.images);

  @override
  Widget build(BuildContext context) {
    final shown = images.take(8).toList();
    final extra = images.length - shown.length;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (var i = 0; i < shown.length; i++)
          GestureDetector(
            onTap: () => showChatImageViewer(context, images, initialIndex: i),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: chatImageThumb(shown[i], size: 76),
            ),
          ),
        if (extra > 0)
          Text('+$extra', style: TextStyle(fontSize: 12, color: ZT.inkFaint)),
      ],
    );
  }
}

/// 运行中工具卡的走秒:数字在跳 = 命令还活着。长命令(如 flutter build)静默几分钟,
/// 没有它看起来就像卡死了。每秒 setState 一次,仅 streaming 期间挂载。
class _ElapsedTicker extends StatefulWidget {
  final DateTime? startedAt;
  const _ElapsedTicker(this.startedAt);

  @override
  State<_ElapsedTicker> createState() => _ElapsedTickerState();
}

class _ElapsedTickerState extends State<_ElapsedTicker> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final start = widget.startedAt;
    if (start == null) return const SizedBox.shrink();
    final d = DateTime.now().difference(start);
    String two(int n) => n.toString().padLeft(2, '0');
    final text = d.inHours > 0
        ? '${d.inHours}:${two(d.inMinutes.remainder(60))}:${two(d.inSeconds.remainder(60))}'
        : '${two(d.inMinutes)}:${two(d.inSeconds.remainder(60))}';
    return Text('已运行 $text',
        style: TextStyle(
            fontSize: 12, fontFamily: ZT.mono, color: ZT.primary));
  }
}

/// 是否 diff 类工具(Edit/Write/MultiEdit 的输出是代码修改结果)。
bool _isDiffTool(String toolName) {
  final n = toolName.toLowerCase();
  return n.contains('edit') || n.contains('write') || n.contains('patch');
}

/// Diff 视图:按行前缀着色(+ 绿 / - 红 / @@ 头蓝),monospace,
/// 纵向可滚 maxHeight 240,无横向滚(行自动换行保证完整可读)。
class _DiffView extends StatelessWidget {
  final String body;
  const _DiffView({required this.body});

  Color _bgFor(String line) {
    if (line.startsWith('+') && !line.startsWith('+++')) {
      return ZT.aqua.withValues(alpha: 0.10);
    }
    if (line.startsWith('-') && !line.startsWith('---')) {
      return ZT.rose.withValues(alpha: 0.10);
    }
    return Color(0x00000000);
  }

  Color _fgFor(String line) {
    if (line.startsWith('+') && !line.startsWith('+++')) return ZT.aqua;
    if (line.startsWith('-') && !line.startsWith('---')) return ZT.rose;
    if (line.startsWith('@@') || line.startsWith('---') || line.startsWith('+++')) {
      return ZT.primaryText;
    }
    return ZT.inkSoft;
  }

  @override
  Widget build(BuildContext context) {
    final lines = body.split('\n');
    return Padding(
      padding: const EdgeInsets.only(top: 7),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('输出(diff)',
            style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
                color: ZT.inkFaint)),
        const SizedBox(height: 3),
        Container(
          constraints: const BoxConstraints(maxHeight: 240),
          decoration: BoxDecoration(
            color: ZT.bg,
            borderRadius: BorderRadius.circular(6),
          ),
          padding: const EdgeInsets.all(6),
          child: SingleChildScrollView(
            child: Text.rich(
              TextSpan(
                  children: [
                    for (final line in lines)
                      TextSpan(
                          text: '$line\n',
                          style: TextStyle(
                              fontSize: 12,
                              height: 1.4,
                              fontFamily: ZT.mono,
                              color: _fgFor(line),
                              backgroundColor: _bgFor(line))),
                  ]),
            ),
          ),
        ),
      ]),
    );
  }
}

class _MonoSection extends StatelessWidget {
  final String title;
  final String body;

  const _MonoSection({required this.title, required this.body});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: ZT.inkFaint)),
          const SizedBox(height: 3),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: SingleChildScrollView(
              child: Text(
                body,
                style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    fontFamily: ZT.mono,
                    color: ZT.inkSoft),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 错误行:行内小字备注,不是气泡/弹窗——小号玫瑰(或灰)文字 + 小警告图标,
/// 无背景填充、无边框、不用等宽字体,视觉上是消息下面的一行小字脚注。
/// 长内容最多 3 行省略。已知可恢复的中断提示(neutral)用暗灰,不和真错误一个观感。
class ErrorBlock extends StatelessWidget {
  final String content;
  final bool neutral;

  const ErrorBlock({super.key, required this.content, this.neutral = false});

  @override
  Widget build(BuildContext context) {
    final color = neutral ? ZT.inkFaint : deepOf(ZT.rose);
    return Padding(
      padding: const EdgeInsets.only(top: 6, right: 20),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(neutral ? Icons.info_outline_rounded : Icons.error_outline_rounded,
            size: 13, color: color),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            content,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, height: 1.45, color: color),
          ),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------- plan

class PlanStep {
  final String content;
  final String status;
  PlanStep({required this.content, this.status = 'pending'});
  bool get completed => status == 'completed' || status == 'done';
  bool get inProgress => status == 'in_progress' || status == 'active';
}

/// 从工具行推导计划步骤:优先折叠任务工具(TaskCreate/TaskUpdate/TaskList,
/// 增量状态,面板实时反映 agent 干到哪一步);没有任务工具时退回 TodoWrite 类
/// 一次性快照(update_plan / TodoWrite / ExitPlanMode),取最近一次调用。
List<PlanStep>? derivePlanSteps(List<ChatRow> rows) {
  return deriveTaskSteps(rows) ?? _todoSnapshotSteps(rows);
}

List<PlanStep>? _todoSnapshotSteps(List<ChatRow> rows) {
  // 显式列举计划类工具:contains('plan') 这类模糊匹配会把 ExitPlanMode 等
  // 名字带 plan 的无关工具误认进来。
  const planTools = {'todowrite', 'updateplan', 'exitplanmode'};
  for (final row in rows.reversed) {
    if (row is! ToolRow) continue;
    final name = row.toolName.toLowerCase().replaceAll('_', '');
    if (!planTools.contains(name)) continue;
    final parsed = _parsePlanValue(row.toolInput);
    if (parsed != null && parsed.isNotEmpty) return parsed;
  }
  return null;
}

class _TaskItem {
  String subject;
  String status;
  _TaskItem(this.subject, this.status);
}

/// 折叠任务工具行 → 实时任务清单。id 只在 tool_result 里(TaskCreate 返回分配的
/// id),解析不出就按创建序号占位——进度面板不追求台账级精确,够看进度就行。
///
/// **只显示「当前这批」计划**:同一会话里 agent 会一批批建计划(上一批全做完了,
/// 新一轮又 TaskCreate)。历史累积会把几十条古早任务一直挂在面板上(用户实测:
/// 49/59 全是陈年旧账)。判定换批的规则:
///   - 已有任务**全部终结**(completed)时再来 TaskCreate → 开新一批,清空重来;
///   - 还有 pending/in_progress → 视为同批追加(agent 边做边补任务,含"完成一条
///     再补下一条"的滚动计划,那种不算换批);
///   - TaskList 回快照:解析得动就整体校正(它是当前真相),空快照 = 没有计划 → 收起;
///     解析不动保留折叠。
List<PlanStep>? deriveTaskSteps(List<ChatRow> rows) {
  final order = <String>[];
  final byId = <String, _TaskItem>{};
  void remove(String id) {
    if (byId.remove(id) != null) order.remove(id);
  }

  void put(String id, String subject, String status) {
    // 已删除的任务直接从面板移除:留着会以「未勾选」的样子挂在计划里,
    // 用户看到的就是"啥时候的计划,一直是未执行"(实测反馈)。
    if (status == 'deleted') {
      remove(id);
      return;
    }
    final existing = byId[id];
    if (existing == null) {
      order.add(id);
      byId[id] = _TaskItem(subject, status);
    } else {
      if (subject.isNotEmpty) existing.subject = subject;
      if (status.isNotEmpty) existing.status = status;
    }
  }

  /// 换批判据:**上一批至少 2 条、且全部 completed** 时,新 TaskCreate 才算新一轮计划。
  /// 单条完成后再补建是「滚动计划」(agent 做完一条顺手加下一条),不是换批——
  /// 早先按「全部完成」判定会把这种滚动计划的前半段清掉。
  bool batchSettled() =>
      order.length >= 2 && order.every((id) => byId[id]!.status == 'completed');

  void reset() {
    order.clear();
    byId.clear();
  }

  for (final row in rows) {
    if (row is! ToolRow) continue;
    final name = row.toolName.toLowerCase().replaceAll('_', '');
    if (name == 'taskcreate') {
      final subject = '${row.toolInput['subject'] ?? ''}'.trim();
      if (subject.isEmpty) continue;
      // 上一批已整体收尾 → 这条是新一轮计划的第一条:清掉旧的,只显示新的
      if (batchSettled()) reset();
      put(_idFromResult(row.result?.content) ?? '${order.length + 1}', subject, 'pending');
    } else if (name == 'taskupdate') {
      final id = '${row.toolInput['taskId'] ?? row.toolInput['id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      put(id, '${row.toolInput['subject'] ?? ''}'.trim(), '${row.toolInput['status'] ?? ''}'.trim());
    } else if (name == 'tasklist') {
      // TaskList 回快照:解析出任务列表就整体校正;空列表 = 当前没有计划 → 收起面板
      final items = _tasksFromResult(row.result?.content);
      if (items == null) continue; // 解析不动:保留已有折叠
      reset();
      for (final it in items) {
        put(it.$1, it.$2, it.$3);
      }
    }
  }
  if (order.isEmpty) return null;
  // 整组完成 → 收起面板(用户规则):一组计划是围绕一件事的完整过程,全做完这件事
  // 就结束了,没必要继续摆着;下一个工作创建新计划时再重新出现。
  final allCompleted = order.every((id) => byId[id]!.status == 'completed');
  if (allCompleted) return null;
  return [for (final id in order) PlanStep(content: byId[id]!.subject, status: byId[id]!.status)];
}

/// 从 TaskCreate 的 tool_result 里抠分配的 id:先按 JSON(本 harness 返回 {"id":..}),
/// 退化到第一个数字。解析不出 → null(调用方用序号占位)。
String? _idFromResult(String? content) {
  if (content == null || content.isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(content);
  } on FormatException {
    decoded = null;
  }
  if (decoded is Map) {
    final id = decoded['id'] ?? decoded['taskId'];
    if (id != null) return '$id';
    final task = decoded['task'];
    if (task is Map && task['id'] != null) return '${task['id']}';
  }
  return RegExp(r'(\d+)').firstMatch(content)?.group(1);
}

/// 从 TaskList 的 tool_result 解析全量 (id, subject, status);解析不动返回 null。
List<(String, String, String)>? _tasksFromResult(String? content) {
  if (content == null || content.isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(content);
  } on FormatException {
    return null;
  }
  if (decoded is Map && decoded['tasks'] is List) decoded = decoded['tasks'];
  if (decoded is! List) return null;
  final out = <(String, String, String)>[];
  for (final item in decoded) {
    if (item is! Map) continue;
    final id = '${item['id'] ?? ''}'.trim();
    final subject = '${item['subject'] ?? item['content'] ?? item['title'] ?? ''}'.trim();
    if (id.isEmpty || subject.isEmpty) continue;
    out.add((id, subject, '${item['status'] ?? 'pending'}'));
  }
  // 空列表 ≠ 解析失败:前者表示「当前确实没有任务」(面板该收起),后者(返回 null)
  // 才保留已有折叠。原实现把两者混同,清空后的计划会一直挂在面板上。
  return out;
}

List<PlanStep>? _parsePlanValue(Object? value) {
  Object? decoded = value;
  if (decoded is String) {
    try {
      decoded = jsonDecode(decoded);
    } on FormatException {
      return null;
    }
  }
  if (decoded is Map) {
    for (final key in const ['todos', 'plan', 'plans', 'steps', 'items']) {
      final result = _parsePlanValue(decoded[key]);
      if (result != null) return result;
    }
    return null;
  }
  if (decoded is! List) return null;
  final steps = <PlanStep>[];
  for (final item in decoded) {
    if (item is String && item.trim().isNotEmpty) {
      steps.add(PlanStep(content: item.trim()));
    } else if (item is Map) {
      final content =
          '${item['content'] ?? item['step'] ?? item['title'] ?? item['text'] ?? item['activeForm'] ?? item['label'] ?? ''}'
              .trim();
      if (content.isEmpty) continue;
      final status =
          '${item['status'] ?? (item['completed'] == true || item['done'] == true ? 'completed' : 'pending')}';
      steps.add(PlanStep(content: content, status: status));
    }
  }
  return steps.isEmpty ? null : steps;
}

/// 执行计划面板(可折叠):进度条 + 步骤清单。
class PlanPanel extends StatefulWidget {
  final List<PlanStep> steps;

  const PlanPanel({super.key, required this.steps});

  @override
  State<PlanPanel> createState() => _PlanPanelState();
}

class _PlanPanelState extends State<PlanPanel> {
  bool _open = true;

  @override
  Widget build(BuildContext context) {
    final completed = widget.steps.where((s) => s.completed).length;
    final progress =
        widget.steps.isEmpty ? 0.0 : completed / widget.steps.length;
    final current = widget.steps.where((s) => s.inProgress).toList();
    return Container(
      margin: const EdgeInsets.only(top: 12),
      decoration: ShapeDecoration(
        color: ZT.surface,
        shadows: ZT.hard(dx: 3, dy: 3),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZT.radius),
          side: ZT.inkSide(w: 1.6),
        ),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZT.radius),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Icon(Icons.account_tree_rounded, size: 16, color: ZT.primary),
                  const SizedBox(width: 7),
                  Text('执行计划 · $completed/${widget.steps.length}',
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          fontFamily: ZT.mono)),
                  const Spacer(),
                  Icon(_open ? Icons.expand_less : Icons.expand_more,
                      size: 17, color: ZT.inkFaint),
                ]),
                const SizedBox(height: 7),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 5,
                    backgroundColor: ZT.line,
                    color: ZT.primary,
                  ),
                ),
                if (!_open && current.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 7),
                    child: Text('▶ ${current.first.content}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: ZT.primary)),
                  ),
                if (_open)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      children: [
                        for (final step in widget.steps)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 18,
                                  child: step.completed
                                      ? Icon(Icons.check_box_rounded,
                                          size: 15, color: ZT.primary)
                                      : step.inProgress
                                          ? Icon(
                                              Icons.indeterminate_check_box_rounded,
                                              size: 15,
                                              color: ZT.lemon)
                                          : Icon(Icons.check_box_outline_blank_rounded,
                                              size: 15,
                                              color:
                                                  ZT.inkFaint.withValues(alpha: 0.6)),
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    step.content,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.4,
                                      fontFamily: ZT.mono,
                                      color: step.completed
                                          ? ZT.inkFaint
                                          : ZT.ink,
                                      decoration: step.completed
                                          ? TextDecoration.lineThrough
                                          : null,
                                      fontWeight: step.inProgress
                                          ? FontWeight.w700
                                          : FontWeight.w400,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
