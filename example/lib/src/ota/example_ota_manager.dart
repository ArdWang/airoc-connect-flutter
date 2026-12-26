import 'dart:io';
import 'dart:async';

import 'package:airoc_connect_flutter/airoc_connect_flutter.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:universal_ble/universal_ble.dart';

import '../ble/airoc_ble_scanner.dart';
import '../models/airoc_device.dart';
import 'universal_ble_ota_transport.dart';

typedef ExampleOtaTransportFactory =
    AirocOtaTransport Function(AirocDevice device);

class ExampleOtaManager {
  final AirocBleScanner scanner;
  final ExampleOtaTransportFactory transportFactory;
  final String otaServiceUuid;
  final String otaCharacteristicUuid;

  AirocOtaService? _activeService;

  /// iOS/macOS (CoreBluetooth) 没有给 App 的编程式配对接口。
  /// 在 `universal_ble` 中 `pair()` / `unpair()` / `isPaired()` 的系统级实现
  /// 仅适用于 Android/Windows/Linux；苹果平台上配对是隐式的：
  /// 访问加密特征值时由系统自动弹出配对框（或用 `pairingCommand` 触发探测）。
  bool get _isAndroid => Platform.isAndroid;

  ExampleOtaManager({
    AirocBleScanner? scanner,
    ExampleOtaTransportFactory? transportFactory,
    this.otaServiceUuid = AirocOtaConstants.otaServiceUuid,
    this.otaCharacteristicUuid = AirocOtaConstants.otaCharacteristicUuid,
  })  : scanner = scanner ?? AirocBleScanner(otaServiceUuid: otaServiceUuid),
        transportFactory = transportFactory ??
            ((device) => UniversalBleOtaTransport(
                  device.device,
                  otaServiceUuid: otaServiceUuid,
                  otaCharacteristicUuid: otaCharacteristicUuid,
                ));

