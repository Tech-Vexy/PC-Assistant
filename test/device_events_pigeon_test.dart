import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/platform/android/android_bridge.dart';
import 'package:device_assistant/platform/generated/device_events_api.g.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pigeon DeviceEventsFlutterApi & Stream Integration', () {
    late AndroidBridge bridge;

    setUp(() {
      bridge = AndroidBridge(isAndroid: true);
    });

    test('PackageChangedEventDto delivers to activePackageStream and shieldAlertStream', () async {
      final activePackageFuture = bridge.activePackageStream.first;
      final shieldAlertFuture = bridge.shieldAlertStream.first;

      final handler = DeviceEventsFlutterApi.pigeonChannelCodec;
      expect(handler, isNotNull);

      bridge.emitTestActivePackage('com.android.stk', isProtected: true);

      expect(await activePackageFuture, equals('com.android.stk'));
      expect(await shieldAlertFuture, equals('com.android.stk'));
    });

    test(
      'NotificationPostedDto delivers to notificationPostedStream',
      () async {
        final notifFuture = bridge.notificationPostedStream.first;

        bridge.emitTestNotificationPosted({
          'key': 'notif_100',
          'id': 100,
          'packageName': 'com.whatsapp',
          'title': 'Alice',
          'text': 'Hello!',
          'subText': '',
          'timestamp': 1700000000000,
          'canReply': true,
          'otpRedacted': false,
        });

        final received = await notifFuture;
        expect(received['packageName'], equals('com.whatsapp'));
        expect(received['title'], equals('Alice'));
        expect(received['text'], equals('Hello!'));
        expect(received['canReply'], isTrue);
      },
    );

    test('DTO encode/decode round-trip integrity for DeviceEvents', () {
      final pkgEvent = PackageChangedEventDto(
        packageName: 'com.banking.app',
        isProtected: true,
      );
      final decodedPkg = PackageChangedEventDto.decode(pkgEvent.encode());
      expect(decodedPkg.packageName, equals('com.banking.app'));
      expect(decodedPkg.isProtected, isTrue);

      final hotwordEvent = HotwordEventDto(
        hotword: 'hey assistant',
        command: 'navigate home',
      );
      final decodedHotword = HotwordEventDto.decode(hotwordEvent.encode());
      expect(decodedHotword.hotword, equals('hey assistant'));
      expect(decodedHotword.command, equals('navigate home'));

      final notifDto = NotificationPostedDto(
        key: 'key_1',
        id: 42,
        packageName: 'com.slack',
        title: 'Team Update',
        text: 'Review ready',
        subText: 'Engineering',
        timestamp: 1699999999,
        canReply: true,
        otpRedacted: false,
      );
      final decodedNotif = NotificationPostedDto.decode(notifDto.encode());
      expect(decodedNotif.key, equals('key_1'));
      expect(decodedNotif.id, equals(42));
      expect(decodedNotif.title, equals('Team Update'));
      expect(decodedNotif.canReply, isTrue);
    });
  });
}
