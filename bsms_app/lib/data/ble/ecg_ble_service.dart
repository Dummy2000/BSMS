import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'ecg_packet.dart';
import 'ecg_packet_parser.dart';
import 'ble_service.dart';
import 'ble_device_connector.dart';
import 'known_device_store.dart';

/// Connection state for the UI (finer than the bool [EcgBleService.connectionState]).
enum BleLinkState {
  /// Not connected and not trying to connect.
  idle,

  /// Scanning for the remembered device (user-initiated connect).
  searching,

  /// Device found, connection is being established.
  connecting,

  /// Connected and subscribed to ECG notifications.
  connected,

  /// Connection dropped unexpectedly — reconnecting automatically.
  reconnecting,
}

/// Service for handling ECG data via BLE from ESP32 device.
/// Manages the complete BLE pipeline: scan → connect → sync timestamp → subscribe → parse.
///
/// **Device binding:** the app connects only to the remembered device
/// ([KnownDeviceStore]); a new one is chosen via [scanForEcgDevices] +
/// [connectTo]. Every EKG-Holter advertises a unique name ("EKG-Holter-A1B2").
///
/// **Auto-reconnect:** once connected, an unexpected disconnect triggers a
/// reconnect to the same device (Android autoConnect: waits until it is back
/// in range). Only [stop] ends this. The ESP keeps recording to its SD card
/// across disconnects, so nothing is lost on the device side.
///
/// **BLE Protocol:**
/// - Timestamp sync: App sends current time (ms since epoch) as 8-byte little-endian int64
/// - Start command: 0x01 byte → ESP starts measuring + SD recording
/// - Standby command: 0x00 byte → ESP stops measuring + closes the SD file
/// - Data packets: 51-byte ECG packets received via notifications
class EcgBleService {
  /// Advertised names start with this ("EKG-Holter-XXXX", XXXX = end of the
  /// Bluetooth MAC). Older firmware advertised plain "EKG-Holter".
  static const String deviceNamePrefix = 'EKG-Holter';
  static const String serviceUuid = '4fafc201-1fb5-459e-8fcc-c5c9c331914b';
  static const String characteristicUuid = 'beb5483e-36e1-4688-b7f5-ea07361b26a8';

  /// Timeout for a connect right after the device was found by a scan.
  static const Duration _connectTimeout = Duration(seconds: 10);

  /// Back-off between attempts that fail immediately (Bluetooth off, GATT error …).
  static const Duration _minRetryDelay = Duration(seconds: 1);
  static const Duration _maxRetryDelay = Duration(seconds: 30);

  static bool isEcgDevice(DiscoveredDevice d) => d.name.startsWith(deviceNamePrefix);

  final FlutterReactiveBle _ble = FlutterReactiveBle();
  final EcgPacketParser _parser;
  final BleService _bleService;
  final BleDeviceConnector _connector;
  final KnownDeviceStore deviceStore;

  StreamSubscription<DiscoveredDevice>? _scanSubscription;
  StreamSubscription<ConnectionStateUpdate>? _connectionSubscription;
  StreamSubscription<List<int>>? _notificationSubscription;
  Timer? _retryTimer;
  Duration _retryDelay = _minRetryDelay;

  final StreamController<EcgPacket> _packetController =
      StreamController<EcgPacket>.broadcast();
  final StreamController<bool> _connectionController =
      StreamController<bool>.broadcast();
  final StreamController<BleLinkState> _linkStateController =
      StreamController<BleLinkState>.broadcast();

  KnownDevice? _target;          // device we want to be connected to
  bool _wantConnection = false;  // false after stop() → no reconnect
  bool _wasConnected = false;    // connected at least once since connectTo()
  BleLinkState _linkState = BleLinkState.idle;
  String? _connectedDeviceId;
  final List<int> _incomingBuffer = [];

  EcgBleService(this._parser, {KnownDeviceStore? deviceStore})
      : _bleService = BleService(),
        _connector = BleDeviceConnector(),
        deviceStore = deviceStore ?? KnownDeviceStore();

  /// Stream of parsed ECG packets from the BLE device.
  Stream<EcgPacket> get ecgPackets => _packetController.stream;

  /// Emits true on connect, false on disconnect.
  Stream<bool> get connectionState => _connectionController.stream;

  /// Detailed connection state for the UI.
  Stream<BleLinkState> get linkState => _linkStateController.stream;
  BleLinkState get currentLinkState => _linkState;

