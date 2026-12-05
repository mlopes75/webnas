import 'package:flutter_test/flutter_test.dart';
import 'package:webnas/main.dart';

void main() {
  testWidgets('WebNasApp carrega o título principal', (WidgetTester tester) async {
    await tester.pumpWidget(const WebNasApp());
    expect(find.text('WebNAS P2P'), findsOneWidget);
  });
}
