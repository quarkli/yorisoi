import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'companion_portal.dart';
import 'home_note.dart';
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

  /// The city alone, e.g. 「臺北市」 from 「臺北市・臺灣省・臺灣」, for speech.
  String get shortName {
    final first = name.split('・').first.trim();
    return first.isEmpty ? name : first;
  }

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

const _taiwanWeatherPlaces = {
  '臺北市': (25.033, 121.565), '新北市': (25.012, 121.466), '基隆市': (25.128, 121.742),
  '桃園市': (24.993, 121.301), '新竹市': (24.804, 120.969), '新竹縣': (24.838, 121.004),
  '苗栗縣': (24.560, 120.821), '臺中市': (24.148, 120.674), '彰化縣': (24.081, 120.538),
  '南投縣': (23.910, 120.684), '雲林縣': (23.708, 120.543), '嘉義市': (23.480, 120.449),
  '嘉義縣': (23.459, 120.293), '臺南市': (22.999, 120.227), '高雄市': (22.627, 120.301),
  '屏東縣': (22.669, 120.486), '宜蘭縣': (24.757, 121.753), '花蓮縣': (23.977, 121.604),
  '臺東縣': (22.756, 121.144), '澎湖縣': (23.571, 119.579), '金門縣': (24.437, 118.318),
  '連江縣': (26.160, 119.951),
};

/// A Taiwan county or city named in speech, e.g. 「宜蘭」「台中市」「花蓮縣」.
WeatherPlace? taiwanWeatherPlace(String query) {
  var name = query.trim().replaceAll('台', '臺').replaceAll(RegExp(r'\s'), '');
  if (name.startsWith('臺灣')) name = name.substring(2);
  for (final suffix in ['的天氣', '天氣']) {
    if (name.endsWith(suffix)) name = name.substring(0, name.length - suffix.length);
  }
  if (name == '馬祖') name = '連江縣';
  WeatherPlace found(MapEntry<String, (double, double)> entry) =>
      WeatherPlace(entry.key, entry.value.$1, entry.value.$2);
  for (final entry in _taiwanWeatherPlaces.entries) {
    if (name.startsWith(entry.key)) return found(entry);
  }
  // 「宜蘭」「花蓮市」: a bare 「新竹」「嘉義」 means the city, listed first.
  final bare = name.replaceFirst(RegExp(r'[縣市]$'), '');
  for (final entry in _taiwanWeatherPlaces.entries) {
    if (bare == entry.key.substring(0, 2)) return found(entry);
  }
  return null;
}

