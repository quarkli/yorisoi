import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

const slidingPuzzleShortcut = 'builtin:sliding-puzzle';

enum PuzzleSize {
  small(3, 3), medium(4, 4), large(4, 5);

  const PuzzleSize(this.columns, this.rows);
  final int columns;
  final int rows;
  int get count => columns * rows;
  String get label => switch (this) {
    small => '簡單',
    medium => '中等',
    large => '困難',
  };
}

class SlidingBoard {
  SlidingBoard(this.size) : _tiles = List.generate(size.count, (index) => index);

  final PuzzleSize size;
  final List<int> _tiles;
  int get blankTile => size.count - 1;
  int get blank => _tiles.indexOf(blankTile);
  int tileAt(int index) => _tiles[index];
  bool get solved => _tiles.indexed.every((entry) => entry.$1 == entry.$2);

  bool canSlide(int position) {
    if (position < 0 || position >= size.count) return false;
    final destination = blank;
    final horizontal = position ~/ size.columns == destination ~/ size.columns &&
        (position - destination).abs() == 1;
    final vertical = (position - destination).abs() == size.columns;
    return horizontal || vertical;
  }

  bool slide(int position) {
    if (!canSlide(position)) return false;
    final destination = blank;
    _tiles[destination] = _tiles[position];
    _tiles[position] = blankTile;
    return true;
  }

  static List<int> shuffleMoves(PuzzleSize size, math.Random random) {
    final board = SlidingBoard(size);
    final moves = <int>[];
    var previous = -1;
    final steps = size.count * 5;
    for (var i = 0; i < steps || board.solved; i++) {
      final choices = [
        for (var cell = 0; cell < size.count; cell++)
          if (cell != previous && board.canSlide(cell)) cell,
      ];
      final next = choices[random.nextInt(choices.length)];
      previous = board.blank;
      board.slide(next);
      moves.add(next);
    }
    return moves;
  }
}

class SlidingPuzzleIcon extends StatelessWidget {
  const SlidingPuzzleIcon({super.key, this.size = 32});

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
                            (2, 2) => Colors.transparent,
                            (2, 1) => const Color(0xffe4572e),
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

enum _Phase { choose, loading, preview, cutting, removing, shuffling, playing, restoring, merging, won, unavailable }

class SlidingPuzzle extends StatefulWidget {
  const SlidingPuzzle({super.key, required this.photos, required this.onExit});

  final List<String> photos;
  final VoidCallback onExit;

  @override
  State<SlidingPuzzle> createState() => _SlidingPuzzleState();
}

class _SlidingPuzzleState extends State<SlidingPuzzle> with SingleTickerProviderStateMixin {
  final _random = math.Random();
  late final AnimationController _animation = AnimationController(vsync: this);
  PuzzleSize _size = PuzzleSize.small;
  _Phase _phase = _Phase.choose;
  SlidingBoard? _board;
  ui.Image? _photo;
  String? _lastPhoto;
  ({int tile, int from, int to})? _moving;
  int _round = 0;

