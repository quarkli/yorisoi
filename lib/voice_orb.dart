import 'dart:math' as math;

import 'package:flutter/material.dart';

enum VoiceOrbMotion { idle, preparing, listening, speaking }

class VoiceOrb extends StatefulWidget {
  const VoiceOrb({
    super.key,
    this.size = 32,
    this.motion = VoiceOrbMotion.idle,
    this.warm = false,
  });

  final double size;
  final VoiceOrbMotion motion;
  final bool warm;

  @override
  State<VoiceOrb> createState() => _VoiceOrbState();
}

class _VoiceOrbState extends State<VoiceOrb> with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2400),
  );

  void _syncMotion() {
    if (widget.motion == VoiceOrbMotion.idle || MediaQuery.disableAnimationsOf(context)) {
      _phase.stop();
    } else if (!_phase.isAnimating) {
      _phase.repeat();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(VoiceOrb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.motion != widget.motion) _syncMotion();
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox.square(
      dimension: widget.size,
      child: RepaintBoundary(
        child: CustomPaint(painter: _OrbPainter(_phase, widget.motion, widget.warm)),
      ),
    ),
  );
}

class _OrbPainter extends CustomPainter {
  _OrbPainter(this.phase, this.motion, this.warm) : super(repaint: phase);

  final Animation<double> phase;
  final VoiceOrbMotion motion;
  final bool warm;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final radius = size.shortestSide / 2;
    final center = bounds.center;
    final wave = phase.value * math.pi * 2;
    final intensity = switch (motion) {
      VoiceOrbMotion.idle => 0.0,
      VoiceOrbMotion.preparing => 0.12,
      VoiceOrbMotion.listening => 0.16,
      VoiceOrbMotion.speaking => 0.43,
    };
    final base = warm ? const Color(0xFF672D72) : const Color(0xFF253877);
    final ripple = warm ? const Color(0xFFFFA86A) : const Color(0xFF62EDD1);
    canvas.drawCircle(center, radius, Paint()..color = base);
    canvas.save();
    canvas.clipPath(Path()..addOval(bounds));
    final glow = Alignment(
      -0.55 + math.cos(wave) * intensity,
      -0.65 + math.sin(wave) * intensity,
    );
    canvas.drawRect(bounds, Paint()..shader = RadialGradient(
      center: glow,
      radius: 0.88,
      colors: [ripple, const Color(0xFF866DE6), base],
      stops: const [0, 0.48, 1],
    ).createShader(bounds));
    canvas.drawRect(bounds, Paint()..shader = RadialGradient(
      center: Alignment(0.7, 0.65 + math.cos(wave) * intensity),
      radius: 0.53,
      colors: [ripple.withValues(alpha: .56), ripple.withValues(alpha: 0)],
    ).createShader(bounds));
    canvas.restore();

    if (motion == VoiceOrbMotion.preparing) {
      for (var dot = -1; dot <= 1; dot++) {
        final pulse = (1 + math.sin(wave - dot * 1.2)) / 2;
        canvas.drawCircle(
          center + Offset(dot * radius * .27, 0),
          radius * (.052 + pulse * .025),
          Paint()..color = Colors.white.withValues(alpha: .55 + pulse * .4),
        );
      }
      return;
    }
    final ink = Paint()..color = Colors.white.withValues(alpha: .94);
    for (var bar = -2; bar <= 2; bar++) {
      final envelope = 0.15 + (2 - bar.abs()) * 0.065;
      final height = radius * (envelope + intensity * (0.56 + 0.44 * math.sin(wave + bar * .98)));
      final barWidth = radius * .09;
      final rect = Rect.fromCenter(
        center: center + Offset(bar * radius * .17, 0),
        width: barWidth,
        height: height * 2,
      );
      canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(barWidth / 2)), ink);
    }
  }

  @override
  bool shouldRepaint(_OrbPainter oldDelegate) =>
      motion != oldDelegate.motion || warm != oldDelegate.warm || phase != oldDelegate.phase;
}
