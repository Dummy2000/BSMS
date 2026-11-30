import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

/// Opens BLE connections. Disconnecting = cancelling the returned stream's
/// subscription (flutter_reactive_ble has no explicit disconnect call).
class BleDeviceConnector {
  final FlutterReactiveBle _ble = FlutterReactiveBle();

  /// Connects to [deviceId] and returns the stream of connection updates.
  ///
  /// With a [timeout] the attempt fails if the device does not answer in time
  /// (fast, for a device that is known to be advertising right now).
  /// Without one, Android uses `autoConnect`: the system waits — also with the
  /// screen off — until the device is in range again and connects then. iOS
  /// connection requests never time out either. Used for reconnecting.
  Stream<ConnectionStateUpdate> connectTo(String deviceId, {Duration? timeout}) {
    return _ble.connectToDevice(id: deviceId, connectionTimeout: timeout);
  }
}
