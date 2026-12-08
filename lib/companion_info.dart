import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'companion_portal.dart';

class WeatherPlace {
  const WeatherPlace(this.name, this.latitude, this.longitude);

  factory WeatherPlace.fromJson(Map<String, dynamic> json) => WeatherPlace(
    json['name'] as String, (json['latitude'] as num).toDouble(), (json['longitude'] as num).toDouble(),
  );

  final String name;
  final double latitude;
  final double longitude;

  Map<String, dynamic> toJson() => {'name': name, 'latitude': latitude, 'longitude': longitude};
}

Future<Map<String, dynamic>> _weatherJson(String host, String path, Map<String, String> query) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.https(host, path, query)).timeout(const Duration(seconds: 10));
    final response = await request.close().timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) throw const HttpException('Weather request failed');
    return jsonDecode(await utf8.decoder.bind(response).join().timeout(const Duration(seconds: 10)))
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<List<WeatherPlace>> findWeatherPlaces(String query) async {
  final json = await _weatherJson('geocoding-api.open-meteo.com', '/v1/search', {
    'name': query, 'count': '8', 'language': 'zh', 'format': 'json',
  });
  return [
    for (final item in json['results'] as List? ?? const [])
      WeatherPlace(
        [item['name'], item['admin1'], item['country']].whereType<String>().toSet().join('・'),
        (item['latitude'] as num).toDouble(), (item['longitude'] as num).toDouble(),
      ),
  ];
}

String _weatherLabel(int code) => switch (code) {
  0 => '晴朗',
  1 || 2 => '晴時多雲',
  3 => '陰天',
  45 || 48 => '有霧',
  51 || 53 || 55 || 56 || 57 => '毛毛雨',
  61 || 63 || 65 || 66 || 67 || 80 || 81 || 82 => '有雨',
  71 || 73 || 75 || 77 || 85 || 86 => '有雪',
  95 || 96 || 99 => '雷雨',
  _ => '天氣未知',
};

class CompanionInfoData {
  WeatherPlace? _place;
  DateTime? _attempt;
  String? _weather;
  bool _inFlight = false;

  String? weatherFor(WeatherPlace? place) {
    final last = _attempt;
    return place == _place && last != null &&
        DateTime.now().difference(last) < const Duration(hours: 1) ? _weather : null;
  }

  Future<void> updateWeather(WeatherPlace place) async {
    final last = _attempt;
    if (_inFlight || (_place == place && last != null &&
        DateTime.now().difference(last) < const Duration(minutes: 30))) return;
    _inFlight = true;
    if (_place != place) _weather = null;
    _place = place;
    _attempt = DateTime.now();
    try {
      final data = await _weatherJson('api.open-meteo.com', '/v1/forecast', {
        'latitude': place.latitude.toStringAsFixed(3),
        'longitude': place.longitude.toStringAsFixed(3),
        'current': 'temperature_2m,weather_code',
      });
      final current = data['current'] as Map<String, dynamic>;
      final temperature = (current['temperature_2m'] as num).round();
      _weather = '${_weatherLabel(current['weather_code'] as int)}  $temperature°C';
    } catch (_) {
      _weather = null;
    } finally {
      _inFlight = false;
    }
  }
}

const _solarTerms = [
  '春分', '清明', '穀雨', '立夏', '小滿', '芒種', '夏至', '小暑', '大暑',
  '立秋', '處暑', '白露', '秋分', '寒露', '霜降', '立冬', '小雪', '大雪',
  '冬至', '小寒', '大寒', '立春', '雨水', '驚蟄',
];

double _solarLongitude(DateTime instant) {
  final centuries = (instant.millisecondsSinceEpoch / 86400000 + 2440587.5 - 2451545) / 36525;
  final mean = 280.46646 + centuries * (36000.76983 + centuries * .0003032);
  final anomaly = (357.52911 + centuries * (35999.05029 - centuries * .0001537)) * math.pi / 180;
  final center = (1.914602 - centuries * (.004817 + centuries * .000014)) * math.sin(anomaly)
      + (.019993 - centuries * .000101) * math.sin(2 * anomaly) + .000289 * math.sin(3 * anomaly);
  final omega = (125.04 - 1934.136 * centuries) * math.pi / 180;
  return (mean + center - .00569 - .00478 * math.sin(omega)) % 360;
}

String solarTermForDay(DateTime localDay) {
  final start = DateTime(localDay.year, localDay.month, localDay.day);
  final end = DateTime(localDay.year, localDay.month, localDay.day + 1);
  final before = (_solarLongitude(start) / 15).floor();
  final after = (_solarLongitude(end) / 15).floor();
  return before == after ? '${_solarTerms[before]}時節' : '今日${_solarTerms[after]}';
}

double _lunarCycle(DateTime time) {
  const daysPerCycle = 29.530588853;
  final daysSinceNewMoon = time.difference(DateTime.utc(2000, 1, 6, 18, 14)).inMinutes / 1440;
  return (daysSinceNewMoon % daysPerCycle) / daysPerCycle;
}

String moonPhase(DateTime time) {
  const phases = ['新月', '眉月', '上弦月', '盈凸月', '滿月', '虧凸月', '下弦月', '殘月'];
  return phases[(_lunarCycle(time) * 8).round() % 8];
}

