import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

/// Handles BLE scanning for nearby devices.
/// This class only discovers devices — it does not connect to them.
class BleService {
  final FlutterReactiveBle _ble = FlutterReactiveBle();

  /// Starts scanning for BLE devices. Cancel the subscription to stop.
  /// No service-UUID filter: devices are matched by name / id instead.
  Stream<DiscoveredDevice> scanForDevices() {
    return _ble.scanForDevices(
      withServices: [], // No filter → discover all devices
      scanMode: ScanMode.lowLatency,
    );
  }

  /// Stops scanning by deinitializing the BLE client.
  ///
  /// Caution: on Android this also drops ALL open connections — only call it
  /// while no device is connected (before connecting, or when stopping).
  Future<void> stopScan() => _ble.deinitialize();
}
