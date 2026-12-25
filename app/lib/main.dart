import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show DartPluginRegistrant;
import 'package:android_alarm_manager_plus/android_alarm_manager_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

final dark = ValueNotifier<bool>(false);
final lang = ValueNotifier<String>('ar');
String tr(String ar, String en) => lang.value == 'ar' ? ar : en;
const brand = Color(0xFF3A5BFF), mint = Color(0xFF12B89A), danger = Color(0xFFE5484D);

// ---------- اتصال المكنسة ----------
HttpClient newClient(bool Function(String) trusted) => HttpClient()
  ..connectionTimeout = const Duration(seconds: 4)
  ..badCertificateCallback = (cert, host, port) => trusted(host);

Future<Map<String, dynamic>> robot(HttpClient c, String ip, String path, [Map<String, String>? q]) {
  Future<Map<String, dynamic>> run() async {
    final res = await (await c.getUrl(Uri.https(ip, '/$path', q))).close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    return body.trim().isEmpty ? <String, dynamic>{} : jsonDecode(body) as Map<String, dynamic>;
  }

  return run().timeout(const Duration(seconds: 6));
}

// ---------- المواعيد في الخلفية ----------
DateTime nextTime(DateTime at, int step) {
  while (step > 0 && !at.isAfter(DateTime.now())) {
    at = DateTime(at.year, at.month, at.day + step, at.hour, at.minute);
  }
  return at;
}

Future<bool> arm(int id, DateTime at) => AndroidAlarmManager.oneShotAt(at, id, alarmFired,
    alarmClock: true, allowWhileIdle: true, exact: true, wakeup: true, rescheduleOnReboot: true);

@pragma('vm:entry-point')
Future<void> alarmFired(int id) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  Map? find(List l) {
    for (final p in l) {
      if (p['id'] == id) return p;
    }
    return null;
  }

  final plan = find(jsonDecode(prefs.getString('plans') ?? '[]'));
  if (plan == null || plan['on'] != true) return;
  final late = DateTime.now().difference(DateTime.parse(plan['at'])).inMinutes >= 10;
  var ok = false;
  if (!late) {
    final ip = prefs.getString('ip') ?? '192.168.1.51';
    final client = newClient((h) => h == ip);
    try {
      final s = await robot(client, ip, 'get/status');
      if (s['mode'] == 'ready') {
        await robot(client, ip, 'set/clean_map', {
          'map_id': '${plan['map']}',
          if (plan['area'] != null) 'area_ids': '${plan['area']}',
          'cleaning_parameter_set': '${prefs.getInt('power') ?? 1}',
          'cleaning_strategy_mode': '4',
        });
        ok = true;
      }
    } catch (_) {
    } finally {
      client.close();
    }
    // المكنسة مشغولة أو مش متصلة: نحاول تاني بعد دقيقة
    if (!ok) {
      await arm(id, DateTime.now().add(const Duration(minutes: 1)));
      return;
    }
  }
  await prefs.reload();
  final list = jsonDecode(prefs.getString('plans') ?? '[]') as List;
  final p = find(list);
  if (p == null) return;
  final step = p['repeat'] as int;
  final next = nextTime(DateTime.parse(p['at']), step);
  p['last'] = ok ? 'ok' : 'missed';
  p['at'] = next.toIso8601String();
  if (step == 0) p['on'] = false;
  await prefs.setString('plans', jsonEncode(list));
  if (step > 0 && p['on'] == true) await arm(id, next);
}

