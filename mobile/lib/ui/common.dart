// 跨页面复用的小组件：卡片、状态徽标、上下文环、Token 数字格式。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../palette.dart';

/// 12345 → 12.3k，1234567 → 1.23M
String formatTokens(num? v) {
  final n = (v ?? 0).toDouble();
  if (n >= 1e6) return '${(n / 1e6).toStringAsFixed(n >= 1e7 ? 1 : 2)}M';
  if (n >= 1e3) return '${(n / 1e3).toStringAsFixed(n >= 1e5 ? 0 : 1)}k';
  return n.round().toString();
}

String formatDuration(int ms) {
  if (ms < 1000) return '${ms}ms';
  final s = ms / 1000;
  if (s < 60) return '${s.toStringAsFixed(1)} s';
  final m = s ~/ 60;
  return '$m 分 ${(s % 60).round()} 秒';
}

/// 会话列表里的时间：今天 10:20 / 昨天 / 11月30日
String activityLabel(DateTime? t) {
  if (t == null) return '';
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final hm = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  final diff = today.difference(day).inDays;
  if (diff == 0) return '今天 $hm';
  if (diff == 1) return '昨天 $hm';
  if (t.year == now.year) return '${t.month}月${t.day}日';
  return '${t.year}/${t.month}/${t.day}';
}

/// 白底圆角卡片（深色下为 #111827）。
class SurfaceCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final EdgeInsetsGeometry margin;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;
  const SurfaceCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.margin = const EdgeInsets.fromLTRB(16, 0, 16, 10),
    this.padding = const EdgeInsets.all(14),
    this.color,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        decoration: BoxDecoration(
          color: color ?? surface,
          borderRadius: BorderRadius.circular(Radii.card),
          border: Border.all(color: borderColor ?? border),
          boxShadow: pal.isDark ? null : [BoxShadow(color: pal.shadow, blurRadius: 14, offset: const Offset(0, 4))],
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.card),
          child: InkWell(
            borderRadius: BorderRadius.circular(Radii.card),
            onTap: onTap,
            onLongPress: onLongPress,
            child: Padding(padding: padding, child: child),
          ),
        ),
      );
}

enum BadgeKind { running, success, queued, failed, thinking, danger, neutral }

/// 状态徽标：图标 + 颜色 + 文字，三者同时出现，不只靠颜色区分。
class StatusBadge extends StatelessWidget {
  final BadgeKind kind;
  final String text;
  final bool large;
  const StatusBadge(this.kind, this.text, {super.key, this.large = false});

  static (BadgeKind, String) forSession(String status) => switch (status) {
        'running' => (BadgeKind.running, '运行中'),
        'queued' => (BadgeKind.queued, '排队中'),
        'completed' => (BadgeKind.success, '已完成'),
        'failed' => (BadgeKind.failed, '失败'),
        'aborted' => (BadgeKind.neutral, '已停止'),
        'interrupted' => (BadgeKind.queued, '未完成'),
        _ => (BadgeKind.neutral, '空闲'),
      };

  @override
  Widget build(BuildContext context) {
    final (Color fg, Color bg, IconData icon) = switch (kind) {
      BadgeKind.running => (teal, primarySoft, Icons.sync_rounded),
      BadgeKind.success => (green, greenBg, Icons.check_circle_rounded),
      BadgeKind.queued => (amber, amberBg, Icons.pause_circle_filled_rounded),
      BadgeKind.failed => (rose, roseBg, Icons.cancel_rounded),
      BadgeKind.thinking => (grape, grapeBg, Icons.psychology_rounded),
      BadgeKind.danger => (rose, roseBg, Icons.gpp_maybe_rounded),
      BadgeKind.neutral => (muted, surfaceAlt, Icons.radio_button_unchecked_rounded),
    };
    final size = large ? 15.0 : 12.0;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: large ? 10 : 7, vertical: large ? 5 : 2.5),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(large ? 10 : 7)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: size, color: fg),
        const SizedBox(width: 3),
        Text(text, style: TextStyle(fontSize: large ? 13 : 11, fontWeight: FontWeight.w700, color: fg)),
      ]),
    );
  }
}

/// 页面大标题行：标题 + 右侧操作。
class PageTitle extends StatelessWidget {
  final String title;
  final List<Widget> actions;
  const PageTitle(this.title, {super.key, this.actions = const []});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 8, 10),
        child: Row(children: [
          Expanded(
            child: Text(title, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: ink, letterSpacing: -0.5)),
          ),
          ...actions,
        ]),
      );
}

class SectionLabel extends StatelessWidget {
  final String text;
  final Widget? trailing;
  const SectionLabel(this.text, {super.key, this.trailing});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
        child: Row(children: [
          Text(text, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink)),
          const Spacer(),
          ?trailing,
        ]),
      );
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title, detail;
  const EmptyState(this.icon, this.title, this.detail, {super.key});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 70, horizontal: 30),
        child: Column(children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(color: primarySoft, shape: BoxShape.circle),
            child: Icon(icon, size: 30, color: teal),
          ),
          const SizedBox(height: 14),
          Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink)),
          const SizedBox(height: 4),
          Text(detail, textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 13)),
        ]),
      );
}

/// 上下文占用环：≥80% 变琥珀色，≥95% 变红。
class ContextRing extends StatelessWidget {
  final double percent; // 0-100
  final double size;
  const ContextRing({super.key, required this.percent, this.size = 38});
  @override
  Widget build(BuildContext context) {
    final color = percent >= 95 ? rose : (percent >= 80 ? amber : teal);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _RingPainter(percent / 100, color, border),
        child: Center(
          child: Text('${percent.round()}%',
              style: TextStyle(fontSize: size * 0.27, fontWeight: FontWeight.w800, color: color)),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double value;
  final Color color, track;
  _RingPainter(this.value, this.color, this.track);
  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.1;
    final rect = Offset.zero & size;
    final r = rect.deflate(stroke / 2);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(r, 0, math.pi * 2, false, p..color = track);
    canvas.drawArc(r, -math.pi / 2, math.pi * 2 * value.clamp(0.0, 1.0), false, p..color = color);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.value != value || old.color != color || old.track != track;
}

/// 品牌图标 </>
class Brand extends StatelessWidget {
  final double size;
  const Brand({super.key, this.size = 48});
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
          ),
          borderRadius: BorderRadius.circular(size * .28),
          boxShadow: const [BoxShadow(color: Color(0x332563EB), blurRadius: 18, offset: Offset(0, 7))],
        ),
        child: Icon(Icons.code_rounded, color: Colors.white, size: size * .55),
      );
}
