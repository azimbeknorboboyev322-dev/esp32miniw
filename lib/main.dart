import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// ESP32 dagi kod bilan bir xil UUID lar (Nordic UART Service)
final Guid kServiceUuid = Guid('6E400001-B5A3-F393-E0A9-E50E24DCCA9E');
final Guid kTxUuid = Guid('6E400003-B5A3-F393-E0A9-E50E24DCCA9E');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

/// SQLite baza bilan ishlash
class Db {
  static Database? _db;

  static Future<Database> get() async {
    if (_db != null) return _db!;
    _db = await openDatabase(
      p.join(await getDatabasesPath(), 'esp32.db'),
      version: 1,
      onCreate: (db, v) => db.execute(
        'CREATE TABLE readings('
        'id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'time TEXT NOT NULL, '
        'data TEXT NOT NULL)',
      ),
    );
    return _db!;
  }

  static Future<void> insert(String json) async {
    final db = await get();
    await db.insert('readings', {
      'time': DateTime.now().toIso8601String(),
      'data': json,
    });
  }

  static Future<List<Map<String, Object?>>> latest({int limit = 200}) async {
    final db = await get();
    return db.query('readings', orderBy: 'id DESC', limit: limit);
  }

  static Future<int> count() async {
    final db = await get();
    return Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM readings')) ??
        0;
  }

  static Future<void> clear() async {
    final db = await get();
    await db.delete('readings');
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ESP32 Logger',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<ScanResult> _results = [];
  bool _scanning = false;
  BluetoothDevice? _device;
  String _status = 'Ulanmagan';
  String _buffer = '';
  int _total = 0;
  List<Map<String, Object?>> _rows = [];

  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<bool>? _isScanningSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  @override
  void initState() {
    super.initState();
    _scanSub = FlutterBluePlus.scanResults.listen((list) {
      if (!mounted) return;
      setState(() {
        _results = list
            .where((r) =>
                r.device.platformName.isNotEmpty ||
                r.advertisementData.advName.isNotEmpty)
            .toList();
      });
    });
    _isScanningSub = FlutterBluePlus.isScanning.listen((v) {
      if (mounted) setState(() => _scanning = v);
    });
    _reload();
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _isScanningSub?.cancel();
    _connSub?.cancel();
    super.dispose();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  String _nameOf(ScanResult r) => r.device.platformName.isNotEmpty
      ? r.device.platformName
      : r.advertisementData.advName;

  Future<void> _reload() async {
    final rows = await Db.latest();
    final total = await Db.count();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _total = total;
    });
  }

  Future<void> _scan() async {
    try {
      if (await FlutterBluePlus.isSupported == false) {
        _snack('Bu telefonda Bluetooth LE yo\'q');
        return;
      }
      final state = await FlutterBluePlus.adapterState
          .where((s) => s != BluetoothAdapterState.unknown)
          .first
          .timeout(const Duration(seconds: 3),
              onTimeout: () => BluetoothAdapterState.unknown);
      if (state != BluetoothAdapterState.on) {
        await FlutterBluePlus.turnOn();
      }
      setState(() => _results = []);
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
    } catch (e) {
      _snack('Qidirishda xato: $e');
    }
  }

