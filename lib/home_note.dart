import 'dart:async';

import 'package:flutter/material.dart';

typedef DisplayHomeNote = ({String id, String name, String text});

class RotatingHomeNotes extends StatefulWidget {
  const RotatingHomeNotes({super.key, required this.notes, required this.builder});

  final List<DisplayHomeNote> notes;
  final Widget Function(BuildContext, DisplayHomeNote) builder;

  @override
  State<RotatingHomeNotes> createState() => _RotatingHomeNotesState();
}

class _RotatingHomeNotesState extends State<RotatingHomeNotes> {
  Timer? _rotation;
  String? _currentId;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(RotatingHomeNotes oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (!widget.notes.any((note) => note.id == _currentId)) {
      _currentId = widget.notes.isEmpty ? null : widget.notes.first.id;
      _rotation?.cancel();
      _rotation = null;
    }
    if (widget.notes.length < 2) {
      _rotation?.cancel();
      _rotation = null;
      return;
    }
    _rotation ??= Timer.periodic(const Duration(seconds: 30), (_) {
      final index = widget.notes.indexWhere((note) => note.id == _currentId);
      setState(() => _currentId = widget.notes[(index + 1) % widget.notes.length].id);
    });
  }

  @override
  void dispose() {
    _rotation?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final index = widget.notes.indexWhere((note) => note.id == _currentId);
    return index < 0 ? const SizedBox.shrink() : widget.builder(context, widget.notes[index]);
  }
}

class HomeNote {
  const HomeNote(this.text, {this.start, this.end});

  final String text;
  final DateTime? start;
  final DateTime? end;

  static HomeNote? decode(Object? value) {
    final text = value is String ? value : value is Map ? value['text'] : null;
    if (text is! String || text.runes.length > 480) return null;
    if (value is! Map || (value['start'] == null && value['end'] == null)) {
      return HomeNote(text.trim());
    }
    final start = value['start'];
    final end = value['end'];
    const maxTimestamp = 7258118400000; // 2200-01-01 UTC.
    if (start is! int || end is! int || start < 0 || end > maxTimestamp ||
        start >= end) return null;
    return HomeNote(text.trim(),
      start: DateTime.fromMillisecondsSinceEpoch(start, isUtc: true),
      end: DateTime.fromMillisecondsSinceEpoch(end, isUtc: true),
    );
  }

  Map<String, Object> toJson() => {
    'text': text,
    if (start != null) 'start': start!.millisecondsSinceEpoch,
    if (end != null) 'end': end!.millisecondsSinceEpoch,
  };

  bool expiredAt(DateTime now) => end != null && !now.isBefore(end!);

  bool visibleAt(DateTime now) =>
      (start == null || !now.isBefore(start!)) && !expiredAt(now);

  DateTime? get lastDay {
    final localEnd = end?.toLocal();
    return localEnd == null ? null : DateTime(localEnd.year, localEnd.month, localEnd.day - 1);
  }

  String get validity {
    final first = start?.toLocal();
    final last = lastDay;
    if (first == null || last == null) return '無期限';
    String format(DateTime d) => '${d.year}/${d.month}/${d.day}';
    return DateUtils.isSameDay(first, last) ? format(first) : '${format(first)} ～ ${format(last)}';
  }
}

enum _NotePeriod { unlimited, day, range }

Future<HomeNote?> editHomeNote(BuildContext context, HomeNote? initial) {
  var text = initial?.text ?? '';
  var first = initial?.start?.toLocal();
  var last = initial?.lastDay;
  var period = first == null
      ? _NotePeriod.unlimited
      : DateUtils.isSameDay(first, last) ? _NotePeriod.day : _NotePeriod.range;
  final today = DateUtils.dateOnly(DateTime.now());
  final earliest = DateTime(1970);
  final latest = DateTime(2199, 12, 30);
  DateTime? exclusiveEnd() {
    final through = period == _NotePeriod.range ? last ?? first : first;
    return through == null ? null : DateTime(through.year, through.month, through.day + 1);
  }

  return showDialog<HomeNote>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: const Text('陪伴端首頁留言'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                initialValue: text,
                maxLength: 120,
                minLines: 2,
                maxLines: 4,
                onChanged: (value) => update(() => text = value),
                decoration: const InputDecoration(hintText: '例如：下午三點我會打電話給你。'),
              ),
              DropdownButton<_NotePeriod>(
                value: period,
                items: const [
                  DropdownMenuItem(value: _NotePeriod.unlimited, child: Text('無期限')),
                  DropdownMenuItem(value: _NotePeriod.day, child: Text('指定日期')),
                  DropdownMenuItem(value: _NotePeriod.range, child: Text('日期區間')),
                ],
                onChanged: (value) {
                  if (value != null) update(() => period = value);
                },
              ),
              if (period != _NotePeriod.unlimited)
                OutlinedButton(
                  onPressed: () async {
                    if (period == _NotePeriod.day) {
                      final selected = await showDatePicker(context: context,
                        locale: const Locale('zh', 'TW'),
                        initialDate: first ?? today, firstDate: earliest, lastDate: latest);
                      if (selected != null && context.mounted) {
                        update(() { first = selected; last = selected; });
                      }
                    } else {
                      final start = first;
                      final end = last;
                      final selected = await showDateRangePicker(context: context,
                        locale: const Locale('zh', 'TW'),
                        firstDate: earliest, lastDate: latest,
                        initialDateRange: start != null && end != null
                            ? DateTimeRange(start: start, end: end) : null);
                      if (selected != null && context.mounted) {
                        update(() { first = selected.start; last = selected.end; });
                      }
                    }
                  },
                  child: Text(first == null ? '選擇日期' : HomeNote('',
                    start: first,
                    end: exclusiveEnd(),
                  ).validity),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: text.trim().isEmpty || (period != _NotePeriod.unlimited && first == null)
                ? null : () {
                    final from = period == _NotePeriod.unlimited ? null : first;
                    final until = from == null ? null : exclusiveEnd();
                    Navigator.pop(dialogContext, HomeNote(text.trim(), start: from, end: until));
                  },
            child: const Text('儲存並送出'),
          ),
        ],
      ),
    ),
  );
}

class HomeNoteText extends StatefulWidget {
  const HomeNoteText({super.key, required this.text, this.style, this.maxHeight = 120});

  final String text;
  final TextStyle? style;
  final double maxHeight;

  @override
  State<HomeNoteText> createState() => _HomeNoteTextState();
}

class _HomeNoteTextState extends State<HomeNoteText> {
  final _scroll = ScrollController();
  Timer? _delay;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _delay?.cancel();
    if (_started || !TickerMode.of(context) || MediaQuery.disableAnimationsOf(context)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _scroll.position.maxScrollExtent <= 0 ||
          !TickerMode.of(context)) return;
      _delay = Timer(const Duration(seconds: 2), () {
        if (!_scroll.hasClients || _scroll.position.isScrollingNotifier.value) return;
        final end = _scroll.position.maxScrollExtent;
        if (end <= _scroll.offset) return;
        _started = true;
        unawaited(_scroll.animateTo(
          end,
          duration: Duration(milliseconds: ((end - _scroll.offset) * 32).ceil()),
          curve: Curves.linear,
        ));
      });
    });
  }

  @override
  void dispose() {
    _delay?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = (widget.style ?? Theme.of(context).textTheme.headlineMedium)
        ?.copyWith(fontWeight: FontWeight.bold);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: SingleChildScrollView(
        controller: _scroll,
        primary: false,
        child: Text(widget.text, textAlign: TextAlign.center, style: style),
      ),
    );
  }
}
