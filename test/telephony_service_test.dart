// ignore_for_file: non_constant_identifier_names
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/platform/android/telephony_service.dart';
import 'package:device_assistant/platform/generated/telephony_api.g.dart';

class MockTelephonyHostApi implements TelephonyHostApi {
  bool telephonyAvailable = true;
  TelephonyActionResultDto? sendSmsResult;
  SmsQueryResultDto? getSmsMessagesResult;
  TelephonyActionResultDto? makeCallResult;
  NetworkInfoDto? networkInfoResult;

  @override
  String get pigeonVar_messageChannelSuffix => '';

  @override
  BinaryMessenger? get pigeonVar_binaryMessenger => null;

  @override
  Future<bool> isTelephonyAvailable() async {
    return telephonyAvailable;
  }

  @override
  Future<TelephonyActionResultDto> sendSms(
    String phoneNumber,
    String message,
  ) async {
    return sendSmsResult ??
        TelephonyActionResultDto(
          status: 'sent',
          phoneNumber: phoneNumber,
          message: message,
        );
  }

  @override
  Future<SmsQueryResultDto> getSmsMessages(int limit) async {
    return getSmsMessagesResult ??
        SmsQueryResultDto(
          status: 'done',
          count: 2,
          messages: [
            SmsMessageDto(
              id: 101,
              address: '+1234567890',
              body: 'Verification code: 123456',
              date: 1700000000000,
              type: 1,
            ),
            SmsMessageDto(
              id: 102,
              address: '+1987654321',
              body: 'Hello there!',
              date: 1700001000000,
              type: 1,
            ),
          ],
        );
  }

  @override
  Future<TelephonyActionResultDto> makeCall(String phoneNumber) async {
    return makeCallResult ??
        TelephonyActionResultDto(status: 'calling', phoneNumber: phoneNumber);
  }

  @override
  Future<NetworkInfoDto> getNetworkInfo() async {
    return networkInfoResult ??
        NetworkInfoDto(
          status: 'done',
          networkType: 'mobile',
          carrier: 'T-Mobile',
          platform: 'android',
        );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pigeon TelephonyHostApi & TelephonyService Tests', () {
    late MockTelephonyHostApi mockApi;
    late TelephonyService service;

    setUp(() {
      mockApi = MockTelephonyHostApi();
      service = TelephonyService.custom(hostApi: mockApi, isAndroid: true);
    });

    test('isTelephonyAvailable delegates to Pigeon Host API', () async {
      mockApi.telephonyAvailable = true;
      expect(await service.isTelephonyAvailable(), isTrue);

      mockApi.telephonyAvailable = false;
      expect(await service.isTelephonyAvailable(), isFalse);
    });

    test('sendSmsTyped returns strongly-typed DTO', () async {
      final res = await service.sendSmsTyped(
        phoneNumber: '+15551234',
        message: 'Test message',
      );

      expect(res.status, equals('sent'));
      expect(res.phoneNumber, equals('+15551234'));
      expect(res.message, equals('Test message'));
      expect(res.error, isNull);
    });

    test(
      'sendSms returns backward-compatible Map for existing tools',
      () async {
        final res = await service.sendSms(
          phoneNumber: '+15551234',
          message: 'Test message',
        );

        expect(res['status'], equals('sent'));
        expect(res['phone_number'], equals('+15551234'));
        expect(res['message'], equals('Test message'));
      },
    );

    test('getSmsMessages returns parsed list of messages', () async {
      final res = await service.getSmsMessages(limit: 10);

      expect(res['status'], equals('done'));
      expect(res['count'], equals(2));
      final messages = res['messages'] as List;
      expect(messages.length, equals(2));
      expect(messages.first['address'], equals('+1234567890'));
      expect(messages.first['body'], equals('Verification code: 123456'));
    });

    test('makeCall delegates correctly to Pigeon Host API', () async {
      final res = await service.makeCall('+15559876');

      expect(res['status'], equals('calling'));
      expect(res['phone_number'], equals('+15559876'));
    });

    test('getNetworkInfo returns carrier and network type', () async {
      final res = await service.getNetworkInfo();

      expect(res['status'], equals('done'));
      expect(res['carrier'], equals('T-Mobile'));
      expect(res['network_type'], equals('mobile'));
      expect(res['platform'], equals('android'));
    });

    test(
      'Non-Android platform safely returns error state without calling native',
      () async {
        final desktopService = TelephonyService.custom(
          hostApi: mockApi,
          isAndroid: false,
        );

        expect(await desktopService.initialize(), isFalse);
        expect(await desktopService.isTelephonyAvailable(), isFalse);

        final sms = await desktopService.sendSms(
          phoneNumber: '123',
          message: 'hi',
        );
        expect(sms['status'], equals('error'));

        final call = await desktopService.makeCall('123');
        expect(call['status'], equals('error'));
      },
    );

    test('DTO encode/decode round-trip integrity', () {
      final dto = SmsMessageDto(
        id: 42,
        address: '+1000',
        body: 'Payload',
        date: 123456789,
        type: 1,
      );

      final encoded = dto.encode();
      final decoded = SmsMessageDto.decode(encoded);

      expect(decoded.id, equals(dto.id));
      expect(decoded.address, equals(dto.address));
      expect(decoded.body, equals(dto.body));
      expect(decoded.date, equals(dto.date));
      expect(decoded.type, equals(dto.type));
    });
  });
}