/// Finds a place the user named for the weather: Taiwan counties offline, other
/// places through the weather service's place search.
Future<WeatherPlace?> weatherPlaceFor(String query) async {
  final local = taiwanWeatherPlace(query);
  if (local != null) return local;
  final found = await findWeatherPlaces(query.trim());
  return found.isEmpty ? null : found.first;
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

typedef WeatherReport = ({String spoken, Map<String, Object> facts});

/// How far ahead the forecast reaches, in days after today.
const weatherForecastReach = 15;

/// Days after [today] for a spoken day: now, today, tomorrow or YYYY-MM-DD.
/// Null when the day cannot be read or lies outside the forecast.
int? weatherDayOffset(String day, DateTime today) {
  if (day == 'now' || day == 'today') return 0;
  if (day == 'tomorrow') return 1;
  if (!RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$').hasMatch(day)) return null;
  final date = DateTime.tryParse(day);
  if (date == null) return null;
  final offset = DateTime.utc(date.year, date.month, date.day)
      .difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  return offset < 0 || offset > weatherForecastReach ? null : offset;
}

String _date(DateTime day) =>
    '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

String _whenLabel(int offset, DateTime date) => switch (offset) {
  0 => '今天',
  1 => '明天',
  2 => '後天',
  _ => '${date.month} 月 ${date.day} 日（星期${'一二三四五六日'[date.weekday - 1]}）',
};

Future<WeatherReport> voiceWeather(WeatherPlace place, String day, {int days = 1, DateTime? today}) async {
  final current = day == 'now';
  final base = today ?? DateTime.now();
  final offset = weatherDayOffset(day, base) ?? 0;
  final span = days.clamp(1, weatherForecastReach + 1 - offset);
  final data = await _weatherJson('api.open-meteo.com', '/v1/forecast', {
    'latitude': place.latitude.toStringAsFixed(3),
    'longitude': place.longitude.toStringAsFixed(3),
    'timezone': 'auto',
    if (current) 'current': 'temperature_2m,weather_code',
    if (!current) ...{
      'daily': 'weather_code,temperature_2m_min,temperature_2m_max,precipitation_probability_max',
      'forecast_days': '${offset + span}',
    },
  }).timeout(const Duration(seconds: 8));
  return weatherReport(place.shortName, day, data, days: span, today: base);
}

/// Turns an Open-Meteo answer into facts for the assistant and a short line for the screen.
WeatherReport weatherReport(String city, String day, Map<String, dynamic> data,
    {int days = 1, DateTime? today}) {
  if (day == 'now') {
    final now = data['current'] as Map;
    final condition = _weatherLabel(now['weather_code'] as int);
    final temperature = (now['temperature_2m'] as num).round();
    return (
      spoken: '$city現在$condition，大約 $temperature 度。',
      facts: {'city': city, 'when': '現在', 'condition': condition, 'temperatureC': temperature},
    );
  }
  final base = today ?? DateTime.now();
  final first = weatherDayOffset(day, base) ?? 0;
  final daily = data['daily'] as Map;
  final dates = (daily['time'] as List?)?.whereType<String>().toList();
  final lines = <String>[];
  final list = <Map<String, Object>>[];
  for (var offset = first; offset < first + days; offset++) {
    final date = DateTime(base.year, base.month, base.day + offset);
    final index = dates == null ? offset : dates.indexOf(_date(date));
    if (index < 0 || index >= (daily['weather_code'] as List).length) break;
    num value(String key) => (daily[key] as List)[index] as num;
    final when = _whenLabel(offset, date);
    final condition = _weatherLabel(value('weather_code').toInt());
    final low = value('temperature_2m_min').round();
    final high = value('temperature_2m_max').round();
    final rain = value('precipitation_probability_max').round();
    lines.add('$when$condition，大約 $low 到 $high 度，降雨機率百分之 $rain。');
    list.add({
      'when': when, 'date': _date(date), 'condition': condition,
      'lowC': low, 'highC': high, 'rainChancePercent': rain,
    });
  }
  if (list.isEmpty) throw StateError('Forecast has no such day');
  if (list.length == 1) {
    return (
      spoken: '$city${lines.single}',
      facts: {'city': city, ...list.single}..remove('date'),
    );
  }
  return (spoken: '$city：${lines.join('')}', facts: {'city': city, 'days': list});
}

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
    // Tilted 45° clockwise, closer to how the moon sits in Taiwan's sky.
    canvas.translate(center.dx, center.dy);
    canvas.rotate(math.pi / 4);
    canvas.translate(-center.dx, -center.dy);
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
  final List<DisplayHomeNote> notes;

  @override
  State<CompanionInfo> createState() => _CompanionInfoState();
}

class _CompanionInfoState extends State<CompanionInfo> {
  DateTime _now = DateTime.now();
  Map<String, String>? _lunar;
  String? _calendarDate;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _scheduleTick();
  }

  /// Refreshes just after each minute starts, so the clock shows the right minute.
  void _scheduleTick() {
    final now = DateTime.now();
    final wait = Duration(seconds: 60 - now.second, milliseconds: 50 - now.millisecond);
    _timer = Timer(wait.isNegative ? const Duration(seconds: 1) : wait, () {
      unawaited(_refresh());
      _scheduleTick();
    });
  }

  @override
  void didUpdateWidget(CompanionInfo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.place != widget.place) unawaited(_refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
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
    final status = widget.status;
    final day = '${_now.year} 年 ${_now.month} 月 ${_now.day} 日';
    final weekday = '星期${'一二三四五六日'[_now.weekday - 1]}';
    final time = '${_now.hour.toString().padLeft(2, '0')}:${_now.minute.toString().padLeft(2, '0')}';
    return Column(
      children: [
        LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 460;
          final style = theme.textTheme.titleMedium?.copyWith(
            fontSize: compact ? 16 : 21,
            height: 1.3,
          );
          final label = style?.copyWith(fontWeight: FontWeight.w600);
          final moonSize = compact ? 18.0 : 26.0;
          return Row(
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  children: [
                    Text(lunar?['year'] ?? '農曆', textAlign: TextAlign.center, style: label),
                    Text(lunar?['monthDay'] ?? '—', textAlign: TextAlign.center, style: style),
                    Text(solarTermForDay(_now), textAlign: TextAlign.center, style: style),
                  ],
                ),
              ),
              // With nothing to report, the date takes the middle so the notes
              // below move up instead of leaving an empty band.
              Expanded(
                flex: 5,
                child: status ?? Column(
                  children: [
                    Text(day, textAlign: TextAlign.center, style: theme.textTheme.headlineSmall),
                    Text('$weekday　　$time', textAlign: TextAlign.center, style: theme.textTheme.headlineSmall),
                  ],
                ),
              ),
              Expanded(
                flex: 3,
                child: Column(
                  children: [
                    if (widget.place != null)
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        alignment: WrapAlignment.center,
                        children: [
                          Text(weather?.condition ?? '天氣暫無資料', textAlign: TextAlign.center, style: label),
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
                      alignment: WrapAlignment.center,
                      children: [
                        CustomPaint(
                          size: Size.square(moonSize),
                          painter: _MoonDiskPainter(_lunarCycle(_now)),
                        ),
                        Text('${moonPhase(_now)}（約）', textAlign: TextAlign.center, style: style),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        }),
        if (status != null) ...[
          const SizedBox(height: 12),
          Text('$day　$weekday　　$time', textAlign: TextAlign.center, style: theme.textTheme.headlineSmall),
        ],
        RotatingHomeNotes(
          notes: widget.notes,
          builder: (context, note) => Column(
            children: [
              const SizedBox(height: 12),
              Text(note.name, textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
              HomeNoteText(key: ValueKey((note.id, note.text)), text: note.text),
            ],
          ),
        ),
      ],
    );
  }
}
