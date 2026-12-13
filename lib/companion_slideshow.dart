import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'home_note.dart';

enum SlideshowEffect {
  fade('淡入淡出'),
  slide('滑入'),
  zoom('縮放'),
  cut('直接切換');

  const SlideshowEffect(this.label);
  final String label;
}

class SlideshowSettings {
  const SlideshowSettings({
    this.enabled = false,
    this.start = 9 * 60,
    this.end = 22 * 60,
    this.seconds = 10,
    this.effect = SlideshowEffect.fade,
  });

  factory SlideshowSettings.fromMap(Map<Object?, Object?> value) => SlideshowSettings(
    enabled: value['enabled'] == true,
    start: value['start'] as int,
    end: value['end'] as int,
    seconds: value['seconds'] as int,
    effect: SlideshowEffect.values.byName(value['effect'] as String),
  );

  final bool enabled;
  final int start;
  final int end;
  final int seconds;
  final SlideshowEffect effect;

  Map<String, Object> toMap() => {
    'enabled': enabled,
    'start': start,
    'end': end,
    'seconds': seconds,
    'effect': effect.name,
  };

  SlideshowSettings copyWith({
    bool? enabled,
    int? start,
    int? end,
    int? seconds,
    SlideshowEffect? effect,
  }) => SlideshowSettings(
    enabled: enabled ?? this.enabled,
    start: start ?? this.start,
    end: end ?? this.end,
    seconds: seconds ?? this.seconds,
    effect: effect ?? this.effect,
  );

  bool includes(DateTime time) {
    final minute = time.hour * 60 + time.minute;
    if (start == end) return true;
    if (start < end) return start <= minute && minute < end;
    return minute >= start || minute < end;
  }
}

class SlideshowSettingsPanel extends StatelessWidget {
  const SlideshowSettingsPanel({
    super.key,
    required this.settings,
    required this.photoCount,
    required this.docked,
    required this.canAutoWake,
    required this.exactAlarmAllowed,
    required this.onAlarmSettings,
    this.onHomeSettings,
    required this.busy,
    required this.onChanged,
    required this.onPick,
    required this.onClear,
  });

  final SlideshowSettings settings;
  final int photoCount;
  final bool docked;
  final bool canAutoWake;
  final bool exactAlarmAllowed;
  final VoidCallback onAlarmSettings;
  final VoidCallback? onHomeSettings;
  final bool busy;
  final ValueChanged<SlideshowSettings> onChanged;
  final VoidCallback onPick;
  final VoidCallback onClear;

  TimeOfDay _time(int minute) => TimeOfDay(hour: minute ~/ 60, minute: minute % 60);

  Future<void> _pickTime(BuildContext context, {required bool start}) async {
    final selected = await showTimePicker(
      context: context,
      initialTime: _time(start ? settings.start : settings.end),
    );
    if (selected == null || !context.mounted) return;
    final minute = selected.hour * 60 + selected.minute;
    onChanged(start ? settings.copyWith(start: minute) : settings.copyWith(end: minute));
  }