// ---------- التطبيق ----------
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AndroidAlarmManager.initialize();
  runApp(AnimatedBuilder(
    animation: Listenable.merge([dark, lang]),
    builder: (_, __) => MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: Locale(lang.value),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: dark.value ? Brightness.dark : Brightness.light),
        scaffoldBackgroundColor: dark.value ? const Color(0xFF0F1524) : const Color(0xFFF2F4FA),
      ),
      home: const Home(),
    ),
  ));
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  String ip = '192.168.1.51';
  int mapId = 10, tab = 0, power = 1, pressNo = 0;
  Map<String, dynamic> map = emptyMap(), saved = {};
  Map<String, dynamic>? status;
  int? room;
  List<Point<int>>? cut;
  Set<int>? before;
  bool moved = false, held = false, manual = false, live = true, busy = false;
  Timer? poller, idle;
  SharedPreferences? prefs;
  Point<num>? pose;
  final List<Point<num>> trail = [];
  List<dynamic> plans = [];
  late final HttpClient client = newClient((h) => h == ip);

  static Map<String, dynamic> emptyMap() => {'lines': [], 'areas': [], 'dock': null, 'names': {}};
  String roomName(dynamic id) => map['names']['$id'] ?? '${tr('غرفة', 'Room')} $id';
  bool get hasMap => (map['lines'] as List).isNotEmpty || (map['areas'] as List).isNotEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  Future<void> _start() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      prefs = p;
      ip = p.getString('ip') ?? ip;
      mapId = p.getInt('mapId') ?? mapId;
      saved = jsonDecode(p.getString('maps') ?? '{}');
      power = p.getInt('power') ?? 1;
      live = p.getBool('live') ?? true;
      dark.value = p.getBool('dark') ?? false;
      lang.value = p.getString('lang') ?? 'ar';
      plans = jsonDecode(p.getString('plans') ?? '[]');
      if (saved['$mapId'] != null) map = jsonDecode(jsonEncode(saved['$mapId']));
    });
    var n = DateTime.now().millisecondsSinceEpoch % 100000000;
    for (final x in plans) {
      x['id'] ??= n++;
    }
    await _savePlans();
    for (final x in List.of(plans)) {
      if (x['on'] == true) await arm(x['id'], DateTime.parse(x['at']));
    }
    _poll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    poller?.cancel();
    idle?.cancel();
    client.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s != AppLifecycleState.resumed) {
      held = false;
      _manualOff();
    }
  }

  Future<Map<String, dynamic>> api(String path, [Map<String, String>? q]) => robot(client, ip, path, q);

  void say(String t) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(t), behavior: SnackBarBehavior.floating));
  }

  Future<bool> ask(String t) async =>
      await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(content: Text(t), actions: [
                TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('لا', 'No'))),
                FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('نعم', 'Yes'))),
              ])) ??
      false;

  Future<String?> input(String title, String value) => showDialog<String>(
      context: context,
      builder: (c) {
        var v = value;
        return AlertDialog(
          title: Text(title),
          content: TextFormField(initialValue: value, autofocus: true, onChanged: (x) => v = x),
          actions: [FilledButton(onPressed: () => Navigator.pop(c, v.trim()), child: Text(tr('حفظ', 'Save')))],
        );
      });

  Future<T?> pick<T>(Map<T, String> items) => showModalBottomSheet<T>(
      context: context,
      showDragHandle: true,
      builder: (c) => ListView(shrinkWrap: true, children: [
            for (final e in items.entries) ListTile(title: Text(e.value), onTap: () => Navigator.pop(c, e.key)),
          ]));

  Future<bool> send(String cmd, [Map<String, String>? q]) async {
    try {
      held = false;
      await _manualOff();
      await api('set/$cmd', q);
      say(tr('الأمر وصل', 'Command sent'));
      return true;
    } catch (e) {
      say('${tr('فشل', 'Failed')}: $e');
      return false;
    }
  }

  Future<void> _poll() async {
    // المواعيد ممكن تكون اتغيرت من الخلفية
    await prefs?.reload();
    plans = jsonDecode(prefs?.getString('plans') ?? '[]');
    try {
      final s = await api('get/status');
      if (!mounted) return;
      final now = s['mode'] != 'ready';
      if (now && !busy) trail.clear();
      busy = now;
      setState(() => status = s);
      if (live) await _pose();
      if (before != null) {
        if (now) {
          moved = true;
        } else if (moved) {
          final old = before!;
          before = null;
          final fresh = (await _mapIds()).difference(old);
          if (fresh.isEmpty) {
            say(tr('مفيش خريطة جديدة', 'No new map found'));
          } else {
            final id = fresh.reduce(max);
            _setMap(id);
            if (await ask(tr('الاستكشاف خلص. أحفظ الخريطة على المكنسة؟', 'Exploration done. Save the map on the robot?'))) {
              await send('save_map', {'map_id': '$id'});
            }
            await load();
          }
        }
      }
    } catch (_) {
      if (mounted) setState(() => status = null);
    }
    if (mounted) poller = Timer(Duration(seconds: busy && live ? 1 : 3), _poll);
  }

  Future<void> _pose() async {
    try {
      final p = await api('get/rob_pose');
      final num? x = p['x1'] ?? p['x'], y = p['y1'] ?? p['y'];
      if (!mounted || x == null || y == null || p['valid'] == false) return;
      final int? id = p['map_id'];
      if (id != null && id != mapId) {
        if (!busy && (map['lines'] as List).isNotEmpty) return;
        _setMap(id);
        await load();
        if (!mounted || mapId != id) return;
      }
      setState(() {
        pose = Point<num>(x, y);
        if (busy) trail.add(pose!);
        if (trail.length > 1500) trail.removeAt(0);
      });
    } catch (_) {}
  }

  // ---------- المواعيد ----------
  Future<void> _savePlans() async => prefs?.setString('plans', jsonEncode(plans));

  Future<void> addPlan([int? area]) async {
    area ??= await pick<int>({
      -1: tr('الخريطة كلها', 'Whole map'),
      for (final a in map['areas'])
        if (a['area_state'] != 'blocking') a['id'] as int: roomName(a['id']),
    });
    if (area == null || !mounted) return;
    final now = DateTime.now();
    final d = await showDatePicker(context: context, initialDate: now, firstDate: now, lastDate: now.add(const Duration(days: 365)));
    if (d == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.now());
    if (t == null || !mounted) return;
    final at = DateTime(d.year, d.month, d.day, t.hour, t.minute);
    if (!at.isAfter(DateTime.now())) return say(tr('الميعاد ده فات', 'That time has passed'));
    final step = await pick<int>({0: tr('مرة واحدة', 'Once'), 1: tr('كل يوم', 'Daily'), 7: tr('كل أسبوع', 'Weekly')});
    if (step == null) return;
    final id = DateTime.now().millisecondsSinceEpoch % 100000000;
    setState(() => plans.add({
          'id': id,
          'map': mapId,
          'area': area == -1 ? null : area,
          'name': area == -1 ? null : roomName(area),
          'at': at.toIso8601String(),
          'repeat': step,
          'on': true,
        }));
    await _savePlans();
    final ok = await arm(id, at);
    say(ok ? tr('الميعاد اتحفظ وهيشتغل والتطبيق مقفول', 'Saved. It runs even when the app is closed') : tr('الموبايل رفض المنبه، راجع صلاحيات التطبيق', 'Alarm refused, check app permissions'));
  }

  Future<void> togglePlan(dynamic p, bool on) async {
    final at = DateTime.parse(p['at']);
    if (on && p['repeat'] == 0 && !at.isAfter(DateTime.now())) return say(tr('الميعاد فات، اعمل واحد جديد', 'Time passed, add a new one'));
    final next = on ? nextTime(at, p['repeat']) : at;
    setState(() {
      p['on'] = on;
      p['at'] = next.toIso8601String();
    });
    await _savePlans();
    on ? await arm(p['id'], next) : await AndroidAlarmManager.cancel(p['id']);
  }

  Future<void> removePlan(dynamic p) async {
    setState(() => plans.remove(p));
    await _savePlans();
    await AndroidAlarmManager.cancel(p['id']);
  }

  // ---------- الخرائط ----------
  Future<Set<int>> _mapIds() async => {for (final m in (await api('get/maps'))['maps'] as List) m['map_id'] as int};

  void _setMap(int id) {
    setState(() {
      mapId = id;
      room = null;
      cut = null;
      pose = null;
      trail.clear();
      map = saved['$id'] != null ? jsonDecode(jsonEncode(saved['$id'])) : emptyMap();
    });
    prefs?.setInt('mapId', id);
  }

  Future<void> load() async {
    final id = mapId;
    try {
      final f = await api('get/feature_map', {'map_id': '$id'});
      final a = await api('get/areas', {'map_id': '$id'});
      if (!mounted || id != mapId) return;
      final m = f['map'] ?? f;
      setState(() {
        map = {'lines': m['lines'] ?? [], 'areas': a['areas'] ?? [], 'dock': m['docking_pose'], 'names': map['names'] ?? {}};
        room = null;
        cut = null;
        for (final r in map['areas']) {
          try {
            final n = jsonDecode(r['area_meta_data'])['name'];
            if (n != null && '$n'.isNotEmpty) map['names'].putIfAbsent('${r['id']}', () => n);
          } catch (_) {}
        }
      });
      say(tr('الخريطة اتحملت', 'Map loaded'));
    } catch (e) {
      say('${tr('فشل التحميل', 'Load failed')}: $e');
    }
  }

  Future<void> saveLocal() async {
    if (!hasMap) return say(tr('مفيش خريطة', 'No map'));
    final name = await input(tr('اسم الخريطة', 'Map name'), saved['$mapId']?['title'] ?? tr('الشقة', 'Home'));
    if (name == null) return;
    setState(() {
      map['title'] = name;
      saved['$mapId'] = jsonDecode(jsonEncode(map));
    });
    await prefs?.setString('maps', jsonEncode(saved));
    say(tr('اتحفظت على الموبايل', 'Saved on phone'));
  }

  Future<void> deleteMap() async {
    final where = await pick<bool>({false: tr('مسح من الموبايل بس', 'Delete from phone only'), true: tr('مسح من المكنسة والموبايل', 'Delete from robot and phone')});
    if (where == null || !await ask(tr('متأكد إنك عاوز تمسح الخريطة؟', 'Delete this map?'))) return;
    if (where && !await send('delete_map', {'map_id': '$mapId'})) return;
    saved.remove('$mapId');
    for (final p in List.of(plans)) {
      if (p['map'] == mapId) await removePlan(p);
    }
    _setMap(mapId);
    await prefs?.setString('maps', jsonEncode(saved));
  }

  Future<void> robotMaps() async {
    try {
      final ids = await _mapIds();
      final id = await pick<int>({
        for (final i in {...ids, ...saved.keys.map(int.parse)}) i: '${tr('خريطة', 'Map')} $i ${saved['$i']?['title'] ?? ''}',
      });
      if (id == null) return;
      _setMap(id);
      if (ids.contains(id)) await load();
    } catch (e) {
      if (saved.isNotEmpty) _setMap(int.parse(saved.keys.last));
      say('${tr('مش متصل', 'Offline')}: $e');
    }
  }

  Future<void> explore() async {
    if (!await ask(tr('المكنسة هتلف البيت. تبدأ؟', 'The robot will explore your home. Start?'))) return;
    try {
      final ids = await _mapIds();
      moved = false;
      if (await send('explore')) before = ids;
    } catch (e) {
      say('${tr('فشل', 'Failed')}: $e');
    }
  }

  Future<void> clean() async {
    if (!await ask(room == null ? tr('تنظيف الخريطة كلها؟', 'Clean the whole map?') : '${tr('تنظيف', 'Clean')} ${roomName(room)}?')) return;
    await send('clean_map', {
      'map_id': '$mapId',
      if (room != null) 'area_ids': '$room',
      'cleaning_parameter_set': '$power',
      'cleaning_strategy_mode': '4',
    });
  }

  Future<void> rename() async {
    if (room == null) return say(tr('اختار غرفة', 'Select a room'));
    final n = await input(tr('اسم الغرفة', 'Room name'), map['names']['$room'] ?? '');
    if (n == null) return;
    setState(() => map['names']['$room'] = n);
    await saveLocal();
  }

  Future<void> tapMap(Point<int> p) async {
    if (cut != null) {
      setState(() => cut!.add(p));
      if (cut!.length < 2) return;
      final c = List.of(cut!);
      setState(() => cut = null);
      if (await ask(tr('تقسيم الغرفة على المكنسة؟', 'Split the room on the robot?')) &&
          await send('split_area', {'map_id': '$mapId', 'area_id': '$room', 'x1': '${c[0].x}', 'y1': '${c[0].y}', 'x2': '${c[1].x}', 'y2': '${c[1].y}'})) {
        await Future.delayed(const Duration(seconds: 2));
        await load();
      }
      return;
    }
    int? hit;
    for (final a in map['areas'] as List) {
      final pts = a['points'] as List;
      var inside = false;
      for (var i = 0, j = pts.length - 1; i < pts.length; j = i++) {
        final u = pts[i], v = pts[j];
        if ((u['y'] > p.y) != (v['y'] > p.y) && p.x < (v['x'] - u['x']) * (p.y - u['y']) / (v['y'] - u['y']) + u['x']) inside = !inside;
      }
      if (inside && a['area_state'] != 'blocking') hit = a['id'] as int;
    }
    setState(() => room = hit);
  }

  // ---------- تحكم يدوي ----------
  Future<void> press(String dir) async {
    final me = ++pressNo;
    held = true;
    idle?.cancel();
    try {
      if (!manual) {
        manual = true;
        await api('direct/enable', {'enabled': '1'});
      }
      while (held && me == pressNo) {
        await api('direct/$dir', dir.startsWith('turn') ? {'angle': '429', 'ang_speed': '10008'} : {'dist': '192', 'speed': '15360'});
        await Future.delayed(const Duration(milliseconds: 180));
      }
    } catch (e) {
      held = false;
      say('${tr('فشل', 'Failed')}: $e');
    }
  }

  void release() {
    held = false;
    idle?.cancel();
    idle = Timer(const Duration(seconds: 4), _manualOff);
  }

  Future<void> _manualOff() async {
    if (!manual) return;
    manual = false;
    try {
      await api('direct/enable', {'enabled': '0'});
    } catch (_) {}
  }

  // ---------- الواجهة ----------
  Widget panel(Widget child, [double pad = 14]) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(24),
          child: Padding(padding: EdgeInsets.all(pad), child: child)));

  Widget action(String label, IconData icon, VoidCallback f, [Color color = brand]) => InkWell(
      onTap: f,
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
          width: 78,
          child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                CircleAvatar(radius: 26, backgroundColor: color.withValues(alpha: .14), child: Icon(icon, color: color)),
                const SizedBox(height: 6),
                Text(label, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              ]))));

  Widget mapView({bool zoom = false}) => Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(color: dark.value ? const Color(0xFF18213A) : Colors.white, borderRadius: BorderRadius.circular(28)),
        child: !hasMap
            ? Center(child: Text(tr('مفيش خريطة. افتح الخرائط ودوس «تحميل»', 'No map. Open Maps and tap Load'), textAlign: TextAlign.center))
            : LayoutBuilder(builder: (c, box) {
                Widget draw(Offset? robotAt) {
                  final painter = MapPainter(map, room, cut, robotAt, trail, dark.value, roomName);
                  return GestureDetector(
                    onTapUp: (d) {
                      final p = painter.toRobot(d.localPosition, box.biggest);
                      if (p != null) tapMap(p);
                    },
                    child: CustomPaint(size: box.biggest, painter: painter),
                  );
                }

                // حركة ناعمة بين كل قراءة والتانية
                final body = pose == null
                    ? draw(null)
                    : TweenAnimationBuilder<Offset>(
                        tween: Tween(end: Offset(pose!.x.toDouble(), pose!.y.toDouble())),
                        duration: const Duration(milliseconds: 950),
                        builder: (_, o, __) => draw(o));
                return zoom ? InteractiveViewer(maxScale: 6, child: body) : body;
              }),
      );

  Widget homeTab() {
    final battery = status?['battery_level'];
    final color = status == null ? Colors.grey : busy ? mint : brand;
    return ListView(padding: const EdgeInsets.all(14), children: [
      panel(
          Row(children: [
            SizedBox(
                width: 68,
                height: 68,
                child: Stack(fit: StackFit.expand, children: [
                  CircularProgressIndicator(value: ((battery as num?) ?? 0) / 100, strokeWidth: 6, strokeCap: StrokeCap.round, color: color, backgroundColor: color.withValues(alpha: .15)),
                  Icon(status == null ? Icons.wifi_off : Icons.smart_toy_rounded, color: color, size: 32),
                ])),
            const SizedBox(width: 16),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(status == null ? tr('غير متصل', 'Offline') : busy ? tr('بتنضف دلوقتي', 'Cleaning') : tr('جاهزة', 'Ready'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
              if (battery != null) Text('${tr('البطارية', 'Battery')} $battery% (${status!['charging']})'),
            ])),
          ]),
          18),
      AspectRatio(aspectRatio: 1, child: mapView()),
      const SizedBox(height: 12),
      FilledButton.icon(
          onPressed: () {
            setState(() => room = null);
            clean();
          },
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(58)),
          icon: const Icon(Icons.auto_awesome),
          label: Text(tr('ابدأ التنظيف', 'Start cleaning'), style: const TextStyle(fontSize: 18))),
      const SizedBox(height: 12),
      panel(Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
        action(tr('إيقاف', 'Stop'), Icons.stop_rounded, () => send('stop'), danger),
        action(tr('استكمال', 'Resume'), Icons.play_arrow_rounded, () => send('continue'), mint),
        action(tr('الشاحن', 'Dock'), Icons.bolt_rounded, () => send('go_home')),
      ])),
    ]);
  }

  Widget mapTab() => Padding(
      padding: const EdgeInsets.all(14),
      child: Column(children: [
        Text(saved['$mapId']?['title'] ?? '${tr('خريطة', 'Map')} $mapId', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        Expanded(child: mapView(zoom: true)),
        const SizedBox(height: 8),
        if (cut != null) Text(tr('دوس نقطتين على طرفي خط التقسيم', 'Tap both ends of the split line')),
        if (room != null) Text(roomName(room), style: const TextStyle(fontWeight: FontWeight.bold)),
        panel(
            SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  action(tr('نظّف', 'Clean'), Icons.auto_awesome, clean, mint),
                  action(tr('جدولة', 'Schedule'), Icons.schedule, () => addPlan(room)),
                  action(tr('تحميل', 'Load'), Icons.download, load),
                  action(tr('خرايط المكنسة', 'Robot maps'), Icons.layers, robotMaps),
                  action(tr('خريطة جديدة', 'New map'), Icons.add_location_alt, explore),
                  action(tr('حفظ', 'Save'), Icons.save, saveLocal),
                  action(tr('تسمية', 'Rename'), Icons.edit, rename),
                  action(tr('تقسيم', 'Split'), Icons.content_cut, () => room == null ? say(tr('اختار غرفة', 'Select a room')) : setState(() => cut = [])),
                  action(tr('مسح', 'Delete'), Icons.delete, deleteMap, danger),
                ])),
            8),
      ]));

  Widget planTab() => ListView(padding: const EdgeInsets.all(14), children: [
        FilledButton.icon(onPressed: addPlan, style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)), icon: const Icon(Icons.add_alarm), label: Text(tr('ميعاد جديد', 'New schedule'))),
        Padding(
            padding: const EdgeInsets.all(10),
            child: Text(tr('بيشتغل والتطبيق مقفول. خلي الموبايل مفتوح على نفس الواي فاي، واستثني التطبيق من توفير البطارية.', 'Runs with the app closed. Keep the phone on, on the same Wi-Fi, and exclude the app from battery saving.'), textAlign: TextAlign.center)),
        if (plans.isEmpty) Padding(padding: const EdgeInsets.all(32), child: Text(tr('لسه مفيش مواعيد', 'No schedules yet'), textAlign: TextAlign.center)),
        for (final p in plans)
          panel(
              Row(children: [
                Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(TimeOfDay.fromDateTime(DateTime.parse(p['at'])).format(context), style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
                  Text(MaterialLocalizations.of(context).formatFullDate(DateTime.parse(p['at']))),
                  Text('${p['name'] ?? tr('الخريطة كلها', 'Whole map')}، ${{0: tr('مرة واحدة', 'Once'), 1: tr('يومي', 'Daily'), 7: tr('أسبوعي', 'Weekly')}[p['repeat']]}'),
                  if (p['last'] != null) Text(p['last'] == 'ok' ? tr('آخر مرة: اتنفذ', 'Last run: done') : tr('آخر مرة: فات الميعاد', 'Last run: missed'), style: TextStyle(color: p['last'] == 'ok' ? mint : danger)),
                ])),
                Switch(value: p['on'] == true, onChanged: (v) => togglePlan(p, v)),
                IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => removePlan(p)),
              ]),
              18),
      ]);

  Widget arrow(IconData icon, String dir) => Listener(
        onPointerDown: (_) => press(dir),
        onPointerUp: (_) => release(),
        onPointerCancel: (_) => release(),
        child: Container(
          margin: const EdgeInsets.all(8),
          width: 84,
          height: 84,
          decoration: const BoxDecoration(color: brand, shape: BoxShape.circle),
          child: Icon(icon, color: Colors.white, size: 38),
        ),
      );

  Widget manualTab() => Center(
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text(tr('اضغط مطوّلاً للتحريك', 'Press and hold to move')),
        const SizedBox(height: 20),
        Directionality(
            textDirection: TextDirection.ltr,
            child: Column(children: [
              arrow(Icons.arrow_upward, 'forward'),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [arrow(Icons.rotate_left, 'turn_left'), const SizedBox(width: 84), arrow(Icons.rotate_right, 'turn_right')]),
              arrow(Icons.arrow_downward, 'back'),
            ])),
      ]));

  Widget settingsTab() => ListView(padding: const EdgeInsets.all(14), children: [
        panel(
            ListTile(
                leading: const Icon(Icons.router),
                title: Text(tr('IP المكنسة', 'Robot IP')),
                subtitle: Text(ip),
                onTap: () async {
                  final v = await input('IP', ip);
                  if (v != null && v.isNotEmpty) {
                    setState(() => ip = v);
                    prefs?.setString('ip', v);
                  }
                }),
            4),
        panel(Column(children: [
          Text(tr('قوة الشفط', 'Suction power')),
          const SizedBox(height: 8),
          SegmentedButton<int>(
              segments: [ButtonSegment(value: 2, label: Text(tr('هادي', 'Quiet'))), ButtonSegment(value: 1, label: Text(tr('عادي', 'Normal'))), ButtonSegment(value: 3, label: Text(tr('قوي', 'Turbo')))],
              selected: {power},
              onSelectionChanged: (v) {
                setState(() => power = v.first);
                prefs?.setInt('power', power);
              }),
          const SizedBox(height: 16),
          SegmentedButton<String>(
              segments: const [ButtonSegment(value: 'ar', label: Text('العربية')), ButtonSegment(value: 'en', label: Text('English'))],
              selected: {lang.value},
              onSelectionChanged: (v) {
                setState(() => lang.value = v.first);
                prefs?.setString('lang', v.first);
              }),
        ])),
        panel(
            Column(children: [
              SwitchListTile(
                  title: Text(tr('متابعة الحركة Live', 'Live tracking')),
                  value: live,
                  onChanged: (v) {
                    setState(() => live = v);
                    prefs?.setBool('live', v);
                  }),
              SwitchListTile(
                  title: Text(tr('الوضع الليلي', 'Dark mode')),
                  value: dark.value,
                  onChanged: (v) {
                    setState(() => dark.value = v);
                    prefs?.setBool('dark', v);
                  }),
            ]),
            4),
      ]);

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('مكنستي', 'My Robot'), style: const TextStyle(fontWeight: FontWeight.w800)), backgroundColor: Colors.transparent),
        body: [homeTab, mapTab, planTab, manualTab, settingsTab][tab](),
        bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) {
              held = false;
              _manualOff();
              setState(() => tab = i);
            },
            destinations: [
              NavigationDestination(icon: const Icon(Icons.home_rounded), label: tr('الرئيسية', 'Home')),
              NavigationDestination(icon: const Icon(Icons.map_rounded), label: tr('الخرائط', 'Maps')),
              NavigationDestination(icon: const Icon(Icons.event), label: tr('المواعيد', 'Schedule')),
              NavigationDestination(icon: const Icon(Icons.gamepad_rounded), label: tr('تحكم', 'Control')),
              NavigationDestination(icon: const Icon(Icons.settings_rounded), label: tr('الإعدادات', 'Settings')),
            ]),
      );
}

