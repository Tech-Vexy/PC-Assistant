import 'dart:typed_data';
import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(PigeonOptions(
  dartOut: 'lib/platform/generated/accessibility_api.g.dart',
  kotlinOut:
      'android/app/src/main/kotlin/com/veldrine/zen_ai/AccessibilityApi.g.kt',
  kotlinOptions: KotlinOptions(package: 'com.veldrine.zen_ai'),
))
class TapRequest {
  double x;
  double y;

  TapRequest({required this.x, required this.y});
}

class SwipeRequest {
  double startX;
  double startY;
  double endX;
  double endY;
  int durationMs;

  SwipeRequest({
    required this.startX,
    required this.startY,
    required this.endX,
    required this.endY,
    required this.durationMs,
  });
}

class SomCaptureResultDto {
  String status;
  bool redacted;
  Uint8List? screenshotJpeg;
  List<Map<String?, Object?>?> somMarks;
  String? error;

  SomCaptureResultDto({
    required this.status,
    required this.redacted,
    this.screenshotJpeg,
    required this.somMarks,
    this.error,
  });
}

class UiSettledResultDto {
  bool settled;
  int waitedMs;
  String? uiTreeHash;

  UiSettledResultDto({
    required this.settled,
    required this.waitedMs,
    this.uiTreeHash,
  });
}

class SystemInterruptStateDto {
  bool interrupted;
  String interruptType;
  String callState;
  bool isPermissionDialog;
  bool isLowBatteryDialog;

  SystemInterruptStateDto({
    required this.interrupted,
    required this.interruptType,
    required this.callState,
    required this.isPermissionDialog,
    required this.isLowBatteryDialog,
  });
}

@HostApi()
abstract class AccessibilityHostApi {
  bool isAccessibilityEnabled();

  bool openAccessibilitySettings();

  bool clickByText(String text, String? viewId);

  void updateProtectedPackages(List<String> packages);

  @async
  bool injectTap(TapRequest request);

  @async
  bool injectSwipe(SwipeRequest request);

  bool performNavigation(int action);

  String? getActivePackageName();

  @async
  Uint8List? takeScreenCapture();

  @async
  SomCaptureResultDto captureScreenWithSom(bool annotateAllInteractive);

  @async
  UiSettledResultDto waitForUiSettled(int quietWindowMs, int maxWaitMs);

  SystemInterruptStateDto getSystemInterruptState();

  bool resolvePermissionModal(bool allow);

  bool inputText(String text, String? viewId);

  bool scroll(bool forward);
}
