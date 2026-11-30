import 'dart:async';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart' show DiscoveredDevice;
import 'package:syncfusion_flutter_charts/charts.dart';
import '../../data/ble/ble_recording_service.dart';
import '../../data/ble/ecg_ble_service.dart';
import '../../data/ble/ecg_packet.dart';
import '../../data/ble/known_device_store.dart';
import '../../app/clock_format.dart';
import '../../data/ble/recording_foreground_service.dart';
import '../../data/storage/person_repository.dart';
import '../../domain/ecg_sample.dart';
import '../../domain/models/person.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/l10n_ext.dart';
import '../history/imported_session_screen.dart';
import '../persons/person_form.dart';

/// Connection status, mapped to a localized label at display time.
enum LiveStatus { notConnected, searching, connecting, connected, reconnecting, disconnected }

String _statusLabel(AppLocalizations l, LiveStatus s, String device) => switch (s) {
      LiveStatus.notConnected => l.statusNotConnected,
      LiveStatus.searching    => l.statusSearchingDevice(device),
      LiveStatus.connecting   => l.statusConnecting(device),
      LiveStatus.connected    => l.statusConnected,
      LiveStatus.reconnecting => l.statusReconnecting,
      LiveStatus.disconnected => l.statusDisconnected,
    };

enum _DeviceAction { choose, forget }

class LiveEcgScreen extends StatefulWidget {
  final EcgBleService bleService;
  final BleRecordingService recordingService;
  final PersonRepository personRepository;

  const LiveEcgScreen({
    super.key,
    required this.bleService,
    required this.recordingService,
    required this.personRepository,
  });

  @override
  State<LiveEcgScreen> createState() => _LiveEcgScreenState();
}

class _LiveEcgScreenState extends State<LiveEcgScreen> {
  static const int _liveWindowSamples = 2500; // 5 s at 500 Hz
  static const int _chartUpdateEvery  = 5;    // packets → ~200 ms refresh

  final List<EcgSample> _liveBuffer = [];
  int _packetsSinceUpdate = 0;
  bool _bleConnected = false;
  BleLinkState _link = BleLinkState.idle;
  bool _hadConnection = false; // idle after a connection → "Disconnected"
  KnownDevice? _knownDevice;   // remembered EKG-Holter (null = none paired)
  int _lastPacketHr = 0; // HR reported by ESP firmware, shown outside recording
  int _leadOffFlags = 0; // bit0=LO+, bit1=LO- ; 0 = both electrodes attached
  bool _espActive = false; // ESP measuring (true) vs. standby (false)
  // Packets still in flight right after the standby command must not flip the
  // UI back to "active" — ignore them for this long after sending standby.
  static const Duration _standbyGrace = Duration(seconds: 2);
  DateTime? _standbySentAt;

  RecordingStatus? _recStatus;
  StreamSubscription<EcgPacket>? _packetSub;
  StreamSubscription<bool>?      _connSub;
  StreamSubscription<BleLinkState>? _linkSub;
  StreamSubscription<RecordingStatus>? _recSub;

  LiveStatus get _status => switch (_link) {
        BleLinkState.idle =>
          _hadConnection ? LiveStatus.disconnected : LiveStatus.notConnected,
        BleLinkState.searching    => LiveStatus.searching,
        BleLinkState.connecting   => LiveStatus.connecting,
        BleLinkState.connected    => LiveStatus.connected,
        BleLinkState.reconnecting => LiveStatus.reconnecting,
      };

  String _statusText(AppLocalizations l) => _statusLabel(
        l,
        _status,
        widget.bleService.targetDevice?.name ?? _knownDevice?.name ?? EcgBleService.deviceNamePrefix,
      );