  Future<void> _pickSeconds(BuildContext context) async {
    final form = GlobalKey<FormState>();
    int seconds = settings.seconds;
    final selected = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('每張照片播放秒數'),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: '${settings.seconds}',
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '秒數（3–120）'),
            validator: (input) {
              final number = int.tryParse(input?.trim() ?? '');
              if (number == null || number < 3 || number > 120) return '請輸入 3 到 120 秒';
              seconds = number;
              return null;
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (form.currentState?.validate() == true) Navigator.pop(context, seconds);
            },
            child: const Text('儲存'),
          ),
        ],
      ),
    );
    if (selected != null && context.mounted) onChanged(settings.copyWith(seconds: selected));
  }

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: const Text('Google 相簿幻燈片'),
      subtitle: Text(docked ? '已偵測到底座，已選 $photoCount 張' : '未偵測到底座，已選 $photoCount 張'),
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('啟用幻燈片'),
          subtitle: const Text('接上底座並進入設定時段後，陪伴首頁閒置 5 分鐘開始播放。離座或時段結束即停止。'),
          value: settings.enabled,
          onChanged: busy ? null : (enabled) => onChanged(settings.copyWith(enabled: enabled)),
        ),
        if (settings.enabled && !canAutoWake)
          const Text('熄屏自動喚醒需將「我在」設為 Android 主畫面，並使用無密碼鎖屏。'),
        if (settings.enabled && !canAutoWake && onHomeSettings != null)
          TextButton(
            onPressed: busy ? null : onHomeSettings,
            child: const Text('設為 Android 預設主畫面'),
          ),
        if (settings.enabled && !exactAlarmAllowed)
          OutlinedButton(
            onPressed: busy ? null : onAlarmSettings,
            child: const Text('允許準時喚醒'),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('開始時間'),
          trailing: Text(_time(settings.start).format(context)),
          onTap: busy ? null : () => _pickTime(context, start: true),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('結束時間'),
          subtitle: settings.start == settings.end ? const Text('開始與結束相同時全天啟用') : null,
          trailing: Text(_time(settings.end).format(context)),
          onTap: busy ? null : () => _pickTime(context, start: false),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('切換效果'),
          trailing: DropdownButton<SlideshowEffect>(
            value: settings.effect,
            onChanged: busy ? null : (effect) {
              if (effect != null) onChanged(settings.copyWith(effect: effect));
            },
            items: [
              for (final effect in SlideshowEffect.values)
                DropdownMenuItem(value: effect, child: Text(effect.label)),
            ],
          ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('每張照片播放時間'),
          trailing: Text('${settings.seconds} 秒'),
          onTap: busy ? null : () => _pickSeconds(context),
        ),
        const Text('從 Android 的照片選擇器勾選照片。若有設定 Google 相簿為雲端來源，也可選取其中的照片。重新選取會更換播放清單。'),
        Wrap(
          spacing: 12,
          children: [
            OutlinedButton.icon(
              onPressed: busy ? null : onPick,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(photoCount == 0 ? '選取照片' : '更換照片'),
            ),
            if (photoCount > 0)
              TextButton(onPressed: busy ? null : onClear, child: const Text('清除播放清單')),
          ],
        ),
      ],
    );
  }
}

class CompanionSlideshow extends StatefulWidget {
  const CompanionSlideshow({
    super.key,
    required this.eligible,
    required this.settings,
    required this.photos,
    this.notes = const [],
    required this.docked,
    required this.isReady,
    required this.onInteraction,
    required this.onPlaying,
    required this.child,
  });

  final bool eligible;
  final SlideshowSettings settings;
  final List<String> photos;
  final List<DisplayHomeNote> notes;
  final bool docked;
  final Future<bool> Function() isReady;
  final VoidCallback onInteraction;
  final ValueChanged<bool> onPlaying;
  final Widget child;

  @override
  State<CompanionSlideshow> createState() => _CompanionSlideshowState();
}

