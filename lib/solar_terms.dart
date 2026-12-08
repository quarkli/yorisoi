import 'dart:math' as math;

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

({int index, bool firstDay}) solarTermOn(DateTime localDay) {
  final start = DateTime(localDay.year, localDay.month, localDay.day);
  final end = DateTime(localDay.year, localDay.month, localDay.day + 1);
  final before = (_solarLongitude(start) / 15).floor();
  final after = (_solarLongitude(end) / 15).floor();
  return (index: after, firstDay: before != after);
}

String solarTermForDay(DateTime localDay) {
  final term = solarTermOn(localDay);
  final name = _solarTerms[term.index];
  return term.firstDay ? '今日$name' : '${name}時節';
}