  /// The device the service is connected / connecting to (or last used).
  KnownDevice? get targetDevice => _target;

  /// Returns true if currently connected to ECG device and device ID is tracked.
  bool get isConnected => _connectedDeviceId != null;

  // ── Device binding ────────────────────────────────────────────────────────

  /// Loads the remembered device (null if none). Does not connect.
  Future<KnownDevice?> loadKnownDevice() async {
    final known = await deviceStore.load();
    if (_target == null && known != null) _target = known;
    return known;
  }

  /// Scans for nearby EKG-Holter devices, for the device picker. Cancel the
  /// subscription to stop. Only use while not connecting ([currentLinkState]
  /// is [BleLinkState.idle]).
  Stream<DiscoveredDevice> scanForEcgDevices() =>
      _bleService.scanForDevices().where(isEcgDevice);

  /// Connects to the remembered device. Returns false if no device is
  /// remembered — the UI should then let the user pick one.
  Future<bool> start() async {
    if (_wantConnection) return true; // already connecting / connected
    final known = await loadKnownDevice();
    if (known == null) return false;
    await connectTo(known);
    return true;
  }

  /// Remembers [device] and connects to it. Keeps trying, and reconnects after
  /// drops, until [stop] is called.
  Future<void> connectTo(KnownDevice device) async {
    if (_wantConnection && _target?.id == device.id) return;
    await stop();
    await deviceStore.save(device);
    _target = device;
    _wantConnection = true;
    _wasConnected = false;
    _retryDelay = _minRetryDelay;
    _scanForTarget();
  }

  /// Disconnects and forgets the remembered device.
  Future<void> forgetDevice() async {
    await stop();
    await deviceStore.clear();
    _target = null;
  }

  /// Cancels subscriptions, disconnects and stops reconnecting.
  ///
  /// Deliberately does NOT send the standby command: the ESP keeps measuring
  /// and writing to its SD card (backup). Only [standby] stops the recording.
  Future<void> stop() async {
    _wantConnection = false;
    _wasConnected = false;
    _retryTimer?.cancel();
    _retryTimer = null;

    await _scanSubscription?.cancel();
    _scanSubscription = null;
    await _notificationSubscription?.cancel();
    _notificationSubscription = null;
    await _connectionSubscription?.cancel();
    _connectionSubscription = null;
    await _bleService.stopScan();

    final wasConnected = _connectedDeviceId != null;
    _connectedDeviceId = null;
    if (wasConnected) _connectionController.add(false);
    _setLinkState(BleLinkState.idle);

    print('BLE service stopped');
  }

  // ── Connection handling ───────────────────────────────────────────────────

  /// User-initiated connect: scan until the remembered device shows up, then
  /// connect with a timeout (fast while the device is advertising).
  void _scanForTarget() {
    final target = _target;
    if (!_wantConnection || target == null) return;
    _setLinkState(BleLinkState.searching);

    _scanSubscription?.cancel();
    var handled = false;
    _scanSubscription = _bleService.scanForDevices().listen(
      (device) async {
        if (handled || device.id != target.id) return;
        handled = true;
        print('Found ECG device: ${device.name} (${device.id})');

        // Crucial: stop scanning and wait a moment before connecting.
        // (No connection exists yet, so deinitializing the client is safe.)
        await _scanSubscription?.cancel();
        _scanSubscription = null;
        await _bleService.stopScan();
        await Future.delayed(const Duration(milliseconds: 500));

        if (!_wantConnection || _target?.id != target.id) return;
        _openConnection(target.id, timeout: _connectTimeout);
      },
      onError: (Object error) {
        print('Scan error: $error');
        _packetController.addError(error);
        _scheduleRetry(_scanForTarget);
      },
    );
  }

  /// Opens a connection. Without [timeout] (reconnect) Android waits via
  /// autoConnect until the device is back in range.
  void _openConnection(String deviceId, {Duration? timeout}) {
    _connectionSubscription?.cancel();
    _setLinkState(timeout == null ? BleLinkState.reconnecting : BleLinkState.connecting);

    _connectionSubscription = _connector.connectTo(deviceId, timeout: timeout).listen(
      (update) {
        print('Connection state: ${update.connectionState}');
        switch (update.connectionState) {
          case DeviceConnectionState.connected:
            _onConnected(deviceId);
          case DeviceConnectionState.disconnected:
            _onLinkLost(update.failure?.message);
          case DeviceConnectionState.connecting:
          case DeviceConnectionState.disconnecting:
            break;
        }
      },
      onError: (Object error) => _onLinkLost('$error'),
    );
  }

