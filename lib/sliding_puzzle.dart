import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

// Keep the saved shortcut ID when upgrading installations that used the sliding puzzle.
const photoPuzzleShortcut = 'builtin:sliding-puzzle';

enum PuzzleSize {
  small(2, 2), medium(3, 3), large(4, 4);

  const PuzzleSize(this.columns, this.rows);
  final int columns;
  final int rows;
  int get count => columns * rows;
  String get label => switch (this) {
    small => '初級 2×2',
    medium => '中級 3×3',
    large => '高級 4×4',
  };
}

class PuzzleBoard {
  PuzzleBoard(this.size) : _tiles = List.generate(size.count, (index) => index);

  final PuzzleSize size;
  final List<int> _tiles;
  int tileAt(int index) => _tiles[index];
  bool get solved => _tiles.indexed.every((entry) => entry.$1 == entry.$2);

  void shuffle(math.Random random) {
    _tiles.shuffle(random);
    if (solved) swap(0, size.count - 1);
  }

  bool swap(int from, int to) {
    if (from == to || from < 0 || from >= size.count || to < 0 || to >= size.count) {
      return false;
    }
    final tile = _tiles[from];
    _tiles[from] = _tiles[to];
    _tiles[to] = tile;
    return true;
  }
}

class PhotoPuzzleIcon extends StatelessWidget {
  const PhotoPuzzleIcon({super.key, this.size = 32});

  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox.square(
      dimension: size,
      child: Column(
        children: [
          for (var row = 0; row < 3; row++)
            Expanded(
              child: Row(
                children: [
                  for (var column = 0; column < 3; column++)
                    Expanded(
                      child: Container(
                        margin: const EdgeInsets.all(1),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(2),
                          color: switch ((row, column)) {
                            (2, 2) => const Color(0xffe4572e),
                            (2, 1) => colors.primary,
                            _ => colors.onSecondaryContainer,
                          },
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

enum _Phase { choose, loading, preview, cutting, shuffling, playing, merging, won, unavailable }

class PhotoPuzzle extends StatefulWidget {
  const PhotoPuzzle({super.key, required this.photos, required this.onExit});

  final List<String> photos;
  final VoidCallback onExit;

  @override
  State<PhotoPuzzle> createState() => _PhotoPuzzleState();
}

class _PhotoPuzzleState extends State<PhotoPuzzle> with SingleTickerProviderStateMixin {
  final _random = math.Random();
  late final AnimationController _animation = AnimationController(vsync: this);
  PuzzleSize _size = PuzzleSize.small;
  _Phase _phase = _Phase.choose;
  PuzzleBoard? _board;
  ui.Image? _photo;
  String? _lastPhoto;
  ({int from, int to, Offset offset})? _moving;
  ({int from, Offset start, Offset current})? _drag;
  int? _selected;
  int _round = 0;

  String get _hint => switch (_phase) {
    _Phase.choose => widget.photos.isEmpty ? '請先在陪伴端設定匯入幻燈片照片。' : '',
    _Phase.loading => '正在載入照片…',
    _Phase.preview => '先看看完整照片',
    _Phase.cutting => '正在切割照片…',
    _Phase.shuffling => '正在打亂拼圖…',
    _Phase.playing => _selected == null ? '拖曳任意拼塊到想放的位置。' : '點一下要交換的位置。',
    _Phase.merging || _Phase.won => '恭喜，拼圖完成！',
    _Phase.unavailable => widget.photos.isEmpty
        ? '請先在陪伴端設定匯入幻燈片照片。'
        : '照片暫時無法讀取，請換一張或重新匯入。',
  };

  @override
  void dispose() {
    _round++;
    _animation.dispose();
    _photo?.dispose();
    super.dispose();
  }

  Future<({ui.Image image, String path})?> _loadPhoto() async {
    final paths = widget.photos.toSet().toList()..shuffle(_random);
    if (paths.length > 1 && paths.first == _lastPhoto) paths.add(paths.removeAt(0));
    for (final path in paths) {
      try {
        final codec = await ui.instantiateImageCodec(await File(path).readAsBytes());
        try {
          return (image: (await codec.getNextFrame()).image, path: path);
        } finally {
          codec.dispose();
        }
      } on Exception {
        // Try another imported slideshow photo if a file is missing or invalid.
      }
    }
    return null;
  }

  bool _current(int round) => mounted && round == _round;

  Future<void> _animate(_Phase phase, Duration duration) async {
    _animation.duration = duration;
    _animation.value = 0;
    setState(() => _phase = phase);
    await _animation.forward().orCancel;
  }

  Future<void> _start(PuzzleSize size) async {
    final round = ++_round;
    _animation.stop();
    setState(() {
      _size = size;
      _phase = _Phase.loading;
      _moving = null;
      _drag = null;
      _selected = null;
      _board = null;
    });
    final photo = await _loadPhoto();
    if (!_current(round)) {
      photo?.image.dispose();
      return;
    }
    if (photo == null) {
      setState(() => _phase = _Phase.unavailable);
      return;
    }
    final previous = _photo;
    setState(() {
      _photo = photo.image;
      _lastPhoto = photo.path;
      _board = PuzzleBoard(size);
      _phase = _Phase.preview;
    });
    if (previous != null) WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    try {
      await Future<void>.delayed(const Duration(seconds: 3));
      if (!_current(round)) return;
      await _animate(_Phase.cutting, const Duration(milliseconds: 610));
      if (!_current(round)) return;
      _board!.shuffle(_random);
      await _animate(_Phase.shuffling, const Duration(milliseconds: 650));
      if (!_current(round)) return;
      setState(() => _phase = _Phase.playing);
    } on TickerCanceled {
      // A new difficulty or leaving the game cancels the round animation.
    }
  }

  bool get _canMove => _phase == _Phase.playing && _moving == null;

  void _tapTile(int? index) {
    if (!_canMove || index == null || _drag != null) return;
    final selected = _selected;
    if (selected == null || selected == index) {
      setState(() => _selected = selected == index ? null : index);
    } else {
      unawaited(_move(selected, index));
    }
  }

  Future<void> _move(int from, int to, {Offset offset = Offset.zero}) async {
    if (!_canMove || !_board!.swap(from, to)) return;
    final round = _round;
    _selected = null;
    _moving = (from: from, to: to, offset: offset);
    try {
      await _animate(_Phase.playing, const Duration(milliseconds: 175));
      if (!_current(round)) return;
      _moving = null;
      if (!_board!.solved) {
        setState(() {});
        return;
      }
      await _animate(_Phase.merging, const Duration(milliseconds: 680));
      if (!_current(round)) return;
      await _animate(_Phase.won, const Duration(milliseconds: 1300));
      if (!_current(round)) return;
      final again = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('恭喜，拼圖完成！'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('退出')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('再來一局')),
          ],
        ),
      );
      if (!_current(round)) return;
      if (again == true) {
        unawaited(_start(_size));
      } else if (again == false) {
        widget.onExit();
      }
    } on TickerCanceled {
      // The player switched difficulty or left the game.
    }
  }

  Future<void> _previewPhoto(ui.Image photo) async {
    final preview = photo.clone();
    try {
      final route = DialogRoute<void>(
        context: context,
        builder: (context) => LayoutBuilder(builder: (context, bounds) {
          final aspect = preview.width / preview.height;
          final width = math.min(bounds.maxWidth - 32, (bounds.maxHeight - 72) * aspect);
          return Center(
            child: SizedBox(
              width: width,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Material(
                    shape: const CircleBorder(),
                    child: IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                      tooltip: '關閉照片預覽',
                      iconSize: 30,
                    ),
                  ),
                  const SizedBox(height: 8),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: RawImage(image: preview, width: width, height: width / aspect),
                  ),
                ],
              ),
            ),
          );
        }),
      );
      await Navigator.of(context, rootNavigator: true).push(route);
      await route.completed;
    } finally {
      preview.dispose();
    }
  }

  Widget _difficulty(TextStyle? style) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text('難度', style: style?.copyWith(fontWeight: FontWeight.w600)),
      const SizedBox(width: 8),
      DropdownButton<PuzzleSize>(
        value: _size,
        style: style,
        iconSize: 22,
        items: [
          for (final size in PuzzleSize.values)
            DropdownMenuItem(value: size, child: Text(size.label)),
        ],
        onChanged: (value) {
          if (value == null || value == _size) return;
          if (_phase == _Phase.choose || _phase == _Phase.unavailable) {
            setState(() => _size = value);
          } else {
            unawaited(_start(value));
          }
        },
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final photo = _board == null ? null : _photo;
    final style = Theme.of(context).textTheme.headlineSmall;
    final choosing = _phase == _Phase.choose || _phase == _Phase.unavailable;
    final difficulty = _difficulty(Theme.of(context).textTheme.titleMedium);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: LayoutBuilder(builder: (context, bounds) {
        if (choosing) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              difficulty,
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const PhotoPuzzleIcon(size: 88),
                        const SizedBox(height: 24),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            textStyle: style,
                            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                          ),
                          onPressed: widget.photos.isEmpty ? null : () => _start(_size),
                          child: const Text('開始遊戲'),
                        ),
                        if (_hint.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(_hint, textAlign: TextAlign.center),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        }
        final wide = bounds.maxWidth >= 620;
        final previewWidth = math.min(200.0, bounds.maxWidth * .25);
        final previewHeight = math.min(wide ? 144.0 : 64.0, bounds.maxHeight * .24);
        final thumbnail = photo == null ? null : SizedBox(
          width: previewWidth,
          height: previewHeight,
          child: TextButton(
            onPressed: () => _previewPhoto(photo),
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            child: Semantics(
              label: '開啟完整照片預覽',
              image: true,
              child: RawImage(image: photo, fit: BoxFit.contain),
            ),
          ),
        );
        return Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                difficulty,
                if (!wide && thumbnail != null) thumbnail,
              ],
            ),
            Text(_hint, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Expanded(
              child: photo == null
                  ? const Center(child: CircularProgressIndicator())
                  : Stack(
                      fit: StackFit.expand,
                      children: [
                        Padding(
                          padding: wide ? EdgeInsetsDirectional.only(end: previewWidth + 8) : EdgeInsets.zero,
                          child: LayoutBuilder(builder: (context, bounds) {
                            final ratio = (photo.width / photo.height).clamp(0.65, 1.8).toDouble();
                            final width = math.min(bounds.maxWidth, bounds.maxHeight * ratio);
                            return Center(
                              child: SizedBox(
                                width: width,
                                height: width / ratio,
                                child: _buildBoard(photo),
                              ),
                            );
                          }),
                        ),
                        if (wide && thumbnail != null)
                          PositionedDirectional(end: 0, top: 0, child: thumbnail),
                      ],
                    ),
            ),
          ],
        );
      }),
    );
  }

  Widget _buildBoard(ui.Image photo) {
    final board = _board!;
    final background = Theme.of(context).colorScheme.surfaceContainerHighest;
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, _) => LayoutBuilder(
        builder: (context, bounds) {
          final size = Size(bounds.maxWidth, bounds.maxHeight);
          int? tileAt(Offset offset) {
            if (size.isEmpty || !(Offset.zero & size).contains(offset)) return null;
            final column = (offset.dx / size.width * board.size.columns).floor();
            final row = (offset.dy / size.height * board.size.rows).floor();
            return row * board.size.columns + column;
          }

          final drag = _drag;
          final target = drag == null ? _selected : tileAt(drag.current);
          final color = Theme.of(context).colorScheme.primary;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            dragStartBehavior: DragStartBehavior.down,
            onTapUp: _canMove ? (details) => _tapTile(tileAt(details.localPosition)) : null,
            onPanStart: _canMove ? (details) {
              final index = tileAt(details.localPosition);
              if (index == null) return;
              setState(() {
                _selected = null;
                _drag = (from: index, start: details.localPosition, current: details.localPosition);
              });
            } : null,
            onPanUpdate: _canMove ? (details) {
              final active = _drag;
              if (active == null) return;
              setState(() => _drag = (from: active.from, start: active.start, current: details.localPosition));
            } : null,
            onPanEnd: _canMove ? (_) {
              final active = _drag;
              if (active == null) return;
              setState(() => _drag = null);
              final destination = tileAt(active.current);
              if (destination != null) {
                unawaited(_move(active.from, destination, offset: active.current - active.start));
              }
            } : null,
            onPanCancel: _canMove ? () => setState(() => _drag = null) : null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CustomPaint(painter: _PuzzlePainter(
                  photo, board, _phase, _animation.value, _moving, drag, target, background, color,
                )),
                if (_canMove)
                  for (var index = 0; index < board.size.count; index++)
                    Positioned.fromRect(
                      rect: _cell(size, board.size, index),
                      child: Semantics(
                        button: true,
                        selected: _selected == index,
                        label: '第 ${board.tileAt(index) + 1} 塊拼圖',
                        onTap: () => _tapTile(index),
                        child: const SizedBox.expand(),
                      ),
                    ),
                if (_phase == _Phase.won)
                  IgnorePointer(child: CustomPaint(painter: _ConfettiPainter(_animation.value))),
              ],
            ),
          );
        },
      ),
    );
  }
}

