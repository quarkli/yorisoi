import 'package:flutter/material.dart';

import 'family_help.dart';

class FamilyHelpInbox extends StatefulWidget {
  const FamilyHelpInbox({
    super.key,
    required this.messages,
    required this.onRead,
    required this.onDelete,
    this.onEnableNotifications,
    this.onEnableBackground,
    this.onEnableExactReminder,
  });

  final List<FamilyHelpMessage> messages;
  final void Function(String id) onRead;
  final Future<bool> Function(Set<String> ids) onDelete;
  final VoidCallback? onEnableNotifications;
  final VoidCallback? onEnableBackground;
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
      if (await deleteHelpRecords(context, ids, widget.onDelete) && mounted) {
        setState(() => _selected.removeAll(ids));
      }
    } finally {
      _deleting = false;
    }
  }

  void _open(int index) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => FamilyHelpMessagePage(
        messages: List.of(widget.messages),
        initialIndex: index,
        onRead: widget.onRead,
        onDelete: widget.onDelete,
      ),
    ));
  }

  Widget _deleteBackground(BuildContext context, Alignment alignment) => Container(
    color: Theme.of(context).colorScheme.errorContainer,
    alignment: alignment,
    padding: const EdgeInsets.symmetric(horizontal: 22),
    child: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.onErrorContainer),
  );

  @override
  Widget build(BuildContext context) {
    final messages = widget.messages;
    final selecting = _selected.isNotEmpty;
    final scheme = Theme.of(context).colorScheme;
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
                    final when = helpMessageTime(context, message);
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
                        color: message.unread
                            ? (message.emergency ? scheme.error : scheme.primary)
                            : null,
                        child: ListTile(
                          selected: _selected.contains(message.id),
                          textColor: message.unread
                              ? (message.emergency ? scheme.onError : scheme.onPrimary)
                              : null,
                          leading: selecting
                              ? Icon(_selected.contains(message.id) ? Icons.check_box : Icons.check_box_outline_blank,
                                  color: message.unread
                                      ? (message.emergency ? scheme.onError : scheme.onPrimary)
                                      : null)
                              : null,
                          title: Text(message.emergency ? 'SOS · ${message.text}' : message.text,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              fontWeight: message.unread ? FontWeight.bold : null,
                              color: message.unread
                                  ? (message.emergency ? scheme.onError : scheme.onPrimary)
                                  : null,
                            ),
                          ),
                          subtitle: Text(message.unread ? '$when・未讀' : when),
                          onLongPress: () => _toggle(message.id),
                          onTap: selecting ? () => _toggle(message.id) : () => _open(index),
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

String helpMessageTime(BuildContext context, FamilyHelpMessage message) {
  final date = MaterialLocalizations.of(context);
  final time = DateTime.fromMillisecondsSinceEpoch(message.sentAt);
  return '${date.formatShortDate(time)} ${date.formatTimeOfDay(TimeOfDay.fromDateTime(time))}';
}

/// Asks before deleting help records; returns whether they were deleted.
Future<bool> deleteHelpRecords(BuildContext context, Set<String> ids,
    Future<bool> Function(Set<String> ids) onDelete) async {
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
  if (confirmed != true || !context.mounted) return false;
  if (await onDelete(ids)) return true;
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('無法刪除，請稍後再試。')));
  }
  return false;
}

/// One help message at a time, with its whole conversation. Swipe sideways for
/// the next or previous message; the bar shows when it was sent and deletes it.
class FamilyHelpMessagePage extends StatefulWidget {
  const FamilyHelpMessagePage({
    super.key,
    required this.messages,
    required this.initialIndex,
    required this.onRead,
    required this.onDelete,
  });

  final List<FamilyHelpMessage> messages;
  final int initialIndex;
  final void Function(String id) onRead;
  final Future<bool> Function(Set<String> ids) onDelete;

  @override
  State<FamilyHelpMessagePage> createState() => _FamilyHelpMessagePageState();
}

class _FamilyHelpMessagePageState extends State<FamilyHelpMessagePage> {
  late final List<FamilyHelpMessage> _messages = widget.messages;
  late int _index = widget.initialIndex.clamp(0, _messages.length - 1);
  late final _pages = PageController(initialPage: _index);
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _read(_index);
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _read(int index) {
    if (index >= 0 && index < _messages.length) widget.onRead(_messages[index].id);
  }

  Future<void> _delete() async {
    if (_deleting || _messages.isEmpty) return;
    _deleting = true;
    try {
      final message = _messages[_index];
      if (!await deleteHelpRecords(context, {message.id}, widget.onDelete) || !mounted) return;
      if (_messages.length == 1) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _messages.removeAt(_index);
        if (_index >= _messages.length) _index = _messages.length - 1;
      });
      _pages.jumpToPage(_index);
      _read(_index);
    } finally {
      _deleting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = _messages[_index];
    return Scaffold(
      appBar: AppBar(
        title: Text(helpMessageTime(context, current)),
        actions: [
          IconButton(
            tooltip: '刪除這則訊息',
            icon: const Icon(Icons.delete_outline),
            onPressed: _delete,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _pages,
              itemCount: _messages.length,
              onPageChanged: (index) {
                setState(() => _index = index);
                _read(index);
              },
              itemBuilder: (context, index) {
                final message = _messages[index];
                return SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (message.emergency)
                        Text('SOS', style: theme.textTheme.titleLarge?.copyWith(
                          color: theme.colorScheme.error, fontWeight: FontWeight.bold,
                        )),
                      SelectableText(message.text, style: theme.textTheme.titleLarge),
                      if (message.conversation case final conversation?) ...[
                        const SizedBox(height: 20),
                        Text('語音對話紀錄', style: theme.textTheme.titleMedium),
                        const SizedBox(height: 8),
                        SelectableText(conversation, style: theme.textTheme.bodyLarge),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
          if (_messages.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Text('第 ${_index + 1} / ${_messages.length} 則・左右滑動看上下一則',
                style: theme.textTheme.bodyMedium),
            ),
        ],
      ),
    );
  }
}
