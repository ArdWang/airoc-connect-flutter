// Basic widget test for the example app.

import 'package:flutter_test/flutter_test.dart';

import 'package:airoc_connect_flutter_example/main.dart';

void main() {
  testWidgets('Example app renders device scan screen',
      (WidgetTester tester) async {
    await tester.pumpWidget(const AirocOtaExampleApp());

    expect(find.text('AIROC OTA Demo'), findsOneWidget);
    expect(find.text('Scan Devices'), findsOneWidget);
  });
}
