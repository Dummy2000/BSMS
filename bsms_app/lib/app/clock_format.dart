/// Wall-clock formatting for ECG timestamps, in the phone's time zone.
library;

/// 2000-01-01T00:00:00Z in Unix ms. ESP32 timestamps below this were never
/// synced with the phone's clock: they only count from the ESP's power-on.
const int _wallClockThresholdMs = 946684800000;

/// True if [epochMs] is a real Unix timestamp (the ESP had received the
/// phone's time), false if it only counts from power-on.
bool isWallClockMs(int epochMs) => epochMs >= _wallClockThresholdMs;

/// Formats [epochMs] as H:mm:ss in the phone's current time zone, with the
/// daylight-saving offset that applied on that date.
///
/// Timestamps that are not wall-clock times (see [isWallClockMs]) are shown
/// as elapsed time instead, so they don't pass for a time of day.
String formatClockTime(int epochMs) {
  if (!isWallClockMs(epochMs)) {
    final d = Duration(milliseconds: epochMs);
    return '${d.inHours}:${_two(d.inMinutes.remainder(60))}:'
        '${_two(d.inSeconds.remainder(60))}';
  }
  final t = DateTime.fromMillisecondsSinceEpoch(epochMs); // local time
  return '${t.hour}:${_two(t.minute)}:${_two(t.second)}';
}

String _two(int n) => n.toString().padLeft(2, '0');
