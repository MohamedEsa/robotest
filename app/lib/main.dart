import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

final dark = ValueNotifier<bool>(false);

void main() => runApp(ValueListenableBuilder<bool>(
      valueListenable: dark,
      builder: (_, d, __) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF00796B), brightness: d ? Brightness.dark : Brightness.light,
            filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(minimumSize: const Size(110, 48), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))))),
        builder: (_, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
        home: const Home(),
      ),
    ));

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  String ip = '192.168.1.51';
  int mapId = 10;
  Map<String, dynamic> map = {'lines': [], 'areas': [], 'dock': null, 'names': {}};
  Map<String, dynamic> saved = {};
  Map<String, dynamic>? status;
  int? room;
  List<Point<int>>? cut;
  Set<int>? before;
  bool moved = false, held = false, manual = false;
  int pressNo = 0;
  Timer? poller, idle;
  SharedPreferences? prefs;
  int tab = 0, power = 1;
  bool live = true, busy = false;
  Point<num>? pose;
  final List<Point<num>> trail = [];
  List<dynamic> plans = [], tasks = [];
  static const week = {6: 'السبت', 7: 'الأحد', 1: 'الاتنين', 2: 'التلات', 3: 'الأربع', 4: 'الخميس', 5: 'الجمعة'};

  // ---------- مواعيد متخزنة جوه المكنسة ----------
  Future<void> loadTasks() async {
    try {
      final r = await api('get/schedule');
      if (mounted) setState(() => tasks = r['schedule'] ?? []);
    } catch (e) {
      say('مش عارف أقرا مواعيد المكنسة: $e');
    }
  }

  Future<void> toggleTask(dynamic t, bool on) async {
    if (!await send('modify_scheduled_task', {'task_id': '${t['task_id']}', 'enabled': on ? '1' : '0'})) return;
    await Future.delayed(const Duration(seconds: 2));
    await loadTasks();
  }

  Future<void> removeTask(dynamic t) async {
    if (!await ask('تمسح الميعاد من المكنسة؟')) return;
    await send('delete_scheduled_task', {'task_id': '${t['task_id']}'});
    await Future.delayed(const Duration(seconds: 2));
    await loadTasks();
    if (tasks.any((x) => x['task_id'] == t['task_id'])) say('المكنسة ممسحتوش، تقدر توقفه من الزرار');
  }

  Future<void> editTask([dynamic old]) async {
    final area = await pick<int>({
      -1: 'الخريطة كلها',
      for (final a in map['areas'])
        if (a['area_state'] != 'blocking') a['id'] as int: map['names']['${a['id']}'] ?? 'غرفة ${a['id']}',
    });
    if (area == null || !mounted) return;
    final time = await showTimePicker(
        context: context,
        initialTime: old == null ? TimeOfDay.now() : TimeOfDay(hour: old['time']['hour'], minute: old['time']['min']));
    if (time == null || !mounted) return;
    final days = <int>{...List<int>.from(old?['time']['days_of_week'] ?? week.keys)};
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => StatefulBuilder(
            builder: (c, set) => AlertDialog(
                  title: const Text('أيام التنظيف'),
                  content: Wrap(spacing: 6, children: [
                    for (final d in week.entries)
                      FilterChip(
                          label: Text(d.value),
                          selected: days.contains(d.key),
                          onSelected: (v) => set(() => v ? days.add(d.key) : days.remove(d.key))),
                  ]),
                  actions: [FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('حفظ'))],
                )));
    if (ok != true || days.isEmpty) return;
    await loadTasks();
    final before = {for (final t in tasks) t['task_id']};
    final sent = await send('add_scheduled_task', {
      'map_id': '$mapId',
      'days_of_week': (days.toList()..sort()).join(','),
      'hour': '${time.hour}',
      'min': '${time.minute}',
      'sec': '0',
      'enabled': '1',
      'cleaning_parameter_set': '$power',
      'cleaning_mode': area == -1 ? '1' : '2',
      if (area != -1) 'parameters': '$area',
    });
    if (!sent) return;
    await Future.delayed(const Duration(seconds: 2));
    await loadTasks();
    // نتأكد إن المكنسة حفظت الميعاد صح قبل ما نمسح القديم
    final saved_ = tasks.any((t) =>
        !before.contains(t['task_id']) &&
        t['time']['hour'] == time.hour &&
        t['time']['min'] == time.minute &&
        (t['time']['days_of_week'] as List).toSet().containsAll(days) &&
        (t['time']['days_of_week'] as List).length == days.length);
    if (!saved_) return say('المكنسة محفظتش الميعاد زي ما طلبت، راجع القايمة');
    if (old != null) await removeTask(old);
    say('الميعاد اتحفظ جوه المكنسة');
  }
  late final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 4)
    // نقبل شهادة الروبوت فقط
    ..badCertificateCallback = (cert, host, port) => host == ip;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SharedPreferences.getInstance().then((p) {
      if (!mounted) return;
      setState(() {
        prefs = p;
        ip = p.getString('ip') ?? ip;
        mapId = p.getInt('mapId') ?? mapId;
        saved = jsonDecode(p.getString('maps') ?? '{}');
        power = p.getInt('power') ?? 1;
        live = p.getBool('live') ?? true;
        dark.value = p.getBool('dark') ?? false;
        plans = jsonDecode(p.getString('plans') ?? '[]');
        if (saved['$mapId'] != null) map = jsonDecode(jsonEncode(saved['$mapId']));
      });
    });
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

  Future<Map<String, dynamic>> api(String path, [Map<String, String>? q]) async {
    Future<Map<String, dynamic>> run() async {
      final req = await client.getUrl(Uri.https(ip, '/$path', q));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      return body.trim().isEmpty ? <String, dynamic>{} : jsonDecode(body) as Map<String, dynamic>;
    }

    return run().timeout(const Duration(seconds: 6));
  }

  void say(String t) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(t)));
  }

  Future<bool> ask(String t) async =>
      await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(content: Text(t), actions: [
                TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('لا')),
                FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('نعم')),
              ])) ??
      false;

  Future<String?> input(String title, String value) => showDialog<String>(
      context: context,
      builder: (c) {
        var v = value;
        return AlertDialog(
          title: Text(title),
          content: TextFormField(initialValue: value, autofocus: true, onChanged: (x) => v = x),
          actions: [FilledButton(onPressed: () => Navigator.pop(c, v.trim()), child: const Text('حفظ'))],
        );
      });

  Future<bool> send(String cmd, [Map<String, String>? q]) async {
    try {
      held = false;
      await _manualOff();
      final r = await api('set/$cmd', q);
      say('الأمر وصل (${r['cmd_id'] ?? '-'})');
      return true;
    } catch (e) {
      say('فشل: $e');
      return false;
    }
  }

  Future<void> _poll() async {
    try {
      final s = await api('get/status');
      if (!mounted) return;
      final now = s['mode'] != 'ready';
      if (now && !busy) trail.clear();
      busy = now;
      setState(() => status = s);
      if (live) await _pose();
      if (before != null) {
        if (s['mode'] != 'ready') {
          moved = true;
        } else if (moved) {
          final old = before!;
          before = null;
          final fresh = (await _mapIds()).difference(old);
          if (fresh.isEmpty) {
            say('مفيش خريطة جديدة ظاهرة');
          } else {
            final id = fresh.reduce(max);
            _setMap(id);
            if (await ask('الاستكشاف خلص. أحفظ الخريطة $id على الروبوت؟')) {
              await send('save_map', {'map_id': '$id'});
            }
            await load();
          }
        }
      }
    } catch (_) {
      if (mounted) setState(() => status = null);
    }
    if (mounted) await _tick();
    if (mounted) poller = Timer(Duration(seconds: busy && live ? 1 : 3), _poll);
  }

  Future<void> _pose() async {
    try {
      final p = await api('get/rob_pose');
      final num? x = p['x1'] ?? p['x'], y = p['y1'] ?? p['y'];
      if (!mounted || x == null || y == null || p['valid'] == false) return;
      final int? id = p['map_id'];
      if (id != null && id != mapId) {
        // نحوّل لخريطة المكنسة لو شغالة أو مفيش خريطة معروضة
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

  Future<void> _tick() async {
    final now = DateTime.now();
    for (final p in List.of(plans)) {
      final at = DateTime.parse(p['at']);
      if (p['on'] != true || at.isAfter(now)) continue;
      final late = now.difference(at).inMinutes >= 10;
      // لو المكنسة مشغولة أو مش متصلة نستنى لحد 10 دقايق
      if (!late && (status == null || busy)) continue;
      var ok = false;
      if (!late) {
        ok = await send('clean_map', {
          'map_id': '${p['map']}',
          if (p['area'] != null) 'area_ids': '${p['area']}',
          'cleaning_parameter_set': '$power',
          'cleaning_strategy_mode': '4',
        });
        if (!ok) continue;
        busy = true;
      }
      final step = p['repeat'] as int;
      var next = at;
      while (step > 0 && !next.isAfter(now)) {
        next = DateTime(next.year, next.month, next.day + step, next.hour, next.minute);
      }
      if (!mounted) return;
      setState(() {
        p['last'] = ok ? 'اتنفذ' : 'فات الميعاد';
        p['at'] = next.toIso8601String();
        if (step == 0) p['on'] = false;
      });
      await _savePlans();
    }
  }

  Future<T?> pick<T>(Map<T, String> items) => showModalBottomSheet<T>(
      context: context,
      builder: (c) => ListView(shrinkWrap: true, children: [
            for (final e in items.entries) ListTile(title: Text(e.value), onTap: () => Navigator.pop(c, e.key)),
          ]));

  Future<void> addPlan([int? area]) async {
    if (area == null) {
      final a = await pick<int>({
        -1: 'الخريطة كلها',
        for (final a in map['areas'])
          if (a['area_state'] != 'blocking') a['id'] as int: map['names']['${a['id']}'] ?? 'غرفة ${a['id']}',
      });
      if (a == null) return;
      area = a;
    }
    if (!mounted) return;
    final now = DateTime.now();
    final d = await showDatePicker(context: context, initialDate: now, firstDate: now, lastDate: now.add(const Duration(days: 365)));
    if (d == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.now());
    if (t == null || !mounted) return;
    final at = DateTime(d.year, d.month, d.day, t.hour, t.minute);
    if (at.isBefore(DateTime.now())) return say('الميعاد ده فات');
    final step = await pick<int>({0: 'مرة واحدة', 1: 'كل يوم', 7: 'كل أسبوع'});
    if (step == null) return;
    setState(() => plans.add({
          'map': mapId,
          'area': area == -1 ? null : area,
          'name': area == -1 ? 'الخريطة كلها' : map['names']['$area'] ?? 'غرفة $area',
          'at': at.toIso8601String(),
          'repeat': step,
          'on': true,
        }));
    await _savePlans();
    say('الميعاد اتحفظ');
  }

  Future<void> deleteMap() async {
    final where = await pick<bool>({false: 'مسح من الموبايل بس', true: 'مسح من المكنسة والموبايل'});
    if (where == null || !await ask('متأكد إنك عاوز تمسح خريطة $mapId؟')) return;
    if (where && !await send('delete_map', {'map_id': '$mapId'})) return;
    saved.remove('$mapId');
    plans.removeWhere((p) => p['map'] == mapId);
    _setMap(mapId);
    await prefs?.setString('maps', jsonEncode(saved));
    await _savePlans();
  }

  Future<Set<int>> _mapIds() async =>
      {for (final m in (await api('get/maps'))['maps'] as List) m['map_id'] as int};

  Future<void> explore() async {
    if (!await ask('الروبوت هيلف البيت. تبدأ؟')) return;
    try {
      final ids = await _mapIds();
      moved = false;
      if (await send('explore')) before = ids;
    } catch (e) {
      say('فشل: $e');
    }
  }

  void _setMap(int id) {
    setState(() {
      mapId = id;
      room = null;
      cut = null;
      pose = null;
      trail.clear();
      map = saved['$id'] != null
          ? jsonDecode(jsonEncode(saved['$id']))
          : {'lines': [], 'areas': [], 'dock': null, 'names': {}};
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
      });
      for (final r in map['areas']) {
        try {
          final n = jsonDecode(r['area_meta_data'])['name'];
          if (n != null && '$n'.isNotEmpty) map['names'].putIfAbsent('${r['id']}', () => n);
        } catch (_) {}
      }
      setState(() {});
      say('الخريطة اتحملت');
    } catch (e) {
      say('فشل التحميل: $e');
    }
  }

  Future<void> saveLocal() async {
    if ((map['lines'] as List).isEmpty && (map['areas'] as List).isEmpty) return say('مفيش خريطة');
    final name = await input('اسم الخريطة', saved['$mapId']?['title'] ?? 'الشقة');
    if (name == null) return;
    setState(() {
      map['title'] = name;
      saved['$mapId'] = jsonDecode(jsonEncode(map));
    });
    await prefs?.setString('maps', jsonEncode(saved));
    say('اتحفظت على الموبايل');
  }

  Future<void> clean() async {
    if (!await ask(room == null ? 'تنظيف الخريطة كلها؟' : 'تنظيف الغرفة المختارة؟')) return;
    await send('clean_map', {
      'map_id': '$mapId',
      if (room != null) 'area_ids': '$room',
      'cleaning_parameter_set': '$power',
      'cleaning_strategy_mode': '4',
    });
  }

  Future<void> tapMap(Point<int> p) async {
    if (cut != null) {
      setState(() => cut!.add(p));
      if (cut!.length < 2) return;
      final c = List.of(cut!);
      setState(() => cut = null);
      if (await ask('تقسيم الغرفة على الروبوت؟') &&
          await send('split_area', {
            'map_id': '$mapId', 'area_id': '$room',
            'x1': '${c[0].x}', 'y1': '${c[0].y}', 'x2': '${c[1].x}', 'y2': '${c[1].y}',
          })) {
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
        if ((u['y'] > p.y) != (v['y'] > p.y) &&
            p.x < (v['x'] - u['x']) * (p.y - u['y']) / (v['y'] - u['y']) + u['x']) {
          inside = !inside;
        }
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
        await api('direct/$dir', dir.startsWith('turn')
            ? {'angle': '429', 'ang_speed': '10008'}
            : {'dist': '192', 'speed': '15360'});
        await Future.delayed(const Duration(milliseconds: 180));
      }
    } catch (e) {
      held = false;
      say('فشل: $e');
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

  Widget arrow(IconData icon, String dir) => Listener(
        onPointerDown: (_) => press(dir),
        onPointerUp: (_) => release(),
        onPointerCancel: (_) => release(),
        child: Container(
          margin: const EdgeInsets.all(6), width: 70, height: 70,
          decoration: BoxDecoration(color: Colors.blue, borderRadius: BorderRadius.circular(18)),
          child: Icon(icon, color: Colors.white, size: 34),
        ),
      );

  Widget card(List<Widget> c) => Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: Padding(padding: const EdgeInsets.all(16), child: Column(children: c)));
  Widget btn(String t, IconData i, VoidCallback f, [Color? color]) => FilledButton.icon(
      onPressed: f, icon: Icon(i), label: Text(t), style: FilledButton.styleFrom(backgroundColor: color));

  Widget wrap(List<Widget> c) => Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: c);

  Widget mapView() => card([
        Text(saved['$mapId']?['title'] ?? 'خريطة $mapId', style: Theme.of(context).textTheme.titleLarge),
        AspectRatio(
          aspectRatio: 1,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(color: const Color(0xFFF4F6F8), borderRadius: BorderRadius.circular(16)),
            child: (map['lines'] as List).isEmpty && (map['areas'] as List).isEmpty
                ? const Center(child: Text('مفيش خريطة، دوس «تحميل»', style: TextStyle(color: Colors.black54)))
                : LayoutBuilder(builder: (c, box) {
                    final painter = MapPainter(map, room, cut, pose, trail);
                    return GestureDetector(
                      onTapUp: (d) {
                        final p = painter.toRobot(d.localPosition, box.biggest);
                        if (p != null) tapMap(p);
                      },
                      child: CustomPaint(size: box.biggest, painter: painter),
                    );
                  }),
          ),
        ),
      ]);

  List<Widget> homeTab() {
    final battery = status?['battery_level'];
    final level = (battery as num?)?.toDouble() ?? 0;
    return [
      Container(
        margin: const EdgeInsets.only(bottom: 16),
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
            gradient: const LinearGradient(colors: [Color(0xFF004D40), Color(0xFF26A69A)]),
            borderRadius: BorderRadius.circular(32)),
        child: Column(children: [
          Stack(alignment: Alignment.center, children: [
            SizedBox(width: 140, height: 140, child: CircularProgressIndicator(value: level / 100, strokeWidth: 10, color: Colors.white, backgroundColor: Colors.white24)),
            Icon(status == null ? Icons.wifi_off : Icons.smart_toy, size: 64, color: Colors.white),
          ]),
          const SizedBox(height: 16),
          Text(status == null ? 'غير متصل' : busy ? 'بتنضف دلوقتي' : 'جاهزة', style: const TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.bold)),
          if (battery != null) Text('البطارية $battery%  •  ${status!['charging']}', style: const TextStyle(color: Colors.white70)),
        ]),
      ),
      wrap([
        btn('نظّف الكل', Icons.cleaning_services, () {
          setState(() => room = null);
          clean();
        }),
        btn('إيقاف', Icons.stop, () => send('stop'), Colors.red),
        btn('استكمال', Icons.play_arrow, () => send('continue')),
        btn('الشاحن', Icons.home, () => send('go_home')),
      ]),
      mapView(),
    ];
  }

  List<Widget> mapTab() => [
        mapView(),
        if (cut != null) const Text('دوس نقطتين على طرفي خط التقسيم', textAlign: TextAlign.center),
        wrap([
          btn('خريطة جديدة', Icons.add, explore),
          btn('تحميل', Icons.download, load),
          btn('حفظ', Icons.save, saveLocal),
          btn('مسح', Icons.delete, deleteMap, Colors.red),
          btn('خرايط الروبوت', Icons.map, () async {
              try {
                final ids = await _mapIds();
                if (!context.mounted) return;
                final id = await showModalBottomSheet<int>(
                    context: context,
                    builder: (c) => ListView(children: [
                          for (final i in {...ids, ...saved.keys.map(int.parse)})
                            ListTile(
                                title: Text('خريطة $i ${saved['$i']?['title'] ?? ''}'),
                                onTap: () => Navigator.pop(c, i)),
                        ]));
                if (id != null) {
                  _setMap(id);
                  if (ids.contains(id)) await load();
                }
              } catch (e) {
                // الروبوت مقفول: اعرض المحفوظ على الموبايل
                if (saved.isNotEmpty) _setMap(int.parse(saved.keys.last));
                say('مش متصل: $e');
              }
            }),
          btn(room == null ? 'نظّف الكل' : 'نظّف الغرفة', Icons.cleaning_services, clean),
          btn('جدولة', Icons.schedule, () => addPlan(room)),
          btn('تسمية', Icons.edit, () async {
            if (room == null) return say('اختار غرفة');
            final n = await input('اسم الغرفة', map['names']['$room'] ?? '');
            if (n != null) {
              setState(() => map['names']['$room'] = n);
              await saveLocal();
            }
          }),
          btn('تقسيم', Icons.content_cut, () => room == null ? say('اختار غرفة') : setState(() => cut = [])),
        ]),
      ];

  List<Widget> planTab() => [
        Text('مواعيد جوه المكنسة (تشتغل والتطبيق مقفول)', style: Theme.of(context).textTheme.titleMedium),
        wrap([btn('ميعاد جديد', Icons.add, editTask), btn('تحديث', Icons.refresh, loadTasks)]),
        for (final t in tasks)
          card([
            ListTile(
              title: Text(TimeOfDay(hour: t['time']['hour'], minute: t['time']['min']).format(context),
                  style: Theme.of(context).textTheme.headlineMedium),
              subtitle: Text('${(t['time']['days_of_week'] as List).map((d) => week[d]).join('، ')}\nخريطة ${t['task']['map_id']} • ${t['task']['cleaning_mode'] == 1 ? 'الكل' : 'غرف ${t['task']['parameters']}'}'),
              trailing: Switch(value: t['enabled'] == 1 || t['enabled'] == true, onChanged: (v) => toggleTask(t, v)),
            ),
            wrap([
              TextButton.icon(onPressed: () => editTask(t), icon: const Icon(Icons.edit), label: const Text('تغيير')),
              TextButton.icon(onPressed: () => removeTask(t), icon: const Icon(Icons.delete_outline), label: const Text('مسح')),
            ]),
          ]),
        const Divider(height: 32),
        const Text('ميعاد بتاريخ محدد (لازم التطبيق يبقى مفتوح)'),
        btn('ميعاد بتاريخ', Icons.event, addPlan),
        for (final p in plans)
          Card(
              child: ListTile(
            title: Text('${p['name']} • خريطة ${p['map']}'),
            subtitle: Text('${p['at'].substring(0, 16).replaceFirst('T', '  ')}  •  ${const {0: 'مرة', 1: 'يومي', 7: 'أسبوعي'}[p['repeat']]}  ${p['last'] ?? ''}'),
            leading: Switch(
                value: p['on'],
                onChanged: (v) {
                  if (v && p['repeat'] == 0 && DateTime.parse(p['at']).isBefore(DateTime.now())) return say('الميعاد فات، اعمل ميعاد جديد');
                  setState(() => p['on'] = v);
                  _savePlans();
                }),
            trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () {
                  setState(() => plans.remove(p));
                  _savePlans();
                }),
          )),
      ];

  List<Widget> settingsTab() => [
        Card(
            child: ListTile(
                leading: const Icon(Icons.router),
                title: const Text('IP المكنسة'),
                subtitle: Text(ip),
                onTap: () async {
                  final v = await input('IP المكنسة', ip);
                  if (v != null && v.isNotEmpty) {
                    setState(() => ip = v);
                    prefs?.setString('ip', v);
                  }
                })),
        card([
          const Text('قوة الشفط'),
          SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 2, label: Text('هادي')),
                ButtonSegment(value: 1, label: Text('عادي')),
                ButtonSegment(value: 3, label: Text('قوي')),
              ],
              selected: {power},
              onSelectionChanged: (v) {
                setState(() => power = v.first);
                prefs?.setInt('power', power);
              }),
        ]),
        SwitchListTile(
            title: const Text('متابعة الحركة Live'),
            value: live,
            onChanged: (v) {
              setState(() => live = v);
              prefs?.setBool('live', v);
            }),
        SwitchListTile(
            title: const Text('الوضع الليلي'),
            value: dark.value,
            onChanged: (v) {
              setState(() => dark.value = v);
              prefs?.setBool('dark', v);
            }),
      ];

  List<Widget> manualTab() => [
        card([
          const Text('اضغط مطوّلاً للتحريك'),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Column(children: [
              arrow(Icons.arrow_upward, 'forward'),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                arrow(Icons.rotate_left, 'turn_left'),
                arrow(Icons.rotate_right, 'turn_right'),
              ]),
              arrow(Icons.arrow_downward, 'back'),
            ]),
          ),
        ]),
      ];

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('مكنستي'), centerTitle: true),
        body: ListView(
            key: ValueKey(tab),
            padding: const EdgeInsets.all(12),
            children: [homeTab, mapTab, planTab, manualTab, settingsTab][tab]()),
        bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) {
              held = false;
              _manualOff();
              setState(() => tab = i);
              if (i == 2) loadTasks();
            },
            destinations: const [
              NavigationDestination(icon: Icon(Icons.home), label: 'الرئيسية'),
              NavigationDestination(icon: Icon(Icons.map), label: 'الخرائط'),
              NavigationDestination(icon: Icon(Icons.event), label: 'المواعيد'),
              NavigationDestination(icon: Icon(Icons.gamepad), label: 'تحكم'),
              NavigationDestination(icon: Icon(Icons.settings), label: 'الإعدادات'),
            ]),
      );
}

