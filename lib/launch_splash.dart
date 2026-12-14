import 'package:flutter/material.dart';

/// The brand colours shared with the Android launch screen.
const launchSplashBackground = Color(0xFFE4572E);
const _cream = Color(0xFFFFF8EC);
const _stroke = Color(0xFFC8421B);

/// The startup screen shown while the app loads and connects in the
/// background, matching the Android launch screen so the hand-off is seamless.
class LaunchSplash extends StatelessWidget {
  const LaunchSplash({this.message, super.key});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      backgroundColor: launchSplashBackground,
      body: Stack(
        children: [
          // Same place and size as the Android launch screen's icon.
          const Center(child: YorisoiMark(size: 112)),
          Align(
            alignment: const Alignment(0, 0.3),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('我在', style: text.displaySmall?.copyWith(color: _cream, fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                Text('相隔千里，我在這裡', style: text.titleMedium?.copyWith(color: _cream)),
              ],
            ),
          ),
          if (message != null)
            Align(
              alignment: Alignment.bottomCenter,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 40),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: _cream),
                      ),
                      const SizedBox(height: 10),
                      Text(message!, style: text.bodyMedium?.copyWith(color: _cream)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The app icon's speech bubble, drawn from the same paths as
/// android_call/yorisoi_icon_art.xml.
class YorisoiMark extends StatelessWidget {
  const YorisoiMark({this.size = 96, super.key});

  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '我在',
    child: CustomPaint(size: Size.square(size), painter: _MarkPainter()),
  );
}

class _MarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // The art spans x 162-862, y 160-862 of a 1024 viewport; centre it.
    final scale = size.width / 720;
    canvas.scale(scale);
    canvas.translate(-152, -151);
    final bubble = Path()
      ..moveTo(512, 160)
      ..cubicTo(707, 160, 862, 304, 862, 490)
      ..cubicTo(862, 676, 707, 820, 512, 820)
      ..cubicTo(461, 820, 413, 811, 370, 793)
      ..cubicTo(326, 832, 264, 858, 194, 862)
      ..cubicTo(228, 820, 246, 774, 248, 724)
      ..cubicTo(193, 661, 162, 580, 162, 490)
      ..cubicTo(162, 304, 317, 160, 512, 160)
      ..close();
    canvas.drawPath(bubble, Paint()..color = _cream);
    final pen = Paint()
      ..color = _stroke
      ..style = PaintingStyle.stroke
      ..strokeWidth = 56
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    void line(double x1, double y1, double x2, double y2) =>
        canvas.drawLine(Offset(x1, y1), Offset(x2, y2), pen);
    line(318, 396, 714, 396);
    canvas.drawPath(
      Path()..moveTo(508, 286)..cubicTo(472, 420, 400, 524, 310, 592),
      pen,
    );
    line(406, 520, 406, 700);
    line(508, 536, 690, 536);
    line(598, 456, 598, 682);
    line(486, 686, 716, 686);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