  Future<bool> ensurePermissions() async {
    if (Platform.isIOS || Platform.isMacOS) {
      return true;
    }

    try {
      if (Platform.isAndroid) {
        final statuses = await [
          Permission.bluetoothScan,
          Permission.bluetoothConnect,
          Permission.locationWhenInUse,
        ].request();

        final btScan = statuses[Permission.bluetoothScan];
        final btConnect = statuses[Permission.bluetoothConnect];
        final location = statuses[Permission.locationWhenInUse];

        final btReady =
            (btScan?.isGranted ?? false) || (btScan?.isLimited ?? false);
        final connectReady =
            (btConnect?.isGranted ?? false) || (btConnect?.isLimited ?? false);
        final locationReady =
            (location?.isGranted ?? false) ||
            (location?.isLimited ?? false) ||
            (location?.isPermanentlyDenied ?? false);

        return btReady && connectReady && locationReady;
      }

      return true;
    } on MissingPluginException {
      return false;
    } on UnsupportedError {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> startScan({
    Duration timeout = const Duration(seconds: 10),
    bool otaOnly = false,
  }) {
    return scanner.startScan(timeout: timeout, otaOnly: otaOnly);
  }

  Future<void> stopScan() => scanner.stopScan();

  Future<OtaFile?> pickFirmwareFile() async {
    final bool useAnyType =
        Platform.isIOS || Platform.isMacOS || Platform.isAndroid;

    final result = await FilePicker.platform.pickFiles(
      type: useAnyType ? FileType.any : FileType.custom,
      allowedExtensions:
          useAnyType ? null : AirocOtaConstants.supportedFirmwareExtensions,
      withData: true,
    );

    if (result == null || result.files.isEmpty) {
      return null;
    }

    final file = result.files.single;
    final fileName = file.name;

    if (useAnyType) {
      final lower = fileName.toLowerCase();
      final supported = AirocOtaConstants.supportedFirmwareExtensions
          .any((ext) => lower.endsWith('.$ext'));
      if (!supported) {
        throw UnsupportedError(
          'Unsupported file: "$fileName".\n'
          'Please select a .cyacd2 or .cyacd firmware file.',
        );
      }
    }

    Uint8List bytes;
    if (file.bytes != null && file.bytes!.isNotEmpty) {
      bytes = file.bytes!;
    } else if (file.path != null) {
      bytes = await File(file.path!).readAsBytes();
    } else {
      throw StateError(
        'Could not read firmware file "$fileName": '
        'no bytes or path returned by the file picker.',
      );
    }

    return loadFirmwareFromBytes(bytes, fileName);
  }

  OtaFile loadFirmwareFromBytes(Uint8List bytes, String fileName) {
    final normalizedName = fileName.toLowerCase();
    if (normalizedName.endsWith(AirocOtaConstants.cyacd2Extension)) {
      return Cyacd2Parser.parse(bytes, fileName: fileName);
    }
    if (normalizedName.endsWith(AirocOtaConstants.cyacdExtension)) {
      return CyacdParser.parse(bytes, fileName: fileName);
    }
    throw UnsupportedError(
      'Only .cyacd2 and .cyacd firmware files are currently supported.',
    );
  }

  Future<OtaResult> performOta({
    required AirocDevice device,
    required OtaFile file,
    void Function(OtaProgress progress)? onProgress,
    int? securityKeyOverride,
  }) async {
    await _activeService?.dispose();
    _activeService = AirocOtaService(
      transport: transportFactory(device),
    );
    return _activeService!.performOta(
      file,
      onProgress: onProgress,
      securityKeyOverride: securityKeyOverride,
    );
  }

  /// Check if the device is currently bonded/paired
  Future<bool> isDeviceBonded(AirocDevice device) async {
    // iOS/macOS 无法查询 bondState，用"已连接"作为就绪信号。
    if (!_isAndroid) {
      return device.device.isConnected;
    }
    return await device.device.isPaired() ?? false;
  }

  /// Create a bond/pair with the device
  /// Note: Device must be connected before pairing.
  Future<bool> pairDevice(AirocDevice device) async {
    final bleDevice = device.device;

    // iOS/macOS：CoreBluetooth 无编程式配对接口，pair/unpair/isPaired 的
    // 系统级绑定实现仅 Android/Windows/Linux 可用。这里只需建立连接，
    // 系统会在访问加密特征值时自动提示配对。
    if (!_isAndroid) {
      try {
        if (!await bleDevice.isConnected) {
          AirocDataLogger.instance.i(
            'BLE',
            'Connecting device (implicit pairing on Apple platforms)…',
          );
          await bleDevice.connect(timeout: const Duration(seconds: 10));
        }
        AirocDataLogger.instance.i(
          'BLE',
          'Device connected ✓ Pairing (if required) will be prompted by the OS '
          'when an encrypted characteristic is accessed.',
        );
        return bleDevice.isConnected;
      } catch (e) {
        AirocDataLogger.instance.e('BLE', 'Connection failed: $e');
        return false;
      }
    }

    // Android: 显式创建绑定
    try {
      final initialState = await bleDevice.isPaired() ?? false;
      if (initialState) {
        AirocDataLogger.instance.i('BLE', 'Device already bonded');
        return true;
      }

      // Ensure device is connected before pairing
      if (!await bleDevice.isConnected) {
        AirocDataLogger.instance.i('BLE', 'Connecting device before pairing…');
        await bleDevice.connect(timeout: const Duration(seconds: 10));
        // Wait for connection to stabilize
        await Future.delayed(const Duration(milliseconds: 300));
      }

      // Now create bond (pairing)
      AirocDataLogger.instance.i('BLE', 'Creating bond…');
      await bleDevice.pair();

      // Wait for bond state to update to bonded
      AirocDataLogger.instance.i('BLE', 'Waiting for bond to complete…');
      final isBonded = await _waitForBondState(
        bleDevice,
        expected: true,
        timeout: const Duration(seconds: 10),
      );
      AirocDataLogger.instance.i(
        'BLE',
        'Bond ${isBonded ? "success" : "failed"}',
      );

      // Keep device connected for immediate OTA, user can navigate back to disconnect
      return isBonded;
    } catch (e) {
      AirocDataLogger.instance.e('BLE', 'Pairing failed: $e');
      return false;
    }
  }

  /// Remove the bond/pair with the device (e.g. after OTA completes).
  ///
  /// Android: explicitly removes the bond via [BleDeviceExtension.unpair].
  /// iOS/macOS: CoreBluetooth exposes no API to remove a bond, so the device
  /// is disconnected; any system-level pairing must be removed via
  /// System Settings > Bluetooth.
  Future<bool> unpairDevice(AirocDevice device) async {
    final bleDevice = device.device;
    if (_isAndroid) {
      try {
        final initialState = await bleDevice.isPaired() ?? false;
        if (!initialState) {
          AirocDataLogger.instance.i('BLE', 'Device already unbonded');
          return true;
        }
        AirocDataLogger.instance.i('BLE', 'Removing bond (unpair)…');
        await bleDevice.unpair();
        final removed = await _waitForBondState(
          bleDevice,
          expected: false,
          timeout: const Duration(seconds: 10),
        );
        AirocDataLogger.instance.i(
          'BLE',
          'Unbond ${removed ? "success" : "failed"}',
        );
        return removed;
      } catch (e) {
        AirocDataLogger.instance.e('BLE', 'Unpair failed: $e');
        return false;
      }
    }

    // iOS/macOS: CoreBluetooth exposes no programmatic removeBond API.
    // Disconnect the device; system-level pairing must be removed via
    // System Settings > Bluetooth.
    try {
      if (await bleDevice.isConnected) {
        AirocDataLogger.instance.i('BLE', 'Disconnecting device (unpair)…');
        await bleDevice.disconnect();
      }
      AirocDataLogger.instance.i(
        'BLE',
        'Device disconnected. On iOS/macOS, remove the pairing via '
        'System Settings > Bluetooth if needed.',
      );
      return true;
    } catch (e) {
      AirocDataLogger.instance.e('BLE', 'Disconnect failed: $e');
      return false;
    }
  }

  /// Polls the system pairing state until it reaches [expected] or [timeout]
  /// elapses. `universal_ble`'s Android `unpair()` returns as soon as
  /// `removeBond()` is issued, so the bond state change is observed here.
  Future<bool> _waitForBondState(
    BleDevice device, {
    required bool expected,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final paired = await device.isPaired() ?? false;
      if (paired == expected) return true;
      if (!DateTime.now().isBefore(deadline)) {
        AirocDataLogger.instance.w('BLE', 'Bond state wait timeout…');
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// Get the current bond state of the device
  Future<String> getDeviceBondState(AirocDevice device) async {
    // iOS/macOS 无法查询 bondState，返回连接状态作为近似。
    if (!_isAndroid) {
      return await device.device.isConnected ? 'connected' : 'disconnected';
    }
    return await device.device.isPaired() ?? false ? 'bonded' : 'none';
  }

  void cancelOta() {
    _activeService?.cancel();
  }

  Future<void> dispose() async {
    await _activeService?.dispose();
    await scanner.dispose();
  }
}