  Future<void> _onConnected(String deviceId) async {
    if (_connectedDeviceId != null) return;
    _connectedDeviceId = deviceId;
    _wasConnected = true;
    _retryDelay = _minRetryDelay;
    _setLinkState(BleLinkState.connected);
    _connectionController.add(true);

    bool stillConnected() => _connectedDeviceId == deviceId;

    try {
      // Request larger MTU to avoid packet fragmentation (51 bytes + headers)
      print('Requesting MTU change...');
      await _ble.requestMtu(deviceId: deviceId, mtu: 128);

      // Give services a moment to be discovered properly
      await Future.delayed(const Duration(seconds: 1));
      if (!stillConnected()) return;

      // Attempt to synchronize timestamp, but don't stop if it fails
      try {
        await sendTimestamp(deviceId, DateTime.now().millisecondsSinceEpoch);
      } catch (e) {
        print('Optional timestamp sync failed: $e');
      }
      if (!stillConnected()) return;

      // Phone's UTC offset (incl. daylight saving) for the ESP's local-time
      // serial log. Older firmware simply ignores this 4-byte write.
      try {
        await sendUtcOffset(deviceId, DateTime.now().timeZoneOffset.inMinutes);
      } catch (e) {
        print('Optional UTC offset sync failed: $e');
      }
      if (!stillConnected()) return;

      // Do NOT auto-start: after power-on the ESP is in standby and is
      // started explicitly from the app (startMeasurement()). If it is
      // still measuring from before a disconnect (SD backup keeps
      // running), packets simply resume after subscribing.
      await _subscribeToNotifications(deviceId);
    } catch (e) {
      print('Critical error during connection setup: $e');
      if (stillConnected()) _packetController.addError('Setup error: $e');
    }
  }

  /// Connection lost or attempt failed → clean up and, unless [stop] was
  /// called, try again.
  void _onLinkLost(String? reason) {
    print('BLE link lost${reason != null ? ': $reason' : ''}');
    final wasConnected = _connectedDeviceId != null;

    _notificationSubscription?.cancel();
    _notificationSubscription = null;
    _connectionSubscription?.cancel();
    _connectionSubscription = null;
    _connectedDeviceId = null;

    if (wasConnected) {
      _connectionController.add(false);
      _packetController.addError('Device disconnected');
    }

    final target = _target;
    if (!_wantConnection || target == null) {
      _setLinkState(BleLinkState.idle);
      return;
    }

    if (_wasConnected) {
      // Was connected before → wait passively for the same device.
      _setLinkState(BleLinkState.reconnecting);
      _scheduleRetry(() => _openConnection(target.id));
    } else {
      // Initial connect failed (timeout, GATT error) → search again.
      _setLinkState(BleLinkState.searching);
      _scheduleRetry(_scanForTarget);
    }
  }

