import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'companion_portal.dart';
import 'solar_terms.dart';

export 'solar_terms.dart' show solarTermForDay;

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
  ({String condition, int temperature})? _weather;
  bool _inFlight = false;

  ({String condition, int temperature})? weatherFor(WeatherPlace? place) {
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
      _weather = (condition: _weatherLabel(current['weather_code'] as int), temperature: temperature);
    } catch (_) {
      _weather = null;
    } finally {
      _inFlight = false;
    }
  }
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
  const CompanionInfo({super.key, required this.data, required this.place, required this.notes, this.status});

  final Widget? status;
  final CompanionInfoData data;
  final WeatherPlace? place;
  final List<({String id, String name, String text})> notes;

  @override
  State<CompanionInfo> createState() => _CompanionInfoState();
}

class _CompanionInfoState extends State<CompanionInfo> {
  DateTime _now = DateTime.now();
  Map<String, String>? _lunar;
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
        final lunar = await CompanionPortal.channel.invokeMapMethod<String, String>('lunarDate');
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

  Future<void> _showWeatherLicence(BuildContext context) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('天氣資料'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: () => CompanionPortal.channel.invokeMethod<void>('openWeatherSource'),
            child: const Text('Open-Meteo（CC BY 4.0）'),
          ),
          const Text('溫度四捨五入為整數，天氣代碼轉為中文描述。'),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('關閉')),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lunar = _calendarDate == '${_now.year}-${_now.month}-${_now.day}' ? _lunar : null;
    final weather = widget.data.weatherFor(widget.place);
    return Column(
      children: [
        LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 460;
          final style = compact ? theme.textTheme.bodyMedium : theme.textTheme.titleMedium;
          final label = style?.copyWith(fontWeight: FontWeight.w600);
          final moonSize = compact ? 17.0 : 24.0;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(lunar?['year'] ?? '農曆', style: label),
                    Text(lunar?['monthDay'] ?? '—', style: style),
                    Text(solarTermForDay(_now), style: style),
                  ],
                ),
              ),
              Expanded(flex: 5, child: widget.status ?? const SizedBox.shrink()),
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (widget.place != null)
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        alignment: WrapAlignment.end,
                        children: [
                          Text(weather?.condition ?? '天氣暫無資料', textAlign: TextAlign.end, style: label),
                          if (weather != null)
                            Semantics(
                              button: true,
                              label: '資料授權',
                              child: InkWell(
                                onTap: () => _showWeatherLicence(context),
                                child: const Padding(
                                  padding: EdgeInsets.all(4),
                                  child: Icon(Icons.info_outline, size: 14),
                                ),
                              ),
                            ),
                        ],
                      ),
                    if (widget.place != null)
                      Text(weather == null ? '—' : '${weather.temperature}°C', style: label),
                    Wrap(
                      spacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      alignment: WrapAlignment.end,
                      children: [
                        CustomPaint(
                          size: Size.square(moonSize),
                          painter: _MoonDiskPainter(_lunarCycle(_now)),
                        ),
                        Text('${moonPhase(_now)}（約）', style: style),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        }),
        const SizedBox(height: 12),
        Text(
          '${_now.year} 年 ${_now.month} 月 ${_now.day} 日　星期${'一二三四五六日'[_now.weekday - 1]}',
          textAlign: TextAlign.center, style: theme.textTheme.headlineSmall,
        ),
        for (final note in widget.notes.where((note) => note.id == _visibleNoteId)) ...[
          const SizedBox(height: 12),
          Text(note.name, textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
          _HomeNoteText(key: ValueKey((note.id, note.text)), text: note.text),
        ],
      ],
    );
  }
}

class _HomeNoteText extends StatefulWidget {
  const _HomeNoteText({super.key, required this.text});

  final String text;

  @override
  State<_HomeNoteText> createState() => _HomeNoteTextState();
}

class _HomeNoteTextState extends State<_HomeNoteText> {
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
    final style = Theme.of(context).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 120),
      child: SingleChildScrollView(
        controller: _scroll,
        primary: false,
        child: Text(widget.text, textAlign: TextAlign.center, style: style),
      ),
    );
  }
}
