import 'package:ecjtu_auth/ui/widgets/log_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> pumpLogView(WidgetTester tester, List<String> lines) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: LogView(lines: lines)),
    ),
  );
}

void main() {
  group('LogView', () {
    testWidgets('空列表显示占位文案', (tester) async {
      await pumpLogView(tester, const []);

      expect(find.textContaining('暂无日志'), findsOneWidget);
    });

    testWidgets('按传入顺序渲染每一行，首行高亮', (tester) async {
      await pumpLogView(tester, const ['最新一行', '中间一行', '最旧一行']);

      expect(find.text('最新一行'), findsOneWidget);
      expect(find.text('中间一行'), findsOneWidget);
      expect(find.text('最旧一行'), findsOneWidget);

      final newest = tester.widget<Text>(find.text('最新一行'));
      final oldest = tester.widget<Text>(find.text('最旧一行'));
      expect(newest.style?.color, isNot(oldest.style?.color));
    });

    testWidgets('不引入内部滚动区域', (tester) async {
      await pumpLogView(tester, List.generate(5, (i) => 'line $i'));

      expect(find.byType(ListView), findsNothing);
      expect(find.byType(Column), findsWidgets);
    });
  });
}