  void _scheduleRetry(void Function() action) {
    _retryTimer?.cancel();
    final delay = _retryDelay;
    _retryDelay = Duration(
      milliseconds: math.min(
          _retryDelay.inMilliseconds * 2, _maxRetryDelay.inMilliseconds),
    );
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_wantConnection) action();
    });
  }

  void _setLinkState(BleLinkState state) {
    if (_linkState == state) return;
    _linkState = state;
    _linkStateController.add(state);
  }

  /// Subscribes to ECG data notifications from the characteristic.
  Future<void> _subscribeToNotifications(String deviceId) async {
    try {
      final characteristic = QualifiedCharacteristic(
        serviceId: Uuid.parse(serviceUuid),
        characteristicId: Uuid.parse(characteristicUuid),
        deviceId: deviceId,
      );

      // Always start with a clean buffer — stale bytes from a previous
      // connection would misalign the packet framing permanently.
      _incomingBuffer.clear();

      await _notificationSubscription?.cancel();
      _notificationSubscription = _ble.subscribeToCharacteristic(characteristic).listen(
        (data) {
          try {
            // Accumulate data in buffer to handle fragmented BLE packets
            _incomingBuffer.addAll(data);

            // Process all full packets in the buffer
            while (_incomingBuffer.length >= EcgPacketParser.packetSize) {
              final packetData = _incomingBuffer.sublist(0, EcgPacketParser.packetSize);
              _incomingBuffer.removeRange(0, EcgPacketParser.packetSize);

              final packet = _parser.parse(packetData);
              _packetController.add(packet);
            }
          } catch (e) {
            print('Failed to parse ECG packet: $e');
            _packetController.addError('Parse error: $e');
          }
        },
        onError: (error) {
          print('Notification error: $error');
          _packetController.addError(error);
        },
      );

      print('Subscribed to ECG notifications');
    } catch (e) {
      print('Failed to subscribe to notifications: $e');
      _packetController.addError(e);
    }
  }

  // ── Commands ──────────────────────────────────────────────────────────────

  /// Sends current timestamp to ESP32 for synchronization.
  /// ESP32 uses this timestamp as base for ECG packet timestamps.
  Future<void> sendTimestamp(String deviceId, int timestampMs) async {
    final characteristic = QualifiedCharacteristic(
      serviceId: Uuid.parse(serviceUuid),
      characteristicId: Uuid.parse(characteristicUuid),
      deviceId: deviceId,
    );

    // Send timestamp as 8-byte little-endian int64 (Unix epoch ms).
    // uint32 would overflow for current Unix timestamps (~1.748 trillion ms).
    final timestampBytes = ByteData(8);
    timestampBytes.setInt64(0, timestampMs, Endian.little);
    final data = timestampBytes.buffer.asUint8List();

    try {
      // Write with response to guarantee the ESP32 onWrite callback fires.
      await _ble.writeCharacteristicWithResponse(characteristic, value: data);
      print('Timestamp sent to ESP32: $timestampMs ms (with response)');
    } catch (e) {
      print('Failed to send timestamp with response: $e. Trying without response...');
      try {
        await _ble.writeCharacteristicWithoutResponse(characteristic, value: data);
        print('Timestamp sent to ESP32: $timestampMs ms (no response)');
      } catch (e2) {
        print('Failed to send timestamp without response fallback: $e2');
        throw Exception('Failed to send timestamp to ESP32: $e2');
      }
    }
  }

  /// Sends the phone's UTC offset in minutes (incl. daylight saving) as a
  /// 4-byte little-endian int32. The ESP32 uses it only to print local time.
  Future<void> sendUtcOffset(String deviceId, int offsetMinutes) async {
    final characteristic = QualifiedCharacteristic(
      serviceId: Uuid.parse(serviceUuid),
      characteristicId: Uuid.parse(characteristicUuid),
      deviceId: deviceId,
    );
    final bytes = ByteData(4)..setInt32(0, offsetMinutes, Endian.little);
    await _ble.writeCharacteristicWithResponse(
        characteristic, value: bytes.buffer.asUint8List());
    print('UTC offset sent to ESP32: $offsetMinutes min');
  }

  /// Sends start command to ESP32 to begin ECG data transmission.
  Future<void> startEcgTransmission(String deviceId) async {
    try {
      final characteristic = QualifiedCharacteristic(
        serviceId: Uuid.parse(serviceUuid),
        characteristicId: Uuid.parse(characteristicUuid),
        deviceId: deviceId,
      );

      // Send start command (0x01)
      await _ble.writeCharacteristicWithoutResponse(characteristic, value: [0x01]);
      print('ECG transmission start command sent to ESP32');
    } catch (e) {
      print('Failed to send start command: $e');
      throw Exception('Failed to start ECG transmission: $e');
    }
  }

  /// Sends stop command to ESP32 to halt ECG data transmission.
  Future<void> stopEcgTransmission(String deviceId) async {
    try {
      final characteristic = QualifiedCharacteristic(
        serviceId: Uuid.parse(serviceUuid),
        characteristicId: Uuid.parse(characteristicUuid),
        deviceId: deviceId,
      );

      // Send stop command (0x00)
      await _ble.writeCharacteristicWithoutResponse(characteristic, value: [0x00]);
      print('ECG transmission stop command sent to ESP32');
    } catch (e) {
      print('Failed to send stop command: $e');
      throw Exception('Failed to stop ECG transmission: $e');
    }
  }

  /// Brings the ESP32 out of standby into active measurement (start command).
  /// No-op if not connected.
  Future<void> startMeasurement() async {
    final id = _connectedDeviceId;
    if (id == null) return;
    await startEcgTransmission(id);
  }

  /// Puts the ESP32 back into standby (stop command). No-op if not connected.
  Future<void> standby() async {
    final id = _connectedDeviceId;
    if (id == null) return;
    await stopEcgTransmission(id);
  }
}