class _CompanionSlideshowState extends State<CompanionSlideshow> with WidgetsBindingObserver {
  final _photoTime = Stopwatch();
  final _remaining = <String>[];
  Timer? _timer;
  String? _photo;
  bool _checking = false;
  bool _screenOn = false;
  int _playbackGeneration = 0;
  bool get _canPlay => widget.eligible && widget.docked && widget.settings.enabled && widget.photos.isNotEmpty
      && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sync();
  }

  @override
  void didUpdateWidget(CompanionSlideshow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.photos != widget.photos) {
      _remaining.clear();
      _stop();
    }
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync();

  void _sync() {
    if (_canPlay) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_tick()));
    } else {
      _timer?.cancel();
      _timer = null;
      _stop();
    }
  }

  void _keepScreenOn(bool enabled) {
    if (_screenOn == enabled) return;
    _screenOn = enabled;
    widget.onPlaying(enabled);
    unawaited(WakelockPlus.toggle(enable: enabled).catchError((Object _) {}));
  }

  void _stop() {
    _playbackGeneration++;
    _keepScreenOn(false);
    if (_photo != null) setState(() => _photo = null);
  }

  void _resetIdle() {
    _stop();
    widget.onInteraction();
  }

  Future<void> _tick() async {
    if (_checking || !_canPlay) return;
    if (!widget.settings.includes(DateTime.now())) {
      _stop();
      return;
    }
    final generation = _playbackGeneration;
    _checking = true;
    var ready = false;
    try {
      ready = await widget.isReady();
    } catch (_) {
      // Retry the Android status check on the next tick.
    } finally {
      _checking = false;
    }
    if (!mounted || !_canPlay || generation != _playbackGeneration) return;
    if (!ready || !widget.settings.includes(DateTime.now())) {
      _stop();
      return;
    }
    _keepScreenOn(true);
    if (_photo != null && _photoTime.elapsed < Duration(seconds: widget.settings.seconds)) return;
    if (_remaining.isEmpty) {
      _remaining.addAll(widget.photos);
      _remaining.shuffle();
      if (_remaining.length > 1 && _remaining.last == _photo) {
        _remaining.insert(0, _remaining.removeLast());
      }
    }
    final next = _remaining.removeLast();
    _photoTime..reset()..start();
    if (next != _photo) setState(() => _photo = next);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _keepScreenOn(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final photo = _canPlay ? _photo : null;
    return PopScope(
      canPop: photo == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && photo != null) _resetIdle();
      },
      child: Listener(
        onPointerDown: (_) => _resetIdle(),
        onPointerSignal: (_) => _resetIdle(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ExcludeSemantics(
              excluding: photo != null,
              child: IgnorePointer(
                ignoring: photo != null,
                child: TickerMode(enabled: photo == null, child: widget.child),
              ),
            ),
            if (photo != null)
              Semantics(
                label: '返回陪伴首頁',
                button: true,
                onTap: _resetIdle,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _resetIdle,
                  child: ColoredBox(
                    color: Colors.black,
                    child: AnimatedSwitcher(
                      duration: widget.settings.effect == SlideshowEffect.cut
                          ? Duration.zero : const Duration(milliseconds: 400),
                      layoutBuilder: (current, previous) => Stack(
                        fit: StackFit.expand,
                        children: [...previous, if (current != null) current],
                      ),
                      transitionBuilder: (child, animation) => switch (widget.settings.effect) {
                        SlideshowEffect.slide => ClipRect(
                          child: SlideTransition(
                            position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(animation),
                            child: child,
                          ),
                        ),
                        SlideshowEffect.zoom => ScaleTransition(
                          scale: Tween(begin: 0.9, end: 1.0).animate(animation),
                          child: FadeTransition(opacity: animation, child: child),
                        ),
                        SlideshowEffect.cut => child,
                        SlideshowEffect.fade => FadeTransition(opacity: animation, child: child),
                      },
                      child: Image.file(
                        File(photo),
                        key: ValueKey(photo),
                        fit: BoxFit.contain,
                        excludeFromSemantics: true,
                        errorBuilder: (context, error, stackTrace) => const Center(
                          child: Icon(Icons.broken_image_outlined, color: Colors.white),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (photo != null && widget.notes.isNotEmpty)
              Positioned.fill(
                child: IgnorePointer(
                  child: SafeArea(
                    minimum: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                    child: LayoutBuilder(builder: (context, bounds) {
                      final textTheme = Theme.of(context).textTheme;
                      final homeStyle = textTheme.headlineMedium;
                      final senderStyle = textTheme.titleLarge;
                      return Align(
                        alignment: Alignment.bottomCenter,
                        child: RotatingHomeNotes(
                          notes: widget.notes,
                          builder: (context, note) => DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: .68),
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                              child: ConstrainedBox(
                                constraints: BoxConstraints(maxHeight: bounds.maxHeight * .42),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      note.name,
                                      textAlign: TextAlign.center,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: (senderStyle ?? const TextStyle()).copyWith(
                                        fontSize: (senderStyle?.fontSize ?? 22) * 2,
                                        color: Colors.white,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Flexible(
                                      child: HomeNoteText(
                                        key: ValueKey((note.id, note.text)),
                                        text: note.text,
                                        maxHeight: bounds.maxHeight * .34,
                                        style: (homeStyle ?? const TextStyle()).copyWith(
                                          fontSize: (homeStyle?.fontSize ?? 28) * 2,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