  @override
  void initState() {
    super.initState();
    _bleConnected = widget.bleService.isConnected;
    _link = widget.bleService.currentLinkState;
    _linkSub = widget.bleService.linkState.listen((s) {
      if (!mounted) return;
      setState(() {
        _link = s;
        if (s == BleLinkState.connected) _hadConnection = true;
      });
    });
    widget.bleService.loadKnownDevice().then((d) {
      if (mounted) setState(() => _knownDevice = d);
    });
    _connSub = widget.bleService.connectionState.listen((connected) {
      if (!mounted) return;
      setState(() {
        _bleConnected = connected;
        // Unknown until data arrives: the ESP keeps measuring (and writing to
        // SD) across BLE disconnects, so after a reconnect it may already be
        // active. _onPacket switches to active as soon as packets come in.
        _espActive = false;
        if (!connected) {
          // Clear stale samples so the chart starts clean on reconnect.
          _liveBuffer.clear();
          _lastPacketHr = 0;
          _leadOffFlags = 0;
        }
      });
    });
    _packetSub = widget.bleService.ecgPackets.listen(_onPacket, onError: (_) {});
    _recSub = widget.recordingService.status.listen((s) {
      if (mounted) setState(() => _recStatus = s);
    });
  }

  @override
  void dispose() {
    _packetSub?.cancel();
    _connSub?.cancel();
    _linkSub?.cancel();
    _recSub?.cancel();
    super.dispose();
  }

  void _onPacket(EcgPacket packet) {
    // Packets only flow while the ESP is measuring → reflect that in the UI
    // (e.g. after a reconnect while the ESP kept recording to SD).
    if (!_espActive) {
      final sent = _standbySentAt;
      if (sent != null && DateTime.now().difference(sent) < _standbyGrace) {
        return; // late packet from before the standby command
      }
      _espActive = true;
      if (mounted) setState(() {});
    }

    if (packet.heartRate > 0) _lastPacketHr = packet.heartRate;

    // Lead-off (electrode contact loss) — update immediately on change so the
    // warning banner pops up without waiting for the throttled chart refresh.
    final lo = packet.flags & 0x03;
    if (lo != _leadOffFlags) {
      _leadOffFlags = lo;
      if (mounted) setState(() {});
    }

    final base = packet.timestamp.millisecondsSinceEpoch;
    for (int i = 0; i < packet.samples.length; i++) {
      _liveBuffer.add(EcgSample(
        value: packet.samples[i],
        timestampMs: base + i * 2,
      ));
    }
    while (_liveBuffer.length > _liveWindowSamples) {
      _liveBuffer.removeAt(0);
    }
    _packetsSinceUpdate++;
    if (_packetsSinceUpdate >= _chartUpdateEvery) {
      _packetsSinceUpdate = 0;
      if (mounted) setState(() {});
    }
  }

  // ── BLE ───────────────────────────────────────────────────────────────────

  /// Connects to the remembered device, or lets the user pick one first.
  Future<void> _startBle() async {
    final started = await widget.bleService.start();
    if (!started) await _chooseDevice();
  }

  /// Disconnects (or cancels connecting / reconnecting). The ESP keeps
  /// recording to its SD card — only standby stops that.
  Future<void> _stopBle() async {
    if (widget.recordingService.isRecording) await _stopRecording();
    await widget.bleService.stop();
    if (!mounted) return;
    setState(() {
      _bleConnected = false;
      _espActive = false;
    });
  }

  /// Scans for EKG-Holter devices and connects to the chosen one (remembered
  /// for next time). Not available during a recording.
  Future<void> _chooseDevice() async {
    if (widget.recordingService.isRecording) return;
    final wasActive = _link != BleLinkState.idle;

    // Scanning for the picker needs the BLE client free: drop any connection.
    await widget.bleService.stop();
    if (!mounted) return;

    // The scan is owned here (not by the sheet) so it is guaranteed to be
    // stopped before connecting — the sheet is only disposed after its close
    // animation, and a late cancel could interfere with the connect scan.
    final found = ValueNotifier<Map<String, DiscoveredDevice>>({});
    final scanSub = widget.bleService.scanForEcgDevices().listen(
      (d) => found.value = {...found.value, d.id: d},
      onError: (_) {},
    );
    final picked = await showModalBottomSheet<DiscoveredDevice>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _DevicePickerSheet(
        devices: found,
        currentId: _knownDevice?.id,
      ),
    );
    await scanSub.cancel();
    if (!mounted) return;

