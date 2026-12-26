import 'dart:async';
import 'dart:io' show Platform;

import 'package:airoc_connect_flutter/airoc_connect_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

/// [AirocOtaTransport] backed by `universal_ble`.
class UniversalBleOtaTransport implements AirocOtaTransport {
  final BleDevice device;
  final String otaServiceUuid;
  final String otaCharacteristicUuid;
  final String? _otaServiceUuid;
  final String? _otaCharacteristicUuid;
  BleCharacteristic? _characteristic;

  UniversalBleOtaTransport(
    this.device, {
    this.otaServiceUuid = AirocOtaConstants.otaServiceUuid,
    this.otaCharacteristicUuid = AirocOtaConstants.otaCharacteristicUuid,
  })  : _otaServiceUuid = BleUuidParser.stringOrNull(otaServiceUuid),
        _otaCharacteristicUuid =
            BleUuidParser.stringOrNull(otaCharacteristicUuid);

  @override
  Stream<List<int>> get notifications {
    final characteristic = _characteristic;
    if (characteristic == null) {
      return const Stream<List<int>>.empty();
    }
    return characteristic.onValueReceived.where((value) => value.isNotEmpty);
  }

  @override
  Future<void> connect() async {
    // If already connected, reuse the existing connection (like iOS does).
    // This avoids disconnect/reconnect cycles that trigger repeat pairing on Android.
    if (await device.isConnected) {
      AirocDataLogger.instance.i(
        'BLE',
        'Device already connected, reusing existing connection ✓',
      );
      await _ensureBondedIfAndroid();
      return;
    }

    // Device is not connected — connect fresh
    AirocDataLogger.instance
        .i('BLE', 'Connecting to ${device.deviceId} (${device.name})…');
    await device.connect(timeout: AirocOtaConstants.connectTimeout);
    AirocDataLogger.instance
        .i('BLE', 'Connected ✓  deviceId=${device.deviceId}');

    // Wait for bond state to settle after connection
    await Future.delayed(const Duration(milliseconds: 300));

    await _ensureBondedIfAndroid();
  }

  /// Check if the device is currently bonded/paired
  Future<bool> get isBonded async {
    // iOS/macOS 无法查询 bondState，用"已连接"作为就绪信号。
    if (!Platform.isAndroid) {
      return device.isConnected;
    }
    return await device.isPaired() ?? false;
  }

  Future<void> _ensureBondedIfAndroid() async {
    // iOS/macOS cannot query bondState; pairing happens implicitly when an
    // encrypted characteristic is accessed.
    if (!Platform.isAndroid) return;

    final isBonded = await device.isPaired() ?? false;
    if (!isBonded) {
      AirocDataLogger.instance.w(
        'BLE',
        'Device is NOT bonded. '
        'Please pair with the device before starting OTA upgrade.',
      );
      throw const AirocOtaProtocolException(
        'Device is not paired. Please go back to Step 1 and pair the device first.',
      );
    }
    AirocDataLogger.instance.i('BLE', 'Device is bonded ✓');
  }

  @override
  Future<void> discover() async {
    final targetServiceUuid = _otaServiceUuid;
    final targetCharacteristicUuid = _otaCharacteristicUuid;
    if (targetServiceUuid == null) {
      throw const AirocOtaProtocolException(
        'OTA service UUID is not configured.',
      );
    }
    if (targetCharacteristicUuid == null) {
      throw const AirocOtaProtocolException(
        'OTA characteristic UUID is not configured.',
      );
    }

    AirocDataLogger.instance.i('BLE', 'Discovering services…');

    final services = await device.discoverServices();
    final otaServiceList =
        services.where((service) => service.uuid == targetServiceUuid).toList();
    if (otaServiceList.isEmpty) {
      throw const AirocOtaProtocolException('OTA service was not found.');
    }

    final otaService = otaServiceList.first;
    final allChars = otaService.characteristics;

    // Log all discovered characteristics for debugging
    for (final c in allChars) {
      AirocDataLogger.instance.v(
        'BLE',
        'Characteristic: ${c.uuid}  properties=${c.properties}',
      );
    }

    // Find characteristic matching OTA UUID that supports WRITE and NOTIFY
    final characteristicList =
        allChars.where((c) => c.uuid == targetCharacteristicUuid).toList();

    if (characteristicList.isEmpty) {
      throw const AirocOtaProtocolException('OTA characteristic was not found.');
    }

    // Pick the first characteristic that has both WRITE and NOTIFY
    BleCharacteristic? bestChar;
    for (final c in characteristicList) {
      final hasWrite = c.properties.contains(CharacteristicProperty.write) ||
          c.properties.contains(CharacteristicProperty.writeWithoutResponse);
      final hasNotify = c.properties.contains(CharacteristicProperty.notify) ||
          c.properties.contains(CharacteristicProperty.indicate);
      AirocDataLogger.instance.i(
        'BLE',
        'OTA char ${c.uuid}: write=$hasWrite notify=$hasNotify  '
        'props=${c.properties}',
      );
      if (hasWrite && hasNotify) {
        bestChar = c;
        break;
      }
    }

    if (bestChar == null) {
      // Fallback to first matching characteristic even without proper properties
      bestChar = characteristicList.first;
      AirocDataLogger.instance.w(
        'BLE',
        'OTA characteristic found but missing WRITE or NOTIFY property! '
        'This may cause OTA to fail. Using ${bestChar.uuid} anyway.',
      );
    }

    _characteristic = bestChar;
    AirocDataLogger.instance.i('BLE', 'Selected characteristic: ${bestChar.uuid}');
  }

  @override
  Future<void> enableNotifications() async {
    final characteristic = _requireCharacteristic();
    if (characteristic.isSubscribed) return;

    if (characteristic.notifications.isSupported) {
      await characteristic.notifications.subscribe();
    } else if (characteristic.indications.isSupported) {
      await characteristic.indications.subscribe();
    } else {
      throw const AirocOtaProtocolException(
        'OTA characteristic does not support notifications or indications.',
      );
    }
  }

  @override
  Future<int> requestMtu(int desiredMtu) async {
    if (kIsWeb) return 23;
    try {
      return await device.requestMtu(desiredMtu);
    } on UniversalBleException catch (e) {
      if (e.code == UniversalBleErrorCode.notSupported) {
        return 23;
      }
      rethrow;
    }
  }

  @override
  Future<void> write(List<int> data, {bool withoutResponse = false}) {
    final char = _requireCharacteristic();
    // Auto-detect: if characteristic doesn't support regular WRITE,
    // fall back to WRITE_WITHOUT_RESPONSE
    final useWithoutResponse = withoutResponse ||
        (!char.properties.contains(CharacteristicProperty.write) &&
            char.properties.contains(
              CharacteristicProperty.writeWithoutResponse,
            ));
    if (useWithoutResponse && !withoutResponse) {
      AirocDataLogger.instance.v(
        'BLE',
        'Characteristic only supports writeWithoutResponse, using that mode',
      );
    }
    // Note: universal_ble uses `withResponse`, the inverse of FBP's `withoutResponse`.
    return char.write(data, withResponse: !useWithoutResponse);
  }

  @override
  Future<void> disconnect() async {
    if (await device.isConnected) {
      await device.disconnect();
    }
  }

  BleCharacteristic _requireCharacteristic() {
    final characteristic = _characteristic;
    if (characteristic == null) {
      throw const AirocOtaProtocolException(
        'OTA characteristic is not ready. Call discover() first.',
      );
    }
    return characteristic;
  }
}
