// 任务中心:子代理 / 后台任务 / 定时任务 三 Tab 弹窗,底部「任务」磁贴呼出。
import 'package:flutter/material.dart';

import '../panel_utils.dart';
import '../state/reducer.dart';
import '../state/zapp.dart';
import '../theme.dart';
import 'chat_panels.dart';
import 'crons_sheet.dart';

class TasksSheet extends StatefulWidget {
  final ZApp app;
  final String sessionId;
  final List<ToolRow> rows;

  const TasksSheet({super.key, required this.app, required this.sessionId, required this.rows});

  @override
  State<TasksSheet> createState() => _TasksSheetState();
}

class _TasksSheetState extends State<TasksSheet> {
  int _tabIndex = 0;
  int _cronCount = 0;

  ZApp get app => widget.app;
  List<ToolRow> get rows => widget.rows;

  @override
  void initState() {
    super.initState();
    _loadCronCount();
  }

  /// 定时任务数:Tab 角标用;行数据由 CronsPanel 自己拉,这里只取条数。
  Future<void> _loadCronCount() async {
    final list = await app.crons(sessionId: widget.sessionId, includePaused: true);
    if (mounted) setState(() => _cronCount = list.length);
  }

  @override
  Widget build(BuildContext context) {
    final subagentCount = deriveSubagents(rows).length;
    final backgroundCount = deriveBackgrounds(rows).length;
    final counts = [subagentCount, backgroundCount, _cronCount];
    return DefaultTabController(
      length: 3,
      child: SafeArea(
        child: Container(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.75),
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            sheetHandle(),
            const SizedBox(height: 10),
            Row(children: [
              Icon(Icons.checklist_rounded, size: 18, color: ZT.primary),
              const SizedBox(width: 8),
              const Expanded(
                  child: Text('任务中心', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
              IconButton(
                tooltip: '关闭',
                icon: Icon(Icons.close_rounded, size: 18, color: ZT.inkSoft),
                onPressed: () => Navigator.pop(context),
              ),
            ]),
            const SizedBox(height: 4),
            TabBar(
              indicatorColor: ZT.primary,
              labelColor: ZT.primary,
              unselectedLabelColor: ZT.inkSoft,
              onTap: (i) => setState(() => _tabIndex = i),
              tabs: [
                _tab('子代理', Icons.hub_rounded, counts[0], 0),
                _tab('后台任务', Icons.memory_rounded, counts[1], 1),
                _tab('定时任务', Icons.alarm_rounded, counts[2], 2),
              ],
            ),
            const SizedBox(height: 8),
            Flexible(
              child: TabBarView(children: [
                SubagentsPanel(app: app, sessionId: widget.sessionId, rows: rows),
                BackgroundsPanel(app: app, sessionId: widget.sessionId),
                CronsPanel(app: app, sessionId: widget.sessionId),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  /// 带数量角标的 Tab:有内容才显示角标(0 不占位)。
  Widget _tab(String label, IconData icon, int count, int index) {
    final selected = _tabIndex == index;
    final color = selected ? ZT.primary : ZT.inkSoft;
    return Tab(
      height: 40,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 17, color: color),
        const SizedBox(width: 4),
        Text(label,
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: color)),
        if (count > 0) ...[
          const SizedBox(width: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: ShapeDecoration(
              color: ZT.primary.withValues(alpha: 0.12),
              shape: const StadiumBorder(),
            ),
            child: Text('$count',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ZT.primaryText)),
          ),
        ],
      ]),
    );
  }
}
