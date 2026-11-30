import 'package:flutter_test/flutter_test.dart';
import 'package:bsms_app/app/clock_format.dart';

void main() {
  test('real timestamps use the phone time zone (incl. DST)', () {
    // One winter and one summer instant: each must match the local time the
    // platform reports for that date, whatever zone the test runs in.
    for (final ms in [1764504000000, 1752580800000]) {
      final t = DateTime.fromMillisecondsSinceEpoch(ms);
      final expected = '${t.hour}:${t.minute.toString().padLeft(2, '0')}:'
          '${t.second.toString().padLeft(2, '0')}';
      expect(formatClockTime(ms), expected);
    }
  });

  test('unsynced (boot-relative) timestamps are shown as elapsed time', () {
    expect(isWallClockMs(3723000), isFalse);
    expect(formatClockTime(3723000), '1:02:03');
    expect(formatClockTime(0), '0:00:00');
  });

  test('real timestamps are recognised as wall-clock time', () {
    expect(isWallClockMs(1764504000000), isTrue);
  });
}
