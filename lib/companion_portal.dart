import 'dart:ui' show FontFeature;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'seasonal_home.dart';
import 'sliding_puzzle.dart';
import 'voice_orb.dart';

typedef PortalApp = ({String packageName, String label, Uint8List? icon});

const chatGptVoiceShortcut = 'builtin:chatgpt-voice';
const voiceQuestionShortcut = 'builtin:yorisoi-voice-question';
const voiceHelpShortcut = 'builtin:yorisoi-voice-help';

class PortalAppIcon extends StatelessWidget {
  const PortalAppIcon(this.bytes, {super.key});

  final Uint8List? bytes;

  @override
  Widget build(BuildContext context) => bytes == null
      ? const Icon(Icons.apps, size: 32)
      : Image.memory(
          bytes!,
          width: 32,
          height: 32,
          excludeFromSemantics: true,
          errorBuilder: (context, error, stackTrace) => const Icon(Icons.apps, size: 32),
        );
}

class CompanionPortal extends StatelessWidget {
  const CompanionPortal({
    super.key,
    required this.online,
    required this.paired,
    required this.apps,
    required this.onLaunch,
    this.incoming,
    this.incomingAssist = false,
    this.onAdminUnlock,
    this.information,
    this.onReorder,
  });

  static const channel = MethodChannel('yorisoi/portal');
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<List<PortalApp>> installedApps() async {
    final apps = await channel.invokeListMethod<Map<Object?, Object?>>('apps');
    return [
      for (final app in apps ?? const <Map<Object?, Object?>>[])
        (
          packageName: app['packageName'] as String,
          label: app['label'] as String,
          icon: app['icon'] as Uint8List?,
        ),
    ];
  }

  final bool online;
  final bool paired;
  final List<PortalApp> apps;
  final ValueChanged<PortalApp> onLaunch;
  final void Function(String source, String target)? onReorder;
  final ({String name, int seconds, VoidCallback onDecline})? incoming;
  final Widget Function(Widget? status)? information;
  final bool incomingAssist;
  final VoidCallback? onAdminUnlock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final call = incoming;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          margin: EdgeInsets.zero,
          color: theme.colorScheme.primaryContainer,
          clipBehavior: Clip.antiAlias,
          child: SeasonalHome(
            animate: call == null,
            child: Builder(builder: (context) {
              final cardTheme = Theme.of(context);
              // The connection shows in the title (「我在（未連線）」); the middle
              // reports only first pairing, and the board leaves no gap otherwise.
              final statusContent = online && !paired
                  ? Column(
                      children: [
                        Text(
                          '等待首次配對',
                          textAlign: TextAlign.center,
                          style: cardTheme.textTheme.headlineMedium,
                        ),
                        const SizedBox(height: 4),
                        const Text('請家人在設定完成首次配對。', textAlign: TextAlign.center),
                      ],
                    )
                  : null;
              return Padding(
                padding: const EdgeInsets.all(24),
                child: Semantics(
                  liveRegion: true,
                  child: call == null
                      // The hidden long press that opens settings in care mode.
                      ? GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onLongPress: onAdminUnlock,
                          child: information?.call(statusContent) ??
                              statusContent ??
                              const SizedBox(height: 72, width: double.infinity),
                        )
                      : Column(
                          children: [
                            const Icon(Icons.phone_in_talk_rounded, size: 36),
                            const SizedBox(height: 8),
                            Text(
                              call.name,
                              textAlign: TextAlign.center,
                              style: cardTheme.textTheme.displaySmall?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${call.seconds} 秒後${incomingAssist ? '自動接入遠端協助' : '自動接聽'}',
                              textAlign: TextAlign.center,
                              style: cardTheme.textTheme.headlineSmall?.copyWith(
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton(
                              onPressed: call.onDecline,
                              child: Text(incomingAssist ? '拒絕協助' : '拒絕來電'),
                            ),
                          ],
                        ),
                ),
              );
            }),
          ),
        ),
        if (apps.isNotEmpty) ...[
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = (constraints.maxWidth / 240).floor().clamp(1, 4);
              const gap = 12.0;
              final width = (constraints.maxWidth - (columns - 1) * gap) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final app in apps)
                    SizedBox(
                      key: ValueKey(app.packageName),
                      width: width,
                      child: _shortcut(
                        context,
                        app,
                        width: width,
                        enabled: call == null,
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ],
    );
  }

  Widget _shortcut(
    BuildContext context,
    PortalApp app, {
    required double width,
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final button = FilledButton.tonalIcon(
      onPressed: enabled ? () => onLaunch(app) : null,
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 84),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        textStyle: theme.textTheme.titleLarge,
      ),
      icon: switch (app.packageName) {
        voiceQuestionShortcut || voiceHelpShortcut => Opacity(
          opacity: enabled ? 1 : .4,
          child: VoiceOrb(warm: app.packageName == voiceHelpShortcut),
        ),
        photoPuzzleShortcut => const PhotoPuzzleIcon(),
        chatGptVoiceShortcut => const Icon(Icons.graphic_eq_rounded, size: 32),
        _ => PortalAppIcon(app.icon),
      },
      label: Text(app.label, textAlign: TextAlign.center),
    );
    final reorder = onReorder;
    if (!enabled || reorder == null || apps.length < 2) return button;
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) => details.data != app.packageName &&
          apps.any((candidate) => candidate.packageName == details.data),
      onAcceptWithDetails: (details) => reorder(details.data, app.packageName),
      builder: (context, candidates, _) => DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(48),
          border: candidates.isEmpty ? null : Border.all(color: theme.colorScheme.primary, width: 3),
        ),
        position: DecorationPosition.foreground,
        child: LongPressDraggable<String>(
          data: app.packageName,
          maxSimultaneousDrags: 1,
          feedback: Material(
            type: MaterialType.transparency,
            child: SizedBox(width: width, child: button),
          ),
          childWhenDragging: Opacity(opacity: .25, child: button),
          child: button,
        ),
      ),
    );
  }
}

class PortalAppPicker extends StatefulWidget {
  const PortalAppPicker({super.key, required this.apps, required this.selected});

  final List<PortalApp> apps;
  final List<String> selected;

  @override
  State<PortalAppPicker> createState() => _PortalAppPickerState();
}

class _PortalAppPickerState extends State<PortalAppPicker> {
  late final _selection = widget.selected.toSet();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('選擇首頁捷徑'),
      content: SizedBox(
        width: 420,
        child: widget.apps.isEmpty
            ? const Text('這台裝置目前沒有可加入的 App。')
            : ListView.builder(
                shrinkWrap: true,
                itemCount: widget.apps.length,
                itemBuilder: (context, index) {
                  final app = widget.apps[index];
                  return CheckboxListTile(
                    secondary: app.packageName == chatGptVoiceShortcut
                        ? const Icon(Icons.graphic_eq_rounded, size: 32)
                        : PortalAppIcon(app.icon),
                    title: Text(app.label),
                    subtitle: app.packageName.startsWith('brave-pwa:') ? const Text('Brave 主畫面應用') : null,
                    value: _selection.contains(app.packageName),
                    onChanged: (value) => setState(() {
                      if (value == true) {
                        _selection.add(app.packageName);
                      } else {
                        _selection.remove(app.packageName);
                      }
                    }),
                  );
                },
              ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(context, _selection.toList()),
          child: const Text('儲存'),
        ),
      ],
    );
  }
}