class MapPainter extends CustomPainter {
  MapPainter(this.map, this.room, this.cut, this.robotAt, this.trail, this.night, this.nameOf);
  final Map<String, dynamic> map;
  final int? room;
  final List<Point<int>>? cut;
  final Offset? robotAt;
  final List<Point<num>> trail;
  final bool night;
  final String Function(dynamic) nameOf;

  // (minX, maxY, scale, left, top) والخريطة في النص
  (double, double, double, double, double)? _fit(Size size) {
    final pts = <Point<num>>[
      for (final a in map['areas'])
        for (final p in a['points']) Point<num>(p['x'], p['y']),
      for (final l in map['lines']) ...[Point<num>(l['x1'], l['y1']), Point<num>(l['x2'], l['y2'])],
    ];
    if (pts.isEmpty) return null;
    final xs = pts.map((p) => p.x.toDouble()), ys = pts.map((p) => p.y.toDouble());
    final minX = xs.reduce(min), maxX = xs.reduce(max), minY = ys.reduce(min), maxY = ys.reduce(max);
    final w = max(maxX - minX, 1.0), h = max(maxY - minY, 1.0);
    final s = min((size.width - 40) / w, (size.height - 40) / h);
    return (minX, maxY, s, (size.width - w * s) / 2, (size.height - h * s) / 2);
  }

