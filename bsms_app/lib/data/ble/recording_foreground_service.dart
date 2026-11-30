import 'dart:io';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Keeps the app alive in the background during a recording (Android only).
///
/// Starts a native foreground service (RecordingService.kt) that shows an
/// ongoing notification and holds a partial wake lock. Without it Android may
/// kill the app while the screen is off, ending the BLE connection and the
/// auto-reconnect. On iOS background BLE is enabled via `bluetooth-central`
/// in Info.plist instead, so these calls are no-ops there.
class RecordingForegroundService {
  static const _channel = MethodChannel('bsms/recording_service');

  static Future<void> start({required String title, required String text}) async {
    if (!Platform.isAndroid) return;
    // Android 13+: without this the service still runs, but the notification
    // is hidden. Not blocking — the recording starts either way.
    try {
      await Permission.notification.request();
    } catch (_) {}
    try {
      await _channel.invokeMethod('start', {'title': title, 'text': text});
    } catch (e) {
      print('Foreground service could not be started: $e');
    }
  }

  static Future<void> stop() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('stop');
    } catch (e) {
      print('Foreground service could not be stopped: $e');
    }
  }
}