class MapPainter extends CustomPainter {
  MapPainter(this.map, this.room, this.cut, this.pose, this.trail);
  final Point<num>? pose;
  final List<Point<num>> trail;
  final Map<String, dynamic> map;
  final int? room;
  final List<Point<int>>? cut;

  // (minX, maxY, scale)
  (double, double, double)? _fit(Size size) {
    final pts = <Point<num>>[
      for (final a in map['areas']) for (final p in a['points']) Point<num>(p['x'], p['y']),
      for (final l in map['lines']) ...[Point<num>(l['x1'], l['y1']), Point<num>(l['x2'], l['y2'])],
    ];
    if (pts.isEmpty) return null;
    final xs = pts.map((p) => p.x.toDouble()), ys = pts.map((p) => p.y.toDouble());
    final minX = xs.reduce(min), maxY = ys.reduce(max);
    final span = max(max(xs.reduce(max) - minX, maxY - ys.reduce(min)), 1.0);
    return (minX, maxY, (size.shortestSide - 24) / span);
  }

  Point<int>? toRobot(Offset o, Size size) {
    final f = _fit(size);
    if (f == null) return null;
    return Point(((o.dx - 12) / f.$3 + f.$1).round(), (f.$2 - (o.dy - 12) / f.$3).round());
  }