class _MoonDiskPainter extends CustomPainter {
  const _MoonDiskPainter(this.phase);

  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final disk = Rect.fromCircle(center: center, radius: radius);
    final paint = Paint()..color = const Color(0xFF5E6368);
    canvas.drawCircle(center, radius, paint);

    final direction = phase <= .5 ? 1.0 : -1.0;
    final terminator = direction * radius * math.cos(2 * math.pi * phase);
    if (phase == 0) return;
    const circleControl = .5522847498;
    final edge = center.dx + terminator;
    final control = center.dx + terminator * circleControl;
    // Join the bright limb to an elliptical terminator inside the lunar disk.
    final illuminated = Path()
      ..arcTo(disk, -math.pi / 2, direction * math.pi, true)
      ..cubicTo(control, disk.bottom, edge, center.dy + radius * circleControl, edge, center.dy)
      ..cubicTo(edge, center.dy - radius * circleControl, control, disk.top, center.dx, disk.top)
      ..close();
    paint.color = const Color(0xFFFFD45E);
    canvas.drawPath(illuminated, paint);
  }

  @override
  bool shouldRepaint(_MoonDiskPainter oldDelegate) => phase != oldDelegate.phase;
}

class CompanionInfo extends StatefulWidget {
  const CompanionInfo({super.key, required this.data, required this.place, required this.notes});

  final CompanionInfoData data;
  final WeatherPlace? place;
  final List<({String id, String name, String text})> notes;

  @override
  State<CompanionInfo> createState() => _CompanionInfoState();
}

class _CompanionInfoState extends State<CompanionInfo> {
  DateTime _now = DateTime.now();
  String? _lunar;
  String? _calendarDate;
  late final Timer _timer;
  Timer? _noteRotation;
  String? _visibleNoteId;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(_refresh()));
    _syncNoteRotation();
  }

  @override
  void didUpdateWidget(CompanionInfo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.place != widget.place) unawaited(_refresh());
    _syncNoteRotation();
  }

  @override
  void dispose() {
    _timer.cancel();
    _noteRotation?.cancel();
    super.dispose();
  }

  void _syncNoteRotation() {
    if (!widget.notes.any((note) => note.id == _visibleNoteId)) {
      _visibleNoteId = widget.notes.isEmpty ? null : widget.notes.first.id;
      _noteRotation?.cancel();
      _noteRotation = null;
    }
    if (widget.notes.length < 2) {
      _noteRotation?.cancel();
      _noteRotation = null;
      return;
    }
    _noteRotation ??= Timer.periodic(const Duration(seconds: 30), (_) {
      final index = widget.notes.indexWhere((note) => note.id == _visibleNoteId);
      setState(() => _visibleNoteId = widget.notes[(index + 1) % widget.notes.length].id);
    });
  }

  Future<void> _refresh() async {
    final now = DateTime.now();
    final date = '${now.year}-${now.month}-${now.day}';
    final needsLunar = _calendarDate != date;
    if (mounted) setState(() => _now = now);
    if (needsLunar) {
      try {
        final lunar = await CompanionPortal.channel.invokeMethod<String>('lunarDate');
        if (mounted) setState(() {
          _calendarDate = date;
          _lunar = lunar;
        });
      } catch (_) {
        // Keep the rest of the board useful when a platform calendar is unavailable.
      }
    }
    if (!mounted) return;
    final place = widget.place;
    if (place != null) {
      await widget.data.updateWeather(place);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final place = widget.place;
    final weather = widget.data.weatherFor(place);
    return Column(
      children: [
        const SizedBox(height: 12),
        Text(
          '${_now.year} 年 ${_now.month} 月 ${_now.day} 日　星期${'一二三四五六日'[_now.weekday - 1]}',
          textAlign: TextAlign.center, style: theme.textTheme.headlineSmall,
        ),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (_calendarDate == '${_now.year}-${_now.month}-${_now.day}' && _lunar != null)
              Text('農曆 $_lunar', style: theme.textTheme.titleMedium),
            Text(solarTermForDay(_now), style: theme.textTheme.titleMedium),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CustomPaint(size: const Size.square(28), painter: _MoonDiskPainter(_lunarCycle(_now))),
                const SizedBox(width: 6),
                Text('${moonPhase(_now)}（約）', style: theme.textTheme.titleMedium),
              ],
            ),
          ],
        ),
        if (place != null)
          Text(
            '${place.name}　${weather ?? '天氣暫無資料'}',
            textAlign: TextAlign.center, style: theme.textTheme.titleMedium,
          ),
        if (weather != null)
          TextButton(
            onPressed: () => CompanionPortal.channel.invokeMethod<void>('openWeatherSource'),
            child: const Text('天氣來源：Open-Meteo（CC BY 4.0）'),
          ),
        for (final note in widget.notes.where((note) => note.id == _visibleNoteId)) ...[
          const SizedBox(height: 12),
          Text(note.name, textAlign: TextAlign.center, style: theme.textTheme.labelLarge),
          Text(note.text, textAlign: TextAlign.center, style: theme.textTheme.titleLarge),
        ],
      ],
    );
  }
}
