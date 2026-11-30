import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// The EKG-Holter the app is paired with.
///
/// [id] is the BLE device id: the MAC address on Android, a per-phone UUID on
/// iOS. [name] is the advertised name, e.g. "EKG-Holter-A1B2".
class KnownDevice {
  final String id;
  final String name;

  const KnownDevice({required this.id, required this.name});

  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  static KnownDevice? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    if (id is! String || id.isEmpty) return null;
    return KnownDevice(id: id, name: name is String ? name : id);
  }
}

/// Persists the remembered device in a small JSON file, so the app reconnects
/// to the same EKG-Holter after a restart instead of the first one it finds.
class KnownDeviceStore {
  static const _fileName = 'known_ble_device.json';

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  Future<KnownDevice?> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return null;
      return KnownDevice.fromJson(jsonDecode(await file.readAsString()));
    } catch (_) {
      return null; // unreadable file → treat as "no device remembered"
    }
  }

  Future<void> save(KnownDevice device) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(device.toJson()));
  }

  Future<void> clear() async {
    try {
      final file = await _file();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