  Future<void> _connect(ScanResult r) async {
    final d = r.device;
    await FlutterBluePlus.stopScan();
    setState(() => _status = 'Ulanmoqda: ${_nameOf(r)} ...');
    try {
      await d.connect(timeout: const Duration(seconds: 15), autoConnect: false);

      await _connSub?.cancel();
      _connSub = d.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected && mounted) {
          setState(() {
            _status = 'Aloqa uzildi';
            _device = null;
          });
        }
      });

      final services = await d.discoverServices();
      BluetoothCharacteristic? tx;
      for (final s in services) {
        for (final c in s.characteristics) {
          if (c.uuid == kTxUuid) tx = c;
        }
      }
      // Topilmasa: birinchi "notify" xususiyatini olamiz
      if (tx == null) {
        for (final s in services) {
          for (final c in s.characteristics) {
            if (tx == null && c.properties.notify) tx = c;
          }
        }
      }
      if (tx == null) {
        throw 'Qurilmada ma\'lumot yuboradigan (notify) xususiyat topilmadi';
      }

      final sub = tx.onValueReceived.listen(_onData);
      d.cancelWhenDisconnected(sub);
      await tx.setNotifyValue(true);

      _buffer = '';
      setState(() {
        _device = d;
        _status = 'Ulandi: ${_nameOf(r)}';
      });
    } catch (e) {
      setState(() => _status = 'Ulanishda xato');
      _snack('Xato: $e');
      try {
        await d.disconnect();
      } catch (_) {}
    }
  }

  Future<void> _disconnect() async {
    await _device?.disconnect();
    setState(() {
      _device = null;
      _status = 'Ulanmagan';
    });
  }

  /// ESP32 har bir JSON ni "\n" bilan tugatadi. Bo'laklarni yig'ib,
  /// to'liq qatorni bazaga yozamiz.
  void _onData(List<int> bytes) {
    _buffer += utf8.decode(bytes, allowMalformed: true);
    int i;
    var saved = false;
    while ((i = _buffer.indexOf('\n')) >= 0) {
      final line = _buffer.substring(0, i).trim();
      _buffer = _buffer.substring(i + 1);
      if (line.isEmpty) continue;
      try {
        jsonDecode(line); // to'g'ri JSON ekanini tekshirish
        Db.insert(line);
        saved = true;
      } catch (_) {
        // noto'g'ri JSON - tashlab yuboramiz
      }
    }
    if (_buffer.length > 4096) _buffer = '';
    if (saved) {
      Future.delayed(const Duration(milliseconds: 100), _reload);
    }
  }

  Future<void> _confirmClear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Hammasini o\'chirish'),
        content: const Text('Bazadagi barcha yozuvlar o\'chiriladi. Davom etasizmi?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Yo\'q')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Ha, o\'chir')),
        ],
      ),
    );
    if (ok == true) {
      await Db.clear();
      await _reload();
    }
  }

  String _pretty(String json) {
    try {
      final v = jsonDecode(json);
      if (v is Map) {
        return v.entries.map((e) => '${e.key}: ${e.value}').join('   ');
      }
      return json;
    } catch (_) {
      return json;
    }
  }

  String _time(String iso) {
    final t = DateTime.tryParse(iso);
    if (t == null) return iso;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.day)}.${two(t.month)}.${t.year}  '
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final connected = _device != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('ESP32 Logger'),
        actions: [
          IconButton(
            tooltip: 'Hammasini o\'chirish',
            icon: const Icon(Icons.delete_outline),
            onPressed: _total == 0 ? null : _confirmClear,
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Card(
            margin: const EdgeInsets.all(12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Icon(
                    connected
                        ? Icons.bluetooth_connected
                        : Icons.bluetooth_disabled,
                    color: connected ? Colors.teal : Colors.grey,
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(_status)),
                  if (connected)
                    OutlinedButton(
                        onPressed: _disconnect, child: const Text('Uzish'))
                  else
                    FilledButton.icon(
                      onPressed: _scanning ? null : _scan,
                      icon: const Icon(Icons.search),
                      label: Text(_scanning ? 'Qidirilmoqda...' : 'Qidirish'),
                    ),
                ],
              ),
            ),
          ),
          if (!connected && _results.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Text('Topilgan qurilmalar (ulanish uchun bosing):'),
            ),
            SizedBox(
              height: 160,
              child: ListView(
                children: _results
                    .map((r) => ListTile(
                          leading: const Icon(Icons.memory),
                          title: Text(_nameOf(r)),
                          subtitle: Text(r.device.remoteId.str),
                          trailing: Text('${r.rssi} dBm'),
                          onTap: () => _connect(r),
                        ))
                    .toList(),
              ),
            ),
            const Divider(),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text('Saqlangan yozuvlar: $_total ta',
                style: Theme.of(context).textTheme.titleMedium),
          ),
          Expanded(
            child: _rows.isEmpty
                ? const Center(child: Text('Hozircha ma\'lumot yo\'q'))
                : ListView.separated(
                    itemCount: _rows.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final r = _rows[i];
                      return ListTile(
                        dense: true,
                        title: Text(_pretty(r['data'] as String)),
                        subtitle: Text(_time(r['time'] as String)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
