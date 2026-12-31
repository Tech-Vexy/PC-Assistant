import 'package:device_assistant/features/ui/widgets/markdown_text.dart';
import 'package:device_assistant/features/ui/theme/zen_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: ZenTheme.light(),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

void main() {
  group('MarkdownText', () {
    testWidgets('renders plain text unchanged', (tester) async {
      await tester.pumpWidget(
        _wrap(const MarkdownText(data: 'Just a plain sentence.')),
      );
      expect(find.byType(MarkdownText), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders fenced code block in a container', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const MarkdownText(
            data: 'Before\n\n```dart\nvoid main() {}\n```\n\nAfter',
          ),
        ),
      );
      expect(find.byType(SelectableText), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders headings, lists and rules without error', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          const MarkdownText(
            data:
                '# Title\n\n- one\n- two\n\n1. first\n2. second\n\n---\n\nDone',
          ),
        ),
      );
      expect(find.byType(Divider), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('unclosed fence does not crash mid-stream text', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(const MarkdownText(data: 'partial **bold and ```code')),
      );
      expect(tester.takeException(), isNull);
    });
  });
}