  @override
  void paint(Canvas canvas, Size size) {
    final f = _fit(size);
    if (f == null) return;
    Offset at(num x, num y) => Offset(12 + (x - f.$1) * f.$3, 12 + (f.$2 - y) * f.$3);
    for (final a in map['areas']) {
      final pts = [for (final p in a['points']) at(p['x'], p['y'])];
      final path = Path()..addPolygon(pts, true);
      canvas.drawPath(path, Paint()..color = a['id'] == room
          ? Colors.amber.shade300
          : a['area_state'] == 'blocking' ? Colors.red.shade200 : Colors.blue.shade100);
      final label = TextPainter(
          text: TextSpan(text: map['names']['${a['id']}'] ?? '${a['id']}', style: const TextStyle(color: Colors.black, fontSize: 16)),
          textDirection: TextDirection.rtl)
        ..layout();
      label.paint(canvas, pts.reduce((u, v) => u + v) / pts.length.toDouble() - Offset(label.width / 2, label.height / 2));
    }
    final wall = Paint()..color = Colors.black87..strokeWidth = 2;
    for (final l in map['lines']) {
      canvas.drawLine(at(l['x1'], l['y1']), at(l['x2'], l['y2']), wall);
    }
    final dock = map['dock'];
    if (dock != null) canvas.drawCircle(at(dock['x'], dock['y']), 7, Paint()..color = Colors.green);
    final path = Paint()..color = Colors.teal..strokeWidth = 3;
    for (var i = 1; i < trail.length; i++) {
      canvas.drawLine(at(trail[i - 1].x, trail[i - 1].y), at(trail[i].x, trail[i].y), path);
    }
    if (pose != null) {
      canvas.drawCircle(at(pose!.x, pose!.y), 11, Paint()..color = Colors.deepOrange);
      canvas.drawCircle(at(pose!.x, pose!.y), 4, Paint()..color = Colors.white);
    }
    for (final p in cut ?? <Point<int>>[]) {
      canvas.drawCircle(at(p.x, p.y), 6, Paint()..color = Colors.red);
    }
  }

  @override
  bool shouldRepaint(MapPainter old) => true;
}
