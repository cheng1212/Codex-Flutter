// 用量页：今天 / 7 天 / 30 天的 Token 汇总、额度、每日趋势与排行。
// 数据来自服务端 GET /api/usage/summary（读 Codex rollout 统计）。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../cloud_client.dart';
import '../palette.dart';
import 'common.dart';

class UsageTab extends StatefulWidget {
  final CloudClient client;
  const UsageTab(this.client, {super.key});
  @override
  State<UsageTab> createState() => _UsageTabState();
}

class _UsageTabState extends State<UsageTab> {
  String range = 'today';
  int rank = 0; // 0 模型 1 项目 2 会话
  final _cache = <String, Map<String, dynamic>>{};
  bool loading = false;
  String? error;

  Map<String, dynamic>? get data => _cache[range];

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final r = range;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final d = await widget.client.usageSummary(r);
      _cache[r] = d;
    } catch (e) {
      if (r == range) error = e.toString().replaceFirst('Exception: ', '');
    }
    if (mounted) setState(() => loading = false);
  }

  void pick(String r) {
    if (r == range) return;
    setState(() => range = r);
    load();
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          PageTitle('用量', actions: [
            IconButton(
              tooltip: '刷新',
              onPressed: loading ? null : load,
              icon: loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(Icons.refresh_rounded, color: ink),
            ),
          ]),
          _rangeTabs(),
          if (error != null && d == null)
            Padding(
              padding: const EdgeInsets.all(20),
              child: SurfaceCard(
                margin: EdgeInsets.zero,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('用量数据加载失败', style: TextStyle(fontWeight: FontWeight.w800, color: ink)),
                  const SizedBox(height: 4),
                  Text('$error\n\n服务端需要更新到包含 /api/usage 接口的版本。',
                      style: TextStyle(fontSize: 12.5, color: muted, height: 1.45)),
                  const SizedBox(height: 8),
                  TextButton(onPressed: load, child: const Text('重试')),
                ]),
              ),
            )
          else if (d == null)
            const Padding(padding: EdgeInsets.all(60), child: Center(child: CircularProgressIndicator()))
          else ...[
            _overview(d),
            _limits(d['rateLimits']),
            SectionLabel('每日用量趋势（Token）', trailing: _legend()),
            _chart(d),
            SectionLabel('排行'),
            _ranking(d),
          ],
        ],
      ),
    );
  }

  Widget _rangeTabs() {
    Widget tab(String value, String label) {
      final on = range == value;
      return Expanded(
        child: GestureDetector(
          onTap: () => pick(value),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: on ? teal : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(label,
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: on ? pal.primaryText : muted)),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: border),
        ),
        child: Row(children: [tab('today', '今天'), tab('7d', '7天'), tab('30d', '30天')]),
      ),
    );
  }

  Widget _delta(num now, num before) {
    if (before <= 0) return Text(now > 0 ? '新增' : '—', style: TextStyle(fontSize: 12, color: muted));
    final pct = (now - before) / before * 100;
    final up = pct >= 0;
    // 用得少是好事：Token 下降显示绿色
    final color = up ? amber : green;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(up ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded, size: 13, color: color),
      Text('${pct.abs().toStringAsFixed(0)}%', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
      Text('  较上期', style: TextStyle(fontSize: 11, color: faint)),
    ]);
  }

  Widget _overview(Map<String, dynamic> d) {
    final t = Map<String, dynamic>.from(d['totals'] as Map? ?? {});
    final p = Map<String, dynamic>.from(d['previous'] as Map? ?? {});
    num n(dynamic v) => v is num ? v : 0;
    Widget card(String title, String value, Widget delta, {String? sub}) => Expanded(
          child: SurfaceCard(
            margin: EdgeInsets.zero,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: TextStyle(fontSize: 13, color: muted, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Text(value, style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, color: ink, letterSpacing: -0.8)),
              const SizedBox(height: 4),
              delta,
              if (sub != null) ...[
                const SizedBox(height: 6),
                Text(sub, style: TextStyle(fontSize: 11, color: faint)),
              ],
            ]),
          ),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(children: [
        card('总 Token', formatTokens(n(t['total'])), _delta(n(t['total']), n(p['total'])),
            sub: '输入 ${formatTokens(n(t['input']))} · 输出 ${formatTokens(n(t['output']))}'),
        const SizedBox(width: 10),
        card('会话次数', '${n(t['sessions'])}', _delta(n(t['sessions']), n(p['sessions'])),
            sub: '共 ${n(t['turns'])} 次模型调用'),
      ]),
    );
  }

  Widget _limits(dynamic raw) {
    final rl = raw is Map ? raw : null;
    Widget row(IconData icon, String title, dynamic w) {
      final m = w is Map ? w : null;
      final pct = (m?['usedPercent'] is num ? (m!['usedPercent'] as num).toDouble() : 0.0).clamp(0.0, 100.0);
      final resets = DateTime.tryParse(m?['resetsAt']?.toString() ?? '')?.toLocal();
      final color = pct >= 90 ? rose : (pct >= 75 ? amber : teal);
      String left = '';
      if (resets != null) {
        final diff = resets.difference(DateTime.now());
        if (diff.isNegative) {
          left = '已重置';
        } else if (diff.inDays > 0) {
          left = '${diff.inDays} 天 ${diff.inHours % 24} 小时后重置';
        } else if (diff.inHours > 0) {
          left = '${diff.inHours} 小时 ${diff.inMinutes % 60} 分后重置';
        } else {
          left = '${diff.inMinutes} 分钟后重置';
        }
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(icon, size: 18, color: teal),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink))),
            Text(m == null ? '暂无数据' : '已用 ${pct.toStringAsFixed(0)}%',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: m == null ? faint : color)),
          ]),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(value: pct / 100, minHeight: 7, color: color, backgroundColor: surfaceAlt),
          ),
          if (left.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(left, style: TextStyle(fontSize: 11.5, color: muted)),
            ),
        ]),
      );
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SectionLabel('额度使用',
          trailing: Tooltip(
            message: '来自 Codex 最近一次回报的额度快照，订阅登录（ChatGPT）时才有',
            triggerMode: TooltipTriggerMode.tap,
            child: Icon(Icons.info_outline_rounded, size: 17, color: faint),
          )),
      SurfaceCard(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
        child: rl == null
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text('还没有额度数据。使用 ChatGPT 账号登录 Codex 并完成一轮对话后会显示。',
                    style: TextStyle(fontSize: 12.5, color: muted, height: 1.4)),
              )
            : Column(children: [
                row(Icons.schedule_rounded, '每 5 小时额度', rl['primary']),
                Divider(height: 1, color: border),
                row(Icons.calendar_month_rounded, '每周额度', rl['secondary']),
              ]),
      ),
    ]);
  }

  Widget _legend() {
    Widget dot(Color c, String t) => Padding(
          padding: const EdgeInsets.only(left: 10),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 8, height: 8, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
            const SizedBox(width: 4),
            Text(t, style: TextStyle(fontSize: 11.5, color: muted)),
          ]),
        );
    return Row(mainAxisSize: MainAxisSize.min, children: [
      dot(pal.chartInput, '输入'),
      dot(pal.chartOutput, '输出'),
      dot(pal.chartCached, '缓存'),
    ]);
  }

  Widget _chart(Map<String, dynamic> d) {
    final series = (d['series'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => _Bar(
              e['label']?.toString() ?? '',
              (e['input'] as num? ?? 0).toDouble(),
              (e['output'] as num? ?? 0).toDouble(),
              (e['cached'] as num? ?? 0).toDouble(),
            ))
        .toList();
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(8, 14, 12, 8),
      child: SizedBox(
        height: 190,
        child: series.every((b) => b.total == 0)
            ? Center(child: Text('这段时间没有用量', style: TextStyle(color: muted)))
            : CustomPaint(painter: _BarChartPainter(series, ink: muted, grid: border), size: Size.infinite),
      ),
    );
  }

  Widget _ranking(Map<String, dynamic> d) {
    final key = ['models', 'projects', 'sessions'][rank];
    final rows = (d[key] as List? ?? const []).whereType<Map>().toList();
    final max = rows.isEmpty ? 1.0 : rows.map((r) => (r['total'] as num? ?? 0).toDouble()).reduce(math.max);
    return SurfaceCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SegmentedButton<int>(
          showSelectedIcon: false,
          style: SegmentedButton.styleFrom(
            selectedBackgroundColor: primarySoft,
            selectedForegroundColor: teal,
            foregroundColor: muted,
            side: BorderSide(color: border),
            visualDensity: VisualDensity.compact,
          ),
          segments: const [
            ButtonSegment(value: 0, label: Text('按模型')),
            ButtonSegment(value: 1, label: Text('按项目')),
            ButtonSegment(value: 2, label: Text('按会话')),
          ],
          selected: {rank},
          onSelectionChanged: (v) => setState(() => rank = v.first),
        ),
        const SizedBox(height: 6),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Center(child: Text('暂无数据', style: TextStyle(color: muted))),
          ),
        for (var i = 0; i < rows.length; i++) _rankRow(i, rows[i], max),
      ]),
    );
  }

  Widget _rankRow(int i, Map r, double max) {
    final total = (r['total'] as num? ?? 0).toDouble();
    final title = (r['title'] ?? r['name'] ?? '').toString();
    final sub = rank == 2 ? r['project']?.toString() : (rank == 1 ? r['path']?.toString() : null);
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          SizedBox(
            width: 22,
            child: Text('${i + 1}', style: TextStyle(fontWeight: FontWeight.w800, color: i < 3 ? teal : faint)),
          ),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink)),
              if (sub != null && sub.isNotEmpty)
                Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: faint)),
            ]),
          ),
          const SizedBox(width: 8),
          Text(formatTokens(total), style: TextStyle(fontWeight: FontWeight.w800, color: ink)),
        ]),
        Padding(
          padding: const EdgeInsets.only(left: 22, top: 5),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: max <= 0 ? 0 : total / max,
              minHeight: 4,
              color: pal.chartInput,
              backgroundColor: surfaceAlt,
            ),
          ),
        ),
      ]),
    );
  }
}

