// ignore_for_file: non_constant_identifier_names
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/platform/android/android_bridge.dart';
import 'package:device_assistant/platform/generated/accessibility_api.g.dart';

class MockAccessibilityHostApi implements AccessibilityHostApi {
  bool accessibilityEnabled = true;
  bool settingsOpened = false;
  String? lastClickText;
  String? lastClickViewId;
  TapRequest? lastTap;
  SwipeRequest? lastSwipe;
  int? lastNavigationAction;
  String? activePackage = 'com.example.app';
  Uint8List? screenshotBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]);
  SomCaptureResultDto? somResult;
  UiSettledResultDto? settledResult;
  SystemInterruptStateDto? interruptState;
  bool lastPermissionResolution = false;
  String? lastInputText;
  bool? lastScrollForward;
  List<String>? protectedPackages;

  @override
  String get pigeonVar_messageChannelSuffix => '';

  @override
  BinaryMessenger? get pigeonVar_binaryMessenger => null;

  @override
  Future<bool> isAccessibilityEnabled() async => accessibilityEnabled;

  @override
  Future<bool> openAccessibilitySettings() async {
    settingsOpened = true;
    return true;
  }

  @override
  Future<bool> clickByText(String text, String? viewId) async {
    lastClickText = text;
    lastClickViewId = viewId;
    return true;
  }

  @override
  Future<void> updateProtectedPackages(List<String> packages) async {
    protectedPackages = packages;
  }

  @override
  Future<bool> injectTap(TapRequest request) async {
    lastTap = request;
    return true;
  }

  @override
  Future<bool> injectSwipe(SwipeRequest request) async {
    lastSwipe = request;
    return true;
  }

  @override
  Future<bool> performNavigation(int action) async {
    lastNavigationAction = action;
    return true;
  }

  @override
  Future<String?> getActivePackageName() async => activePackage;

  @override
  Future<Uint8List?> takeScreenCapture() async => screenshotBytes;

  @override
  Future<SomCaptureResultDto> captureScreenWithSom(
    bool annotateAllInteractive,
  ) async {
    return somResult ??
        SomCaptureResultDto(
          status: 'ok',
          redacted: false,
          screenshotJpeg: screenshotBytes,
          somMarks: [
            {
              'id': 1,
              'label': 'Button',
              'left': 10,
              'top': 20,
              'right': 100,
              'bottom': 50,
            },
          ],
        );
  }

  @override
  Future<UiSettledResultDto> waitForUiSettled(
    int quietWindowMs,
    int maxWaitMs,
  ) async {
    return settledResult ??
        UiSettledResultDto(
          settled: true,
          waitedMs: 120,
          uiTreeHash: 'hash_abc123',
        );
  }

  @override
  Future<SystemInterruptStateDto> getSystemInterruptState() async {
    return interruptState ??
        SystemInterruptStateDto(
          interrupted: false,
          interruptType: 'none',
          callState: 'idle',
          isPermissionDialog: false,
          isLowBatteryDialog: false,
        );
  }

  @override
  Future<bool> resolvePermissionModal(bool allow) async {
    lastPermissionResolution = allow;
    return true;
  }

  @override
  Future<bool> inputText(String text, String? viewId) async {
    lastInputText = text;
    return true;
  }

  @override
  Future<bool> scroll(bool forward) async {
    lastScrollForward = forward;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pigeon AccessibilityHostApi & AndroidBridge Integration', () {
    late MockAccessibilityHostApi mockApi;
    late AndroidBridge bridge;

    setUp(() {
      mockApi = MockAccessibilityHostApi();
      bridge = AndroidBridge(isAndroid: true, accessibilityApi: mockApi);
    });

    test(
      'isAccessibilityEnabled delegates to Pigeon Accessibility Host API',
      () async {
        mockApi.accessibilityEnabled = true;
        expect(await bridge.isAccessibilityEnabled(), isTrue);

        mockApi.accessibilityEnabled = false;
        expect(await bridge.isAccessibilityEnabled(), isFalse);
      },
    );

    test('clickByText passes text and viewId parameters', () async {
      final res = await bridge.clickByText('Login', viewId: 'btn_login');
      expect(res, isTrue);
      expect(mockApi.lastClickText, equals('Login'));
      expect(mockApi.lastClickViewId, equals('btn_login'));
    });

    test('injectTap passes coordinates into TapRequest DTO', () async {
      final res = await bridge.injectTap(150.5, 300.25);
      expect(res, isTrue);
      expect(mockApi.lastTap?.x, equals(150.5));
      expect(mockApi.lastTap?.y, equals(300.25));
    });

    test(
      'injectSwipe passes coordinates and duration into SwipeRequest DTO',
      () async {
        final res = await bridge.injectSwipe(
          100.0,
          500.0,
          100.0,
          100.0,
          durationMs: 400,
        );
        expect(res, isTrue);
        expect(mockApi.lastSwipe?.startX, equals(100.0));
        expect(mockApi.lastSwipe?.startY, equals(500.0));
        expect(mockApi.lastSwipe?.endX, equals(100.0));
        expect(mockApi.lastSwipe?.endY, equals(100.0));
        expect(mockApi.lastSwipe?.durationMs, equals(400));
      },
    );

    test('takeScreenCapture returns JPEG bytes from Pigeon Host API', () async {
      final bytes = await bridge.takeScreenCapture();
      expect(bytes, isNotNull);
      expect(bytes?.length, equals(4));
    });

    test(
      'captureScreenWithSom returns structured marks and screenshot',
      () async {
        final res = await bridge.captureScreenWithSom(
          annotateAllInteractive: true,
        );
        expect(res['status'], equals('ok'));
        expect(res['redacted'], isFalse);
        expect(res['jpeg_bytes'], isNotNull);
        final marks = res['som_marks'] as List;
        expect(marks.length, equals(1));
        expect(marks.first['label'], equals('Button'));
      },
    );

    test(
      'waitForUiSettled delegates to Pigeon Host API and returns settled state',
      () async {
        final res = await bridge.waitForUiSettled(
          quietWindowMs: 150,
          maxWaitMs: 1000,
        );
        expect(res['settled'], isTrue);
        expect(res['waited_ms'], equals(120));
        expect(res['ui_tree_hash'], equals('hash_abc123'));
      },
    );

    test('getSystemInterruptState returns typed interrupt details', () async {
      mockApi.interruptState = SystemInterruptStateDto(
        interrupted: true,
        interruptType: 'incoming_call',
        callState: 'ringing',
        isPermissionDialog: false,
        isLowBatteryDialog: false,
      );

      final state = await bridge.getSystemInterruptState();
      expect(state['interrupted'], isTrue);
      expect(state['interrupt_type'], equals('incoming_call'));
      expect(state['call_state'], equals('ringing'));
    });

    test(
      'resolvePermissionModal delegates decision to Pigeon Host API',
      () async {
        final res = await bridge.resolvePermissionModal(allow: true);
        expect(res, isTrue);
        expect(mockApi.lastPermissionResolution, isTrue);
      },
    );

    test(
      'inputText and scroll delegate correctly to Pigeon Host API',
      () async {
        final inputOk = await bridge.inputText(
          'Hello Pigeon',
          viewId: 'input_field',
        );
        expect(inputOk, isTrue);
        expect(mockApi.lastInputText, equals('Hello Pigeon'));

        final scrollOk = await bridge.scroll(forward: true);
        expect(scrollOk, isTrue);
        expect(mockApi.lastScrollForward, isTrue);
      },
    );

    test('DTO round-trip serialization integrity', () {
      final tap = TapRequest(x: 12.3, y: 45.6);
      final tapDecoded = TapRequest.decode(tap.encode());
      expect(tapDecoded.x, equals(12.3));
      expect(tapDecoded.y, equals(45.6));

      final swipe = SwipeRequest(
        startX: 1.0,
        startY: 2.0,
        endX: 3.0,
        endY: 4.0,
        durationMs: 250,
      );
      final swipeDecoded = SwipeRequest.decode(swipe.encode());
      expect(swipeDecoded.durationMs, equals(250));

      final settled = UiSettledResultDto(
        settled: true,
        waitedMs: 180,
        uiTreeHash: 'xyz',
      );
      final settledDecoded = UiSettledResultDto.decode(settled.encode());
      expect(settledDecoded.settled, isTrue);
      expect(settledDecoded.uiTreeHash, equals('xyz'));
    });
  });
}