    if (picked == null) {
      // Cancelled → restore the previous connection, if there was one.
      if (wasActive) await widget.bleService.start();
      return;
    }
    final device = KnownDevice(id: picked.id, name: picked.name);
    setState(() => _knownDevice = device);
    await widget.bleService.connectTo(device);
  }

  Future<void> _forgetDevice() async {
    if (widget.recordingService.isRecording) return;
    await widget.bleService.forgetDevice();
    if (!mounted) return;
    setState(() {
      _knownDevice = null;
      _bleConnected = false;
      _espActive = false;
    });
  }

  /// Toggle the ESP between active measurement and standby.
  Future<void> _toggleEsp() async {
    if (_espActive) {
      // Going to standby — stop any recording first (no data will follow).
      // This is the only way to stop the ESP's SD recording.
      if (widget.recordingService.isRecording) await _stopRecording();
      _standbySentAt = DateTime.now();
      await widget.bleService.standby();
      setState(() => _espActive = false);
    } else {
      _standbySentAt = null;
      await widget.bleService.startMeasurement();
      setState(() {
        _espActive = true;
        _liveBuffer.clear(); // clean chart on resume
      });
    }
  }

  // ── Recording ─────────────────────────────────────────────────────────────

  Future<void> _startRecording() async {
    final l = context.l10n;
    final person = await _pickPerson();
    if (person == null) return;
    await widget.recordingService.startRecording(person);
    // Keep the app (BLE + auto-reconnect) alive with the screen off.
    await RecordingForegroundService.start(
      title: l.recNotifTitle,
      text: l.recNotifText,
    );
    if (mounted) setState(() {});
  }

  Future<void> _stopRecording() async {
    final session = await widget.recordingService.stopRecording();
    await RecordingForegroundService.stop();
    if (!mounted) return;
    setState(() => _recStatus = null);
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ImportedSessionScreen(session: session)),
    );
  }

  Future<Person?> _pickPerson() async {
    final persons = await widget.personRepository.getAll();

    if (!mounted) return null;
    return showModalBottomSheet<Person>(
      context: context,
      builder: (ctx) => _PersonPickerSheet(
        persons: persons,
        repository: widget.personRepository,
        onCreated: (p) => Navigator.pop(ctx, p),
        onSelected: (p) => Navigator.pop(ctx, p),
      ),
    );
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  String _formatElapsed(Duration d) {
    final h = d.inHours.toString().padLeft(2, '0');
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final isRecording = widget.recordingService.isRecording;
    final visible = List<EcgSample>.from(_liveBuffer);

    // X-axis labelling: leftmost tick shows the wall-clock time, others show the
    // offset (ms) from that tick. firstTick = first 1 s multiple at/after the
    // left edge of the visible buffer.
    const axisIntervalMs = 1000;
    final windowStartX = visible.isNotEmpty ? visible.first.timestampMs : 0;
    final firstTick = (windowStartX / axisIntervalMs).ceil() * axisIntervalMs;

    return Scaffold(
      appBar: AppBar(
        title: Text(l.liveEcgTitle),
        actions: [
          // ESP start / standby (only meaningful while connected)
          if (_bleConnected)
            IconButton(
              icon: Icon(_espActive
                  ? Icons.pause_circle_outline
                  : Icons.play_circle_outline),
              tooltip: _espActive ? l.espStandby : l.espStart,
              onPressed: _toggleEsp,
            ),
          // BLE connect / disconnect / cancel (searching or reconnecting)
          _link == BleLinkState.idle
              ? IconButton(
                  icon: const Icon(Icons.bluetooth_searching),
                  tooltip: l.bleConnectTooltip,
                  onPressed: _startBle,
                )
              : IconButton(
                  icon: const Icon(Icons.bluetooth_disabled),
                  tooltip: _bleConnected ? l.bleDisconnectTooltip : l.bleCancelTooltip,
                  onPressed: _stopBle,
                ),
          // Paired device: choose another / forget (locked while recording)
          PopupMenuButton<_DeviceAction>(
            icon: const Icon(Icons.devices_other),
            tooltip: l.deviceMenuTooltip,
            enabled: !isRecording,
            onSelected: (a) => switch (a) {
              _DeviceAction.choose => _chooseDevice(),
              _DeviceAction.forget => _forgetDevice(),
            },
            itemBuilder: (_) => [
              PopupMenuItem<_DeviceAction>(
                enabled: false,
                child: Text(_knownDevice != null
                    ? l.deviceCurrent(_knownDevice!.name)
                    : l.deviceNone),
              ),
              const PopupMenuDivider(),
              PopupMenuItem(
                value: _DeviceAction.choose,
                child: Text(l.deviceChoose),
              ),
              if (_knownDevice != null)
                PopupMenuItem(
                  value: _DeviceAction.forget,
                  child: Text(l.deviceForget),
                ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          // Status bar
          _StatusBar(
            label: _statusText(l),
            link: _link,
            recStatus: _recStatus,
            liveHr: _lastPacketHr,
            formatElapsed: _formatElapsed,
          ),

          // Lead-off warning banner
          if (_leadOffFlags != 0) _LeadOffBanner(flags: _leadOffFlags),

          // Live ECG chart / standby screen
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: !_bleConnected
                  ? (_link == BleLinkState.idle
                      ? Center(
                          child: Text(
                            l.noBleDevice,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        )
                      // Searching / connecting / reconnecting
                      : Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const CircularProgressIndicator(),
                              const SizedBox(height: 16),
                              Text(
                                _statusText(l),
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                            ],
                          ),
                        ))
                  : !_espActive
                      ? _StandbyView(onStart: _toggleEsp)
                  : visible.isEmpty
                  ? Center(
                      child: Text(
                        l.waitingForData,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    )
                  : SfCartesianChart(
                      primaryXAxis: NumericAxis(
                        interval: axisIntervalMs.toDouble(),
                        axisLabelFormatter: (AxisLabelRenderDetails d) {
                          final v = d.value.round();
                          if (v > firstTick) {
                            return ChartAxisLabel('${v - firstTick} ms', d.textStyle);
                          }
                          // Leftmost tick → wall-clock time (phone's time zone).
                          return ChartAxisLabel(formatClockTime(v), d.textStyle);
                        },
                      ),
                      primaryYAxis: NumericAxis(title: AxisTitle(text: 'ADC')),
                      series: <CartesianSeries>[
                        LineSeries<EcgSample, int>(
                          dataSource: visible,
                          xValueMapper: (s, _) => s.timestampMs,
                          yValueMapper: (s, _) => s.value,
                          animationDuration: 0,
                          width: 1.2,
                          color: isRecording
                              ? Colors.red
                              : Theme.of(context).colorScheme.primary,
                        ),
                      ],
                    ),
            ),
          ),

          // Recording controls
          Padding(
            padding: const EdgeInsets.all(16),
            child: isRecording
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.red,
                      minimumSize: const Size.fromHeight(52),
                    ),
                    icon: const Icon(Icons.stop),
                    label: Text(
                      l.recordStop +
                          (_recStatus != null
                              ? '  (${_formatElapsed(_recStatus!.elapsed)})'
                              : ''),
                    ),
                    onPressed: _stopRecording,
                  )
                : FilledButton.icon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    icon: const Icon(Icons.fiber_manual_record),
                    label: Text(l.recordStart),
                    onPressed:
                        _bleConnected && _espActive ? _startRecording : null,
                  ),
          ),
        ],
      ),
    );
  }
}