class _Bar {
  final String label;
  final double input, output, cached;
  _Bar(this.label, this.input, this.output, this.cached);
  double get total => input + output + cached;
}

/// 堆叠柱状图：下 输入、中 缓存、上 输出；纵轴自动取整。
class _BarChartPainter extends CustomPainter {
  final List<_Bar> bars;
  final Color ink, grid;
  _BarChartPainter(this.bars, {required this.ink, required this.grid});

  @override
  void paint(Canvas canvas, Size size) {
    const left = 36.0, bottom = 20.0, top = 6.0;
    final w = size.width - left;
    final h = size.height - bottom - top;
    final maxV = bars.map((b) => b.total).fold<double>(0, math.max);
    final step = _niceStep(maxV / 4);
    final yMax = math.max(step * 4, 1.0);
    final text = TextPainter(textDirection: TextDirection.ltr);
    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (var i = 0; i <= 4; i++) {
      final v = step * i;
      final y = top + h - h * (v / yMax);
      canvas.drawLine(Offset(left, y), Offset(size.width, y), gridPaint);
      text.text = TextSpan(text: formatTokens(v), style: TextStyle(fontSize: 9.5, color: ink));
      text.layout();
      text.paint(canvas, Offset(left - text.width - 5, y - text.height / 2));
    }
    final slot = w / bars.length;
    final barW = math.min(slot * 0.58, 18.0);
    // 标签太密时隔几个显示一个
    final labelEvery = (bars.length / 7).ceil();
    for (var i = 0; i < bars.length; i++) {
      final b = bars[i];
      final x = left + slot * i + (slot - barW) / 2;
      var y = top + h;
      for (final (v, c) in [(b.input, pal.chartInput), (b.cached, pal.chartCached), (b.output, pal.chartOutput)]) {
        if (v <= 0) continue;
        final bh = h * (v / yMax);
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(x, y - bh, barW, bh), const Radius.circular(2.5)),
          Paint()..color = c,
        );
        y -= bh;
      }
      if (i % labelEvery == 0) {
        text.text = TextSpan(text: b.label, style: TextStyle(fontSize: 9.5, color: ink));
        text.layout();
        text.paint(canvas, Offset(left + slot * i + slot / 2 - text.width / 2, size.height - bottom + 5));
      }
    }
  }

  static double _niceStep(double raw) {
    if (raw <= 0) return 1;
    final mag = math.pow(10, (math.log(raw) / math.ln10).floor()).toDouble();
    for (final m in [1, 2, 2.5, 5, 10]) {
      if (raw <= m * mag) return m * mag;
    }
    return 10 * mag;
  }

  @override
  bool shouldRepaint(_BarChartPainter old) => old.bars != bars || old.ink != ink || old.grid != grid;
}
