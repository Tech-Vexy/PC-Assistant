import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/generated/device_events_api.g.dart',
    kotlinOut:
        'android/app/src/main/kotlin/com/veldrine/zen_ai/DeviceEventsApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.veldrine.zen_ai'),
  ),
)
class PackageChangedEventDto {
  String packageName;
  bool isProtected;

  PackageChangedEventDto({
    required this.packageName,
    required this.isProtected,
  });
}

class HotwordEventDto {
  String hotword;
  String? command;

  HotwordEventDto({required this.hotword, this.command});
}

class NotificationPostedDto {
  String key;
  int id;
  String packageName;
  String title;
  String text;
  String subText;
  int timestamp;
  bool canReply;
  bool otpRedacted;

  NotificationPostedDto({
    required this.key,
    required this.id,
    required this.packageName,
    required this.title,
    required this.text,
    required this.subText,
    required this.timestamp,
    required this.canReply,
    required this.otpRedacted,
  });
}

@FlutterApi()
abstract class DeviceEventsFlutterApi {
  void onActivePackageChanged(PackageChangedEventDto event);
  void onHotwordDetected(HotwordEventDto event);
  void onAudioRmsChanged(double rms);
  void onPartialTranscript(String text);
  void onTtsStateChanged(bool isSpeaking);
  void onNotificationPosted(NotificationPostedDto event);
  void onTrayAction(String action);
  void onMicrophonePermissionGranted();
}
