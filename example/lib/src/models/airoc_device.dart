import 'package:universal_ble/universal_ble.dart';

class AirocDevice {
  final BleDevice device;
  final String name;
  final String id;
  final int rssi;
  final bool hasOtaService;

  const AirocDevice({
    required this.device,
    required this.name,
    required this.id,
    required this.rssi,
    this.hasOtaService = false,
  });

  int get signalStrengthPercent {
    const minRssi = -100;
    const maxRssi = -50;
    final clamped = rssi.clamp(minRssi, maxRssi);
    return ((clamped - minRssi) / (maxRssi - minRssi) * 100).round();
  }
}
