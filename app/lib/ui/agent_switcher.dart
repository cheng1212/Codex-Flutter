import 'dart:async';

import 'package:flutter/material.dart';

import '../session_utils.dart';
import '../theme.dart';

/// UI destination only; never normalize this key as a native engine.
const kZCodeRemoteDestination = 'zcode-remote';

String agentDestinationLabel(String id) =>
    id == kZCodeRemoteDestination ? 'ZCode' : engineLabel(id);

class AgentSwitcher extends StatefulWidget {
  const AgentSwitcher({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final String selected;
  final ValueChanged<String> onSelected;

  @override
  State<AgentSwitcher> createState() => _AgentSwitcherState();
}

class _AgentSwitcherState extends State<AgentSwitcher> {
  static const _destinations = [...kEngines, kZCodeRemoteDestination];
  final _chips = <String, GlobalKey>{
    for (final id in _destinations) id: GlobalKey(),
  };

  @override
  void initState() {
    super.initState();
    _revealSelection();
  }

  @override
  void didUpdateWidget(AgentSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected != widget.selected) _revealSelection();
  }

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _chips[widget.selected]?.currentContext;
      // The strip is the only scrollable ancestor of these chips.
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target,
            alignment: 0.5, duration: const Duration(milliseconds: 170)));
      }
    });
  }

  Future<void> _showAll() async {
    var query = '';
    final dest = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: ZT.surface,
      builder: (context) => StatefulBuilder(builder: (context, update) {
        final filtered = _destinations.where((id) {
          return agentDestinationLabel(id).toLowerCase().contains(query);
        }).toList();
        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: FractionallySizedBox(
            heightFactor: 0.68,
            child: SafeArea(
              top: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('切换 Agent',
                            style: TextStyle(color: ZT.ink, fontSize: 22, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 10),
                        TextField(
                          onChanged: (value) => update(() => query = value.trim().toLowerCase()),
                          textInputAction: TextInputAction.search,
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search_rounded),
                            hintText: '搜索 Agent',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: filtered.isEmpty
                        ? Center(child: Text('找不到对应的 Agent', style: TextStyle(color: ZT.inkSoft)))
                        : ListView.builder(
                            itemCount: filtered.length,
                            itemBuilder: (context, index) {
                              final id = filtered[index];
                              final selected = widget.selected == id;
                              return ListTile(
                                selected: selected,
                                selectedTileColor: ZT.primaryTint,
                                selectedColor: ZT.primaryText,
                                leading: Icon(id == kZCodeRemoteDestination
                                    ? Icons.language_rounded : Icons.terminal_rounded),
                                title: Text(agentDestinationLabel(id)),
                                subtitle: Text(switch (id) {
                                  kZCodeRemoteDestination => '官方网页远控',
                                  kEngineWorkbuddy => 'WorkBuddy CLI · 需单独登录',
                                  _ => '原生会话',
                                }),
                                trailing: selected ? const Icon(Icons.check_rounded) : null,
                                onTap: () => Navigator.pop(context, id),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),
        );
      }),
    );
    if (mounted && dest != null) widget.onSelected(dest);
  }

  Widget _chip(String id) {
    final selected = widget.selected == id;
    return Padding(
      key: _chips[id],
      padding: const EdgeInsetsDirectional.only(end: 5),
      child: Semantics(
        selected: selected,
        button: true,
        child: InkWell(
          onTap: () => widget.onSelected(id),
          borderRadius: BorderRadius.circular(999),
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: ShapeDecoration(
              color: selected ? ZT.primaryTint : ZT.surface,
              shape: StadiumBorder(
                side: BorderSide(color: selected ? ZT.primary : ZT.edge),
              ),
            ),
            child: Text(
              agentDestinationLabel(id),
              maxLines: 1,
              style: TextStyle(
                color: selected ? ZT.primaryText : ZT.inkSoft,
                fontSize: 13,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 8, 14, 0),
    child: Row(children: [
      Expanded(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: _destinations.map(_chip).toList()),
        ),
      ),
      const SizedBox(width: 4),
      Tooltip(
        message: '全部 Agent',
        child: TextButton.icon(
          onPressed: _showAll,
          style: TextButton.styleFrom(
            foregroundColor: ZT.inkSoft,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(44, 44),
          ),
          icon: const Icon(Icons.apps_rounded, size: 17),
          label: const Text('全部 Agent'),
        ),
      ),
    ]),
  );
}
