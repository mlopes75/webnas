import 'package:flutter_test/flutter_test.dart';
import 'package:webnas/main.dart';

void main() {
  testWidgets('WebNasLinuxHostApp inicia corretamente', (WidgetTester tester) async {
    await tester.pumpWidget(const WebNasLinuxHostApp());
    expect(find.text('Host Nativo (antiX / BMAX B1)'), findsOneWidget);
  });
}

