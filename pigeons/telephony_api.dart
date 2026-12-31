import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/generated/telephony_api.g.dart',
    kotlinOut:
        'android/app/src/main/kotlin/com/veldrine/zen_ai/TelephonyApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.veldrine.zen_ai'),
  ),
)
class SmsMessageDto {
  int id;
  String address;
  String body;
  int date;
  int type;

  SmsMessageDto({
    required this.id,
    required this.address,
    required this.body,
    required this.date,
    required this.type,
  });
}

class SmsQueryResultDto {
  String status;
  int count;
  List<SmsMessageDto?> messages;
  String? error;

  SmsQueryResultDto({
    required this.status,
    required this.count,
    required this.messages,
    this.error,
  });
}

class TelephonyActionResultDto {
  String status;
  String? phoneNumber;
  String? message;
  String? error;

  TelephonyActionResultDto({
    required this.status,
    this.phoneNumber,
    this.message,
    this.error,
  });
}

class NetworkInfoDto {
  String status;
  String networkType;
  String carrier;
  String platform;
  String? error;

  NetworkInfoDto({
    required this.status,
    required this.networkType,
    required this.carrier,
    required this.platform,
    this.error,
  });
}

@HostApi()
abstract class TelephonyHostApi {
  bool isTelephonyAvailable();

  TelephonyActionResultDto sendSms(String phoneNumber, String message);

  SmsQueryResultDto getSmsMessages(int limit);

  TelephonyActionResultDto makeCall(String phoneNumber);

  NetworkInfoDto getNetworkInfo();
}
