import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'solar_terms.dart';

enum _Season { spring, summer, autumn, winter }

class SeasonalHome extends StatefulWidget {
  const SeasonalHome({
    super.key,
    required this.animate,
    required this.child,
  });

  final bool animate;
  final Widget child;

  @override
  State<SeasonalHome> createState() => _SeasonalHomeState();
}

class _SeasonalHomeState extends State<SeasonalHome>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _random = math.Random();
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 5),
  )..addStatusListener((status) {
      if (status == AnimationStatus.completed) _scheduleMotion();
    });
  int _term = solarTermOn(DateTime.now()).index;
  Timer? _midnight;
  Timer? _pause;
  bool _animationsAllowed = false;
  bool get _resumed {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  // The existing calendar counts from 春分. The seasons start at 立春.
  int get _termInYear => (_term + 3) % 24;
  _Season get _season => _Season.values[_termInYear ~/ 6];
  bool get _canAnimate => widget.animate && _animationsAllowed && _resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshTerm();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animationsAllowed = TickerMode.of(context) &&
        !MediaQuery.disableAnimationsOf(context);
    _syncMotion();
  }

  @override
  void didUpdateWidget(SeasonalHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate != widget.animate) _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _refreshTerm();
    _syncMotion();
  }

  void _refreshTerm() {
    _midnight?.cancel();
    if (!_resumed) return;
    final now = DateTime.now();
    final term = solarTermOn(now).index;
    if (_term != term) setState(() => _term = term);
    final nextDay = DateTime(now.year, now.month, now.day + 1);
    _midnight = Timer(nextDay.difference(now), _refreshTerm);
  }

  void _syncMotion() {
    if (_canAnimate) {
      if (!_motion.isAnimating) _scheduleMotion();
    } else {
      _pause?.cancel();
      _pause = null;
      _motion.reset();
    }
  }

  void _scheduleMotion() {
    if (!_canAnimate || _pause != null) return;
    _pause = Timer(Duration(seconds: 35 + _random.nextInt(41)), () {
      _pause = null;
      if (_canAnimate) _motion.forward(from: 0);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _midnight?.cancel();
    _pause?.cancel();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final season = _season;
    final theme = Theme.of(context);
    const ink = Color(0xFFFFFCF4);
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.asset(
                    'lib/season_${season.name}.webp',
                    fit: BoxFit.cover,
                    excludeFromSemantics: true,
                    errorBuilder: (context, error, stackTrace) =>
                        const ColoredBox(color: Color(0xFF315D50)),
                  ),
                  CustomPaint(painter: _TermDetails(season, _termInYear % 6)),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          Color(0x61071116),
                          Color(0xC4071116),
                          Color(0xC4071116),
                          Color(0x61071116),
                        ],
                        stops: [0, .25, .75, 1],
                      ),
                    ),
                  ),
                  RepaintBoundary(
                    child: CustomPaint(painter: _SeasonMotion(season, _motion)),
                  ),
                ],
              ),
            ),
          ),
        ),
        Theme(
          data: theme.copyWith(
            colorScheme: theme.colorScheme.copyWith(
              onSurface: ink,
              onSurfaceVariant: ink,
              primary: ink,
              outline: ink,
            ),
            textTheme: theme.textTheme.apply(bodyColor: ink, displayColor: ink),
            iconTheme: theme.iconTheme.copyWith(color: ink),
          ),
          child: DefaultTextStyle.merge(
            style: const TextStyle(color: ink),
            child: widget.child,
          ),
        ),
      ],
    );
  }
}

class _TermDetails extends CustomPainter {
  const _TermDetails(this.season, this.stage);

  final _Season season;
  final int stage;

  @override
  void paint(Canvas canvas, Size size) {
    final colors = switch (season) {
      _Season.spring => (const Color(0xFFFFECB5), const Color(0xFFFF9DB6)),
      _Season.summer => (const Color(0xFFFFF0AD), const Color(0xFFFFC23C)),
      _Season.autumn => (const Color(0xFFFFBD65), const Color(0xFFD94C39)),
      _Season.winter => (const Color(0xFFD2E9EF), const Color(0xFFFFFFFF)),
    };
    final color = Color.lerp(colors.$1, colors.$2, stage / 5)!;
    final paint = Paint()..color = color.withValues(alpha: .75);
    final sun = season == _Season.summer;
    if (sun) {
      canvas.drawCircle(Offset(size.width * .86, size.height * .25),
          12 + stage * 2, paint);
      return;
    }
    for (var i = 0; i < 4 + stage * 2; i++) {
      final x = i.isEven ? .035 + (i % 5) * .026 : .965 - (i % 5) * .026;
      final y = .53 + ((i * 13) % 17) / 47;
      final point = Offset(x * size.width, y * size.height);
      if (season == _Season.autumn) {
        canvas.drawOval(Rect.fromCenter(center: point, width: 8, height: 4), paint);
      } else {
        canvas.drawCircle(point, 2.3 + (i % 3), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_TermDetails oldDelegate) =>
      oldDelegate.season != season || oldDelegate.stage != stage;
}

class _SeasonMotion extends CustomPainter {
  _SeasonMotion(this.season, this.progress) : super(repaint: progress);

  final _Season season;
  final Animation<double> progress;

  @override
  void paint(Canvas canvas, Size size) {
    final t = progress.value;
    if (t == 0 || t == 1) return;
    final opacity = math.sin(math.pi * t) * .85;
    final ink = Paint()..color = Colors.white.withValues(alpha: opacity);
    switch (season) {
      case _Season.spring:
        final x = size.width * (.04 + .3 * t);
        final y = size.height * (.43 - .21 * t) + math.sin(t * 14) * 9;
        final wing = 3.5 + math.sin(t * 31).abs() * 6;
        ink.color = const Color(0xFFFFCE94).withValues(alpha: opacity);
        for (final side in [-1, 1]) {
          canvas.drawOval(Rect.fromCenter(
            center: Offset(x + side * wing / 2, y - 2),
            width: wing,
            height: 11,
          ), ink);
        }
      case _Season.summer:
        ink
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke;
        for (var i = 0; i < 2; i++) {
          final x = size.width * (.6 + .34 * t) + i * 19;
          final y = size.height * (.21 - .11 * t) + i * 9;
          final wing = 3 + math.sin(t * 23 + i) * 3;
          canvas.drawPath(Path()
            ..moveTo(x - 7, y - wing)
            ..quadraticBezierTo(x - 3, y - wing, x, y)
            ..quadraticBezierTo(x + 3, y - wing, x + 7, y - wing), ink);
        }
      case _Season.autumn:
      case _Season.winter:
        final leaf = season == _Season.autumn;
        if (leaf) ink.color = const Color(0xFFFFAF69).withValues(alpha: opacity);
        for (var i = 0; i < (leaf ? 4 : 10); i++) {
          final edge = i.isEven ? .04 : .78;
          final position = Offset(
            size.width * (edge + (i % 5) * .04) + math.sin(t * 5 + i) * 9,
            size.height * (.02 + .72 * t + (i % 3) * .08),
          );
          if (leaf) {
            canvas.save();
            canvas.translate(position.dx, position.dy);
            canvas.rotate(t * 5 + i);
            canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: 11, height: 5), ink);
            canvas.restore();
          } else {
            canvas.drawCircle(position, 1.7 + (i % 3) * .7, ink);
          }
        }
    }
  }

  @override
  bool shouldRepaint(_SeasonMotion oldDelegate) => oldDelegate.season != season;
}
