import 'dart:async';
import 'dart:io';

import 'package:airoc_connect_flutter/airoc_connect_flutter.dart';
import 'package:universal_ble/universal_ble.dart';

import '../models/airoc_device.dart';

class AirocBleScanner {
  static const List<String> _allowedNamePrefixes = <String>[
    'blue',
    'ota',
    'r',
    'sc',
    'upg'
  ];

  final StreamController<List<AirocDevice>> _devicesController =
      StreamController<List<AirocDevice>>.broadcast();
  StreamSubscription<BleDevice>? _scanSubscription;
  Timer? _scanTimer;
  Completer<void>? _scanCompleter;
  final Map<String, AirocDevice> _devicesById = <String, AirocDevice>{};
  final String? _otaServiceUuid;
  bool _otaOnly = false;
  bool _isScanningActive = false;

  AirocBleScanner({
    String otaServiceUuid = AirocOtaConstants.otaServiceUuid,
  }) : _otaServiceUuid = BleUuidParser.stringOrNull(otaServiceUuid);

  Stream<List<AirocDevice>> get devicesStream => _devicesController.stream;

  /// Starts a BLE scan and completes when [timeout] elapses (or [stopScan] is called).
  ///
  /// `universal_ble` has no `timeout:` parameter on `startScan`, so the scan
  /// window is managed here with a [Timer].
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
    bool otaOnly = false,
  }) async {
    await stopScan();
    await _ensureAdapterReady();

    _otaOnly = otaOnly;
    _devicesById.clear();
    _emitDevices();

    _scanSubscription = UniversalBle.scanStream.listen(
      _onScanResult,
      onError: (Object error) {
        if (!_devicesController.isClosed) {
          _devicesController.addError(error);
        }
      },
    );

    await UniversalBle.startScan(
      platformConfig: PlatformConfig(
        android: AndroidOptions(requestLocationPermission: false),
        web: WebOptions(
          optionalServices: _otaServiceUuid == null ? const [] : [_otaServiceUuid],
        ),
      ),
    );
    _isScanningActive = true;

    final completer = Completer<void>();
    _scanCompleter = completer;
    _scanTimer = Timer(timeout, () {
      unawaited(stopScan().catchError((Object error) {
        if (!_devicesController.isClosed) {
          _devicesController.addError(error);
        }
      }));
    });
    return completer.future;
  }

  Future<void> _ensureAdapterReady() async {
    final adapterState = await UniversalBle.getBluetoothAvailabilityState();
    if (adapterState == AvailabilityState.poweredOn) {
      return;
    }

    // Apple platforms can briefly report a non-ready state right after launch.
    final waitDuration =
        (Platform.isIOS || Platform.isMacOS)
            ? const Duration(seconds: 5)
            : const Duration(seconds: 2);

    try {
      await UniversalBle.availabilityStream
          .where((state) => state == AvailabilityState.poweredOn)
          .first
          .timeout(waitDuration);
      return;
    } on TimeoutException {
      final latest = await UniversalBle.getBluetoothAvailabilityState();
      throw StateError(
        'Bluetooth adapter is not on (state: $latest). '
        'Please enable Bluetooth and try again.',
      );
    }
  }

  Future<void> stopScan() async {
    _scanTimer?.cancel();
    _scanTimer = null;

    await _scanSubscription?.cancel();
    _scanSubscription = null;

    if (_isScanningActive) {
      _isScanningActive = false;
      await UniversalBle.stopScan();
    }

    final completer = _scanCompleter;
    _scanCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  Future<void> dispose() async {
    await stopScan();
    await _devicesController.close();
  }

  void _onScanResult(BleDevice bleDevice) {
    final name = (bleDevice.name ?? '').isNotEmpty
        ? bleDevice.name!
        : 'Unknown device (${bleDevice.deviceId})';
    final hasOtaService = _hasOtaService(bleDevice.services);

    final device = AirocDevice(
      device: bleDevice,
      name: name,
      id: bleDevice.deviceId,
      rssi: bleDevice.rssi ?? -100,
      hasOtaService: hasOtaService,
    );

    // Advertisements arrive repeatedly; keep the latest sighting per device.
    final key = UniversalBle.canonicalDeviceId(bleDevice.deviceId);
    _devicesById[key] = device;
    _emitDevices();
  }

  bool _hasOtaService(List<String> serviceUuids) {
    final target = _otaServiceUuid;
    if (target == null) return false;
    return serviceUuids.any((uuid) => BleUuidParser.stringOrNull(uuid) == target);
  }

  void _emitDevices() {
    if (_devicesController.isClosed) return;
    final devices = _devicesById.values
        .where((device) => _matchesAllowedPrefix(device.name))
        .where((device) => !_otaOnly || device.hasOtaService)
        .toList()
      ..sort((a, b) {
        final otaCompare =
            (b.hasOtaService ? 1 : 0).compareTo(a.hasOtaService ? 1 : 0);
        if (otaCompare != 0) return otaCompare;
        return b.rssi.compareTo(a.rssi);
      });
    _devicesController.add(devices);
  }

  bool _matchesAllowedPrefix(String name) {
    final normalized = name.trim().toLowerCase();
    if (normalized.isEmpty || normalized == 'unknown device') {
      return false;
    }
    return _allowedNamePrefixes.any(normalized.startsWith);
  }
}