// ── Standby screen (ESP connected but not measuring) ────────────────────────────

class _StandbyView extends StatelessWidget {
  final VoidCallback onStart;
  const _StandbyView({required this.onStart});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final color = Theme.of(context).colorScheme.primary;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Big tappable power symbol → starts the measurement.
          InkWell(
            onTap: onStart,
            customBorder: const CircleBorder(),
            child: Container(
              width: 120,
              height: 120,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: color, width: 4),
              ),
              child: Icon(Icons.power_settings_new, size: 64, color: color),
            ),
          ),
          const SizedBox(height: 20),
          Text(
            l.espStandby,
            style: Theme.of(context)
                .textTheme
                .titleLarge
                ?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            l.espStart,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}

// ── Lead-off warning banner ─────────────────────────────────────────────────────

class _LeadOffBanner extends StatelessWidget {
  final int flags; // bit0 = LO+, bit1 = LO-
  const _LeadOffBanner({required this.flags});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final both = (flags & 0x03) == 0x03;
    final plus = (flags & 0x01) != 0;
    final detail = both
        ? l.leadOffDetailBoth
        : l.leadOffDetailOne(plus ? 'LO+' : 'LO−');

    return Container(
      width: double.infinity,
      color: Colors.red.shade700,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, color: Colors.white, size: 24),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.leadOffTitle,
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 15),
                ),
                Text(
                  l.leadOffHint(detail),
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ── Status bar ────────────────────────────────────────────────────────────────

class _StatusBar extends StatelessWidget {
  final String label;
  final BleLinkState link;
  final RecordingStatus? recStatus;
  final int liveHr;
  final String Function(Duration) formatElapsed;

  const _StatusBar({
    required this.label,
    required this.link,
    required this.recStatus,
    required this.liveHr,
    required this.formatElapsed,
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final isRecording = recStatus != null;
    final hrToShow = isRecording ? recStatus!.currentHr : liveHr;

    final (IconData icon, Color color) = switch (link) {
      BleLinkState.connected    => (Icons.bluetooth_connected, Colors.green),
      BleLinkState.reconnecting => (Icons.bluetooth_searching, Colors.orange),
      BleLinkState.searching ||
      BleLinkState.connecting   => (Icons.bluetooth_searching, Colors.blueGrey),
      BleLinkState.idle         => (Icons.bluetooth_disabled, Colors.grey),
    };

    return Container(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
              child: Text(label, style: const TextStyle(fontSize: 13))),
          if (isRecording) ...[
            const Icon(Icons.circle, size: 10, color: Colors.red),
            const SizedBox(width: 4),
            Text(
              formatElapsed(recStatus!.elapsed),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 8),
          ],
          if (hrToShow > 0)
            Text(
              l.bpm(hrToShow),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          // Live HRV (RMSSD) during recording, parallel to HR.
          if (isRecording && recStatus!.rmssd != null) ...[
            const SizedBox(width: 10),
            Text(
              l.hrv(recStatus!.rmssd!.round()),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ],
        ],
      ),
    );
  }
}

// ── Device picker bottom sheet ────────────────────────────────────────────────

/// Lists nearby EKG-Holter devices found by the caller's scan; returns the
/// tapped one.
class _DevicePickerSheet extends StatelessWidget {
  final ValueListenable<Map<String, DiscoveredDevice>> devices;
  final String? currentId; // remembered device, marked with a check

  const _DevicePickerSheet({required this.devices, required this.currentId});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, DiscoveredDevice>>(
      valueListenable: devices,
      builder: (context, found, _) => _buildList(context, found),
    );
  }

  Widget _buildList(BuildContext context, Map<String, DiscoveredDevice> found) {
    final l = context.l10n;
    // Strongest signal first — usually the device right next to the phone.
    final devices = found.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi));

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(l.devicePickerTitle,
                  style: Theme.of(context).textTheme.titleMedium),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text(l.devicePickerScanning)),
                ],
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final d in devices)
                    ListTile(
                      leading: const Icon(Icons.monitor_heart),
                      title: Text(d.name),
                      subtitle: Text('${d.id} · ${l.deviceSignal(d.rssi)}'),
                      trailing: d.id == currentId
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(context, d),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

// ── Person picker bottom sheet ────────────────────────────────────────────────

class _PersonPickerSheet extends StatelessWidget {
  final List<Person> persons;
  final PersonRepository repository;
  final ValueChanged<Person> onCreated;
  final ValueChanged<Person> onSelected;

  const _PersonPickerSheet({
    required this.persons,
    required this.repository,
    required this.onCreated,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(l.personPickTitle,
                style: Theme.of(context).textTheme.titleMedium),
          ),
          if (persons.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(l.personNoneYet),
            ),
          ...persons.map((p) => ListTile(
                leading: CircleAvatar(child: Text(p.name[0].toUpperCase())),
                title: Text(p.name),
                subtitle: Text(l.personAge(p.age)),
                onTap: () => onSelected(p),
              )),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.person_add),
            title: Text(l.personCreateNew),
            onTap: () async {
              final result = await Navigator.push<Person>(
                context,
                MaterialPageRoute(
                  builder: (_) => PersonFormScreen(repository: repository),
                ),
              );
              if (result != null) onCreated(result);
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