Rect _cell(Size size, PuzzleSize puzzle, int index) {
  final width = size.width / puzzle.columns;
  final height = size.height / puzzle.rows;
  return Rect.fromLTWH((index % puzzle.columns) * width, (index ~/ puzzle.columns) * height, width, height);
}

class _PuzzlePainter extends CustomPainter {
  const _PuzzlePainter(
    this.photo, this.board, this.phase, this.progress, this.moving, this.drag,
    this.target, this.background, this.highlight,
  );

  final ui.Image photo;
  final PuzzleBoard board;
  final _Phase phase;
  final double progress;
  final ({int from, int to, Offset offset})? moving;
  final ({int from, Offset start, Offset current})? drag;
  final int? target;
  final Color background;
  final Color highlight;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = background);
    if (size.isEmpty) return;

    canvas.clipRect(bounds);
    // Use the same crop for all pieces so even a panoramic photo fills each tile.
    final photoSize = Size(photo.width.toDouble(), photo.height.toDouble());
    final fitted = applyBoxFit(BoxFit.cover, photoSize, size);
    final imageSource = Alignment.center.inscribe(fitted.source, Offset.zero & photoSize);
    final imageBounds = Alignment.center.inscribe(fitted.destination, bounds);
    final animation = Curves.easeInOut.transform(progress);
    final gap = switch (phase) {
      _Phase.preview || _Phase.won => 0.0,
      _Phase.cutting => 2.5 * animation,
      _Phase.merging => 2.5 * (1 - animation),
      _ => 2.5,
    };

    void drawTile(int tile, Rect cell) {
      final source = _cell(size, board.size, tile);
      final offset = cell.topLeft - source.topLeft;
      canvas.save();
      canvas.clipRect(cell.deflate(math.min(gap, cell.shortestSide / 4)));
      canvas.drawImageRect(photo, imageSource, imageBounds.shift(offset),
        Paint()..filterQuality = FilterQuality.low);
      canvas.restore();
    }

    final movement = moving;
    final dragging = drag;
    for (var position = 0; position < board.size.count; position++) {
      if (position == movement?.from || position == movement?.to || position == dragging?.from) continue;
      final tile = board.tileAt(position);
      final cell = _cell(size, board.size, position);
      drawTile(tile, phase == _Phase.shuffling
          ? Rect.lerp(_cell(size, board.size, tile), cell, animation)!
          : cell);
    }
    if (target case final index?) {
      final cell = _cell(size, board.size, index);
      canvas.drawRect(cell.deflate(math.min(2, cell.shortestSide / 4)), Paint()
        ..color = highlight
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4);
    }
    if (dragging != null) {
      final start = _cell(size, board.size, dragging.from);
      drawTile(board.tileAt(dragging.from), start.shift(dragging.current - dragging.start));
    }
    if (movement != null) {
      final from = _cell(size, board.size, movement.from);
      final to = _cell(size, board.size, movement.to);
      drawTile(board.tileAt(movement.from), Rect.lerp(to, from, animation)!);
      drawTile(board.tileAt(movement.to), Rect.lerp(from.shift(movement.offset), to, animation)!);
    }
  }

  @override
  bool shouldRepaint(covariant _PuzzlePainter oldDelegate) => true;
}

class _ConfettiPainter extends CustomPainter {
  const _ConfettiPainter(this.progress);
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final random = math.Random(707);
    const colors = [Color(0xffe4572e), Color(0xffffc647), Color(0xff51bfb0), Color(0xff9b73df)];
    for (var i = 0; i < 72; i++) {
      final x = size.width * (0.5 + (random.nextDouble() - 0.5) * (0.2 + progress));
      final speed = 0.6 + random.nextDouble();
      final y = size.height * (-0.08 + speed * progress * progress);
      final tilt = random.nextDouble() * math.pi * 4;
      final paint = Paint()..color = colors[i % colors.length].withValues(alpha: 1 - progress * 0.6);
      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(tilt * progress);
      canvas.drawRect(const Rect.fromLTWH(-3, -5, 6, 10), paint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _ConfettiPainter oldDelegate) => progress != oldDelegate.progress;
}
