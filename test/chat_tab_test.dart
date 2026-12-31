import 'package:device_assistant/features/ui/screens/chat_tab.dart';
import 'package:device_assistant/features/ui/theme/zen_theme.dart';
import 'package:device_assistant/features/ui/widgets/adaptive_components.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChatTab Widget Tests', () {
    testWidgets('renders empty state with quick suggestion chips', (
      tester,
    ) async {
      String? sentText;

      await tester.pumpWidget(
        MaterialApp(
          theme: ZenTheme.light(),
          darkTheme: ZenTheme.dark(),
          home: Scaffold(
            body: ChatTab(
              messages: const [],
              onSendMessage: (text) async {
                sentText = text;
              },
            ),
          ),
        ),
      );

      expect(find.text('Cloud Inference Agent'), findsOneWidget);
      expect(find.text('System status'), findsOneWidget);
      expect(find.text('Take a screenshot'), findsOneWidget);

      await tester.tap(find.text('System status'));
      await tester.pumpAndSettle();

      expect(sentText, equals('System status'));
    });

    testWidgets('submits typed message via send button', (tester) async {
      String? sentText;

      await tester.pumpWidget(
        MaterialApp(
          theme: ZenTheme.dark(),
          home: Scaffold(
            body: ChatTab(
              messages: const [],
              onSendMessage: (text) async {
                sentText = text;
              },
            ),
          ),
        ),
      );

      final inputFinder = find.byType(TextField);
      expect(inputFinder, findsOneWidget);

      await tester.enterText(inputFinder, 'Open Chrome');
      await tester.tap(find.byIcon(Icons.send_rounded));
      await tester.pumpAndSettle();

      expect(sentText, equals('Open Chrome'));
    });

    testWidgets('renders user messages, assistant responses, and tool calls', (
      tester,
    ) async {
      String? dispatchedUndo;
      final messages = [
        ChatMessage(
          id: '1',
          isUser: true,
          text: 'What is my battery level?',
          timestamp: DateTime.now(),
        ),
        ChatMessage(
          id: '2',
          isUser: false,
          text: 'Your battery level is 85%.',
          timestamp: DateTime.now(),
        ),
        ChatMessage(
          id: '3',
          isUser: false,
          text: 'Executed tool: system_status',
          timestamp: DateTime.now(),
          toolData: {
            'tool': 'system_status',
            'args': <String, dynamic>{},
            'status': 'done',
          },
        ),
        ChatMessage(
          id: '4',
          isUser: false,
          text: 'Executed tool: set_volume',
          timestamp: DateTime.now(),
          toolData: {
            'tool': 'set_volume',
            'args': {'level': 70},
            'status': 'done',
            'result': {'stream': 'media', 'level_percent': 70},
          },
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: ZenTheme.light(),
          home: Scaffold(
            body: ChatTab(
              messages: messages,
              onSendMessage: (_) async {},
              onDispatchTool: (toolName, _) async {
                dispatchedUndo = toolName;
              },
            ),
          ),
        ),
      );

      expect(find.text('What is my battery level?'), findsOneWidget);
      expect(find.text('Your battery level is 85%.'), findsOneWidget);
      expect(find.text('Device Tool: system_status'), findsOneWidget);
      expect(find.text('Device Tool: set_volume'), findsOneWidget);
      expect(find.text('media: 70%'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(dispatchedUndo, equals('undo_last'));
    });
  });

  group('Adaptive Material 3 & Cupertino Theme Tests', () {
    testWidgets(
      'automatically switches between M3 SegmentedButton and Cupertino on OS',
      (tester) async {
        const segments = <AdaptiveSegment<String>>[
          AdaptiveSegment(value: 'policies', label: 'Policies'),
          AdaptiveSegment(value: 'audit', label: 'Audit Log'),
        ];

        // Linux / Android -> Material 3 SegmentedButton
        await tester.pumpWidget(
          MaterialApp(
            theme: ZenTheme.light().copyWith(platform: TargetPlatform.linux),
            home: Scaffold(
              body: AdaptiveSegmentedControl<String>(
                segments: segments,
                selected: 'policies',
                onChanged: (_) {},
              ),
            ),
          ),
        );

        expect(find.byType(SegmentedButton<String>), findsOneWidget);
        expect(
          find.byType(CupertinoSlidingSegmentedControl<String>),
          findsNothing,
        );

        // macOS / iOS -> CupertinoSlidingSegmentedControl
        await tester.pumpWidget(
          MaterialApp(
            theme: ZenTheme.dark().copyWith(platform: TargetPlatform.macOS),
            home: Scaffold(
              body: AdaptiveSegmentedControl<String>(
                segments: segments,
                selected: 'policies',
                onChanged: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byType(CupertinoSlidingSegmentedControl<String>),
          findsOneWidget,
        );
        expect(find.byType(SegmentedButton<String>), findsNothing);
      },
    );
  });
}
