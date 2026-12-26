part of '../pairing_page.dart';

class _ScannerPage extends StatefulWidget {
  const _ScannerPage();

  @override
  State<_ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<_ScannerPage> {
  bool _found = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('掃描對方配對碼')),
    body: MobileScanner(onDetect: (capture) {
      if (_found || !mounted) return;
      for (final barcode in capture.barcodes) {
        final value = barcode.rawValue;
        if (value == null || value.isEmpty) continue;
        _found = true;
        Navigator.pop(context, value);
        break;
      }
    }),
  );
}


/// The companion tablet's battery, as wide as the icon above it: a gauge with
/// the percentage under it (a bolt when on power, red when low).
class CompanionBatteryLevel extends StatelessWidget {
  const CompanionBatteryLevel({super.key, required this.percent, required this.powered, required this.width});

  final int percent;
  final bool powered;
  final double width;

  @override
  Widget build(BuildContext context) {
    final foreground = DefaultTextStyle.of(context).style.color ??
        IconTheme.of(context).color ?? Colors.black87;
    final low = percent <= 20 && !powered;
    final fill = low ? Colors.red.shade700 : foreground;
    return Semantics(
      label: '陪伴端電量 $percent%${powered ? '，已接上電源' : ''}',
      excludeSemantics: true,
      child: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 2),
            Container(
              height: 7,
              decoration: BoxDecoration(
                border: Border.all(color: foreground, width: 1.2),
                borderRadius: BorderRadius.circular(2),
              ),
              padding: const EdgeInsets.all(1),
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: (percent / 100).clamp(0.0, 1.0),
                child: Container(color: fill),
              ),
            ),
            const SizedBox(height: 1),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (powered) Icon(Icons.bolt, size: 12, color: foreground),
                  Text('$percent%', style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600, color: low ? fill : foreground)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