  Point<int>? toRobot(Offset o, Size size) {
    final f = _fit(size);
    if (f == null) return null;
    return Point(((o.dx - f.$4) / f.$3 + f.$1).round(), (f.$2 - (o.dy - f.$5) / f.$3).round());
  }

  @override
  void paint(Canvas canvas, Size size) {
    final f = _fit(size);
    if (f == null) return;
    Offset at(num x, num y) => Offset(f.$4 + (x - f.$1) * f.$3, f.$5 + (f.$2 - y) * f.$3);
    const pastel = [Color(0xFF8FB4FF), Color(0xFF7FD8C4), Color(0xFFFFC98B), Color(0xFFC9ADF5), Color(0xFFFFA8B8), Color(0xFFA9D98A)];
    Paint line(Color c, double w) => Paint()
      ..color = c
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final areas = map['areas'] as List;
    final labels = <(String, Offset)>[];
    for (var i = 0; i < areas.length; i++) {
      final a = areas[i];
      final pts = [for (final p in a['points']) at(p['x'], p['y'])];
      if (pts.isEmpty) continue;
      final blocked = a['area_state'] == 'blocking', chosen = a['id'] == room;
      final c = blocked ? danger : pastel[i % pastel.length];
      final path = Path()..addPolygon(pts, true);
      canvas.drawPath(path, Paint()..color = c.withValues(alpha: chosen ? .9 : blocked ? .25 : night ? .35 : .5));
      canvas.drawPath(path, line(chosen ? brand : c, chosen ? 4 : 1.5));
      if (!blocked) labels.add((nameOf(a['id']), pts.reduce((u, v) => u + v) / pts.length.toDouble()));
    }
    final wall = line(night ? const Color(0xFFDCE3F5) : const Color(0xFF29324D), 3);
    for (final l in map['lines']) {
      canvas.drawLine(at(l['x1'], l['y1']), at(l['x2'], l['y2']), wall);
    }

    // المسار: شريط عريض للمساحة اللي اتنضفت وخط رفيع فوقه
    final robotPos = robotAt == null ? null : at(robotAt!.dx, robotAt!.dy);
    if (trail.length > 1) {
      final path = Path();
      final first = at(trail.first.x, trail.first.y);
      path.moveTo(first.dx, first.dy);
      for (var i = 1; i < trail.length - 1; i++) {
        final a = at(trail[i].x, trail[i].y), b = at(trail[i + 1].x, trail[i + 1].y);
        final m = (a + b) / 2;
        path.quadraticBezierTo(a.dx, a.dy, m.dx, m.dy);
      }
      if (robotPos != null) path.lineTo(robotPos.dx, robotPos.dy);
      canvas.drawPath(path, line(mint.withValues(alpha: .25), 14));
      canvas.drawPath(path, line(mint, 2));
    }

    for (final (text, center) in labels) {
      final t = TextPainter(
          text: TextSpan(text: text, style: const TextStyle(color: Color(0xFF14213D), fontSize: 12, fontWeight: FontWeight.w700)),
          textDirection: lang.value == 'ar' ? TextDirection.rtl : TextDirection.ltr)
        ..layout();
      final box = Rect.fromCenter(center: center, width: t.width + 16, height: t.height + 8);
      canvas.drawRRect(RRect.fromRectAndRadius(box, const Radius.circular(20)), Paint()..color = Colors.white.withValues(alpha: .9));
      t.paint(canvas, center - Offset(t.width / 2, t.height / 2));
    }

    final dock = map['dock'];
    if (dock != null) {
      final d = at(dock['x'], dock['y']);
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: d, width: 20, height: 20), const Radius.circular(6)), Paint()..color = mint);
      canvas.drawPath(Path()..addPolygon([d + const Offset(2, -7), d + const Offset(-4, 1), d + const Offset(0, 1), d + const Offset(-2, 7), d + const Offset(4, -1), d + const Offset(0, -1)], true), Paint()..color = Colors.white);
    }

    if (robotPos != null) {
      canvas.drawCircle(robotPos, 22, Paint()..color = brand.withValues(alpha: .18));
      canvas.drawCircle(robotPos, 12, Paint()..color = Colors.white);
      canvas.drawCircle(robotPos, 12, line(brand, 4));
      canvas.drawCircle(robotPos, 4, Paint()..color = brand);
    }
    for (final p in cut ?? <Point<int>>[]) {
      canvas.drawCircle(at(p.x, p.y), 7, Paint()..color = danger);
    }
  }

  @override
  bool shouldRepaint(MapPainter old) => true;
}
