import 'package:flutter/material.dart';

import 'family_help.dart';

class FamilyHelpInbox extends StatefulWidget {
  const FamilyHelpInbox({
    super.key,
    required this.messages,
    required this.onRead,
    required this.onDelete,
    this.onCall,
    this.onEnableNotifications,
    this.onEnableBackground,
    this.onEnableExactReminder,
  });

  final List<FamilyHelpMessage> messages;
  final void Function(String id) onRead;
  final Future<bool> Function(Set<String> ids) onDelete;
  final VoidCallback? onEnableNotifications;
  final VoidCallback? onEnableBackground;
  final void Function(String id)? onCall;
  final VoidCallback? onEnableExactReminder;

  @override
  State<FamilyHelpInbox> createState() => _FamilyHelpInboxState();
}

class _FamilyHelpInboxState extends State<FamilyHelpInbox> {
  final _selected = <String>{};
  bool _deleting = false;

  @override
  void didUpdateWidget(covariant FamilyHelpInbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ids = widget.messages.map((message) => message.id).toSet();
    _selected.retainAll(ids);
  }

  void _toggle(String id) => setState(() {
    if (!_selected.add(id)) _selected.remove(id);
  });

  Future<void> _confirmDelete(Set<String> ids) async {
    if (_deleting || ids.isEmpty) return;
    _deleting = true;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(ids.length == 1 ? '刪除這則求助紀錄？' : '刪除這 ${ids.length} 則求助紀錄？'),
          content: const Text('會從這台裝置的紀錄移除。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      if (await widget.onDelete(ids)) {
        if (mounted) setState(() => _selected.removeAll(ids));
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('無法刪除，請稍後再試。')));
      }
    } finally {
      _deleting = false;
    }
  }

  void _open(FamilyHelpMessage message) {
    widget.onRead(message.id);
    final conversation = message.conversation;
    if (conversation == null) return;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('語音對話紀錄'),
        content: SingleChildScrollView(
          child: SelectableText(conversation, style: Theme.of(context).textTheme.bodyLarge),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('關閉')),
        ],
      ),
    );
  }

  Widget _deleteBackground(BuildContext context, Alignment alignment) => Container(
    color: Theme.of(context).colorScheme.errorContainer,
    alignment: alignment,
    padding: const EdgeInsets.symmetric(horizontal: 22),
    child: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.onErrorContainer),
  );

  @override
  Widget build(BuildContext context) {
    final date = MaterialLocalizations.of(context);
    final messages = widget.messages;
    final selecting = _selected.isNotEmpty;
    return Column(
      children: [
        if (widget.onEnableNotifications != null)
          TextButton(
            onPressed: widget.onEnableNotifications,
            child: const Text('開啟求助與 SOS 通知'),
          ),
        if (widget.onEnableBackground != null)
          TextButton(
            onPressed: widget.onEnableBackground,
            child: const Text('允許背景接收求助'),
          ),
        if (widget.onEnableExactReminder != null)
          ListTile(
            title: const Text('允許 SOS 準時提醒'),
            subtitle: const Text('開啟鬧鐘與提醒權限，讓尚未查看的 SOS 準時再次提醒。'),
            trailing: const Icon(Icons.chevron_right),
            onTap: widget.onEnableExactReminder,
          ),
        if (selecting)
          Row(
            children: [
              Text('已選取 ${_selected.length} 則'),
              const Spacer(),
              TextButton(
                onPressed: () => setState(() {
                  if (_selected.length == messages.length) {
                    _selected.clear();
                  } else {
                    _selected.addAll(messages.map((message) => message.id));
                  }
                }),
                child: Text(_selected.length == messages.length ? '取消全選' : '全選'),
              ),
              IconButton(
                tooltip: '刪除選取紀錄',
                onPressed: () => _confirmDelete(Set.of(_selected)),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        Expanded(
          child: messages.isEmpty
              ? const Center(child: Text('目前沒有求助訊息。'))
              : ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final message = messages[index];
                    final time = DateTime.fromMillisecondsSinceEpoch(message.sentAt);
                    final when = '${date.formatShortDate(time)} ${date.formatTimeOfDay(TimeOfDay.fromDateTime(time))}';
                    return Dismissible(
                      key: ValueKey(message.id),
                      direction: selecting ? DismissDirection.none : DismissDirection.horizontal,
                      background: _deleteBackground(context, Alignment.centerLeft),
                      secondaryBackground: _deleteBackground(context, Alignment.centerRight),
                      confirmDismiss: (_) async {
                        await _confirmDelete({message.id});
                        return false;
                      },
                      child: Card(
                        child: ListTile(
                          selected: _selected.contains(message.id),
                          leading: selecting
                              ? Icon(_selected.contains(message.id) ? Icons.check_box : Icons.check_box_outline_blank)
                              : Badge(
                                  isLabelVisible: message.unread,
                                  child: Icon(message.emergency ? Icons.warning_amber_rounded : Icons.notifications_outlined,
                                    color: message.emergency ? Theme.of(context).colorScheme.error : null,
                                  ),
                                ),
                          title: Text(message.emergency ? 'SOS · ${message.text}' : message.text,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          subtitle: Text(message.conversation == null ? when : '$when・點一下看完整對話'),
                          onLongPress: () => _toggle(message.id),
                          onTap: selecting ? () => _toggle(message.id) : () => _open(message),
                          trailing: selecting
                              ? null
                              : IconButton(
                                  tooltip: '視訊回撥',
                                  icon: const Icon(Icons.video_call_outlined),
                                  onPressed: widget.onCall == null ? null : () => widget.onCall!(message.id),
                                ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