  String get _hint => switch (_phase) {
    _Phase.choose => '',
    _Phase.loading => '正在載入照片…',
    _Phase.preview => '先看看完整照片',
    _Phase.cutting || _Phase.removing => '正在切割照片…',
    _Phase.shuffling => '正在打亂拼圖…',
    _Phase.playing => '點一下空格旁的拼塊來移動。',
    _Phase.restoring || _Phase.merging || _Phase.won => '恭喜，拼圖完成！',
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
      _board = SlidingBoard(size);
      _phase = _Phase.preview;
    });
    if (previous != null) WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    try {
      await Future<void>.delayed(const Duration(seconds: 3));
      if (!_current(round)) return;
      await _animate(_Phase.cutting, const Duration(milliseconds: 610));
      if (!_current(round)) return;
      await _animate(_Phase.removing, const Duration(milliseconds: 380));
      if (!_current(round)) return;
      for (final from in SlidingBoard.shuffleMoves(size, _random)) {
        await _slide(from, _Phase.shuffling, const Duration(milliseconds: 34));
        if (!_current(round)) return;
      }
      setState(() => _phase = _Phase.playing);
    } on TickerCanceled {
      // A new difficulty or leaving the game cancels the round animation.
    }
  }

  Future<void> _slide(int from, _Phase phase, Duration duration) async {
    final board = _board!;
    final to = board.blank;
    final tile = board.tileAt(from);
    if (!board.slide(from)) return;
    _moving = (tile: tile, from: from, to: to);
    await _animate(phase, duration);
    _moving = null;
  }

  Future<void> _move(int from) async {
    if (_phase != _Phase.playing || _moving != null || !_board!.canSlide(from)) return;
    final round = _round;
    try {
      await _slide(from, _Phase.playing, const Duration(milliseconds: 150));
      if (!_current(round)) return;
      if (!_board!.solved) {
        setState(() {});
        return;
      }
      await _animate(_Phase.restoring, const Duration(milliseconds: 420));
      if (!_current(round)) return;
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
                        const SlidingPuzzleIcon(size: 88),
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
    final color = Theme.of(context).colorScheme.surfaceContainerHighest;
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, _) => LayoutBuilder(
        builder: (context, bounds) {
          final size = Size(bounds.maxWidth, bounds.maxHeight);
          return Stack(
            fit: StackFit.expand,
            children: [
              CustomPaint(painter: _PuzzlePainter(photo, board, _phase, _animation.value, _moving, color)),
              if (_phase == _Phase.playing && _moving == null)
                for (var index = 0; index < board.size.count; index++)
                  if (board.canSlide(index))
                    Positioned.fromRect(
                      rect: _cell(size, board.size, index),
                      child: Semantics(
                        button: true,
                        label: '移動第 ${board.tileAt(index) + 1} 塊拼圖',
                        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => _move(index)),
                      ),
                    ),
              if (_phase == _Phase.won)
                IgnorePointer(child: CustomPaint(painter: _ConfettiPainter(_animation.value))),
            ],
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
  const _PuzzlePainter(this.photo, this.board, this.phase, this.progress, this.moving, this.background);

  final ui.Image photo;
  final SlidingBoard board;
  final _Phase phase;
  final double progress;
  final ({int tile, int from, int to})? moving;
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = background);
    if (size.isEmpty) return;

    // Fit the complete image once, then crop the already fitted image at each tile's edges.
    final photoSize = Size(photo.width.toDouble(), photo.height.toDouble());
    final fitted = applyBoxFit(BoxFit.contain, photoSize, size);
    final imageBounds = Alignment.center.inscribe(fitted.destination, bounds);
    final imageSource = Offset.zero & photoSize;
    final gap = switch (phase) {
      _Phase.preview || _Phase.won => 0.0,
      _Phase.cutting => 2.5 * Curves.easeInOut.transform(progress),
      _Phase.merging => 2.5 * (1 - Curves.easeInOut.transform(progress)),
      _ => 2.5,
    };
    final blankOpacity = switch (phase) {
      _Phase.preview || _Phase.cutting || _Phase.merging || _Phase.won => 1.0,
      _Phase.removing => 1 - progress,
      _Phase.restoring => progress,
      _ => 0.0,
    };

    void drawTile(int tile, Rect target, double opacity) {
      if (opacity == 0) return;
      final source = _cell(size, board.size, tile);
      final dx = target.left - source.left;
      final dy = target.top - source.top;
      canvas.save();
      canvas.clipRect(target.deflate(math.min(gap, target.shortestSide / 4)));
      canvas.drawRect(target, Paint()..color = background.withValues(alpha: opacity));
      final paint = Paint()
        ..filterQuality = FilterQuality.low
        ..color = Colors.white.withValues(alpha: opacity);
      canvas.drawImageRect(photo, imageSource, imageBounds.shift(Offset(dx, dy)), paint);
      canvas.restore();
    }

    final movement = moving;
    for (var position = 0; position < board.size.count; position++) {
      final tile = board.tileAt(position);
      if (tile == movement?.tile) continue;
      drawTile(tile, _cell(size, board.size, position), tile == board.blankTile ? blankOpacity : 1);
    }
    if (movement != null) {
      final start = _cell(size, board.size, movement.from);
      final finish = _cell(size, board.size, movement.to);
      drawTile(movement.tile, Rect.lerp(start, finish, Curves.easeOut.transform(progress))!, 1);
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
