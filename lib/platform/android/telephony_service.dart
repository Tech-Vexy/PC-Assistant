import 'dart:io';

import 'package:flutter/services.dart';

import '../generated/telephony_api.g.dart';

/// Android telephony service for SMS and call management.
/// Powered by type-safe Pigeon contracts ([TelephonyHostApi]) with seamless
/// backward compatibility for legacy `Map<String, dynamic>` tool consumers.
class TelephonyService {
  static TelephonyService? _instance;
  static const MethodChannel _channel = MethodChannel(
    'com.veldrine.zen_ai/bridge',
  );

  final TelephonyHostApi _hostApi;
  final bool _isAndroid;
  bool _isInitialized = false;

  TelephonyService._({TelephonyHostApi? hostApi, bool? isAndroid})
    : _hostApi = hostApi ?? TelephonyHostApi(),
      _isAndroid = isAndroid ?? Platform.isAndroid;

  static TelephonyService get instance {
    _instance ??= TelephonyService._();
    return _instance!;
  }

  /// Factory constructor for testing and mock injection
  factory TelephonyService.custom({
    TelephonyHostApi? hostApi,
    bool? isAndroid,
  }) {
    return TelephonyService._(hostApi: hostApi, isAndroid: isAndroid);
  }

  /// Initialize the telephony service
  Future<bool> initialize() async {
    if (!_isAndroid) return false;
    if (_isInitialized) return true;

    try {
      final available = await isTelephonyAvailable();
      _isInitialized = available;
      return _isInitialized;
    } catch (_) {
      return false;
    }
  }

  /// Send SMS message using strongly-typed Pigeon host API
  Future<TelephonyActionResultDto> sendSmsTyped({
    required String phoneNumber,
    required String message,
  }) async {
    if (!_isAndroid) {
      return TelephonyActionResultDto(
        status: 'error',
        phoneNumber: phoneNumber,
        error: 'SMS not supported on this platform',
      );
    }

    try {
      return await _hostApi.sendSms(phoneNumber, message);
    } catch (e) {
      // Fallback to legacy channel if needed
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'sendSms',
          {'phoneNumber': phoneNumber, 'message': message},
        );
        if (res != null) {
          return TelephonyActionResultDto(
            status: res['status'] as String? ?? 'sent',
            phoneNumber: res['phone_number'] as String? ?? phoneNumber,
            message: res['message'] as String? ?? message,
            error: res['error'] as String?,
          );
        }
      } catch (_) {}

      return TelephonyActionResultDto(
        status: 'error',
        phoneNumber: phoneNumber,
        error: e.toString(),
      );
    }
  }

  /// Send SMS message (backward compatible `Map<String, dynamic>` format)
  Future<Map<String, dynamic>> sendSms({
    required String phoneNumber,
    required String message,
  }) async {
    final dto = await sendSmsTyped(phoneNumber: phoneNumber, message: message);
    return {
      'status': dto.status,
      if (dto.phoneNumber != null) 'phone_number': dto.phoneNumber,
      if (dto.message != null) 'message': dto.message,
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Query SMS messages from inbox using strongly-typed Pigeon host API
  Future<SmsQueryResultDto> getSmsMessagesTyped({
    String kind = 'inbox',
    int limit = 50,
  }) async {
    if (!_isAndroid) {
      return SmsQueryResultDto(
        status: 'error',
        count: 0,
        messages: const [],
        error: 'SMS query not supported on this platform',
      );
    }

    try {
      return await _hostApi.getSmsMessages(limit);
    } catch (e) {
      // Fallback to legacy channel if needed
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'getSmsMessages',
          {'limit': limit},
        );
        if (res != null) {
          final rawMessages = res['messages'] as List<dynamic>? ?? [];
          final parsed = rawMessages.map((item) {
            final map = Map<String, dynamic>.from(item as Map);
            return SmsMessageDto(
              id: (map['id'] as num?)?.toInt() ?? 0,
              address: map['address'] as String? ?? '',
              body: map['body'] as String? ?? '',
              date: (map['date'] as num?)?.toInt() ?? 0,
              type: (map['type'] as num?)?.toInt() ?? 1,
            );
          }).toList();
          return SmsQueryResultDto(
            status: res['status'] as String? ?? 'done',
            count: (res['count'] as num?)?.toInt() ?? parsed.length,
            messages: parsed,
            error: res['error'] as String?,
          );
        }
      } catch (_) {}

      return SmsQueryResultDto(
        status: 'error',
        count: 0,
        messages: const [],
        error: e.toString(),
      );
    }
  }

  /// Query SMS messages (backward compatible `Map<String, dynamic>` format)
  Future<Map<String, dynamic>> getSmsMessages({
    String kind = 'inbox',
    int limit = 50,
  }) async {
    final dto = await getSmsMessagesTyped(kind: kind, limit: limit);
    return {
      'status': dto.status,
      'count': dto.count,
      'messages': dto.messages
          .whereType<SmsMessageDto>()
          .map(
            (m) => {
              'id': m.id,
              'address': m.address,
              'body': m.body,
              'date': m.date,
              'type': m.type,
            },
          )
          .toList(),
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Make a phone call using strongly-typed Pigeon host API
  Future<TelephonyActionResultDto> makeCallTyped(String phoneNumber) async {
    if (!_isAndroid) {
      return TelephonyActionResultDto(
        status: 'error',
        phoneNumber: phoneNumber,
        error: 'Calls not supported on this platform',
      );
    }

    try {
      return await _hostApi.makeCall(phoneNumber);
    } catch (e) {
      // Fallback to legacy channel if needed
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'makeCall',
          {'phoneNumber': phoneNumber},
        );
        if (res != null) {
          return TelephonyActionResultDto(
            status: res['status'] as String? ?? 'calling',
            phoneNumber: res['phone_number'] as String? ?? phoneNumber,
            error: res['error'] as String?,
          );
        }
      } catch (_) {}

      return TelephonyActionResultDto(
        status: 'error',
        phoneNumber: phoneNumber,
        error: e.toString(),
      );
    }
  }

  /// Make a phone call (backward compatible `Map<String, dynamic>` format)
  Future<Map<String, dynamic>> makeCall(String phoneNumber) async {
    final dto = await makeCallTyped(phoneNumber);
    return {
      'status': dto.status,
      'phone_number': dto.phoneNumber ?? phoneNumber,
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Get network information using strongly-typed Pigeon host API
  Future<NetworkInfoDto> getNetworkInfoTyped() async {
    if (!_isAndroid) {
      return NetworkInfoDto(
        status: 'error',
        networkType: 'none',
        carrier: 'none',
        platform: 'unknown',
        error: 'Network info not supported on this platform',
      );
    }

    try {
      return await _hostApi.getNetworkInfo();
    } catch (e) {
      // Fallback to legacy channel if needed
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'getNetworkInfo',
        );
        if (res != null) {
          return NetworkInfoDto(
            status: res['status'] as String? ?? 'done',
            networkType: res['network_type'] as String? ?? 'mobile',
            carrier: res['carrier'] as String? ?? 'unknown',
            platform: res['platform'] as String? ?? 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}

      return NetworkInfoDto(
        status: 'error',
        networkType: 'unknown',
        carrier: 'unknown',
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Get network information (backward compatible `Map<String, dynamic>` format)
  Future<Map<String, dynamic>> getNetworkInfo() async {
    final dto = await getNetworkInfoTyped();
    return {
      'status': dto.status,
      'network_type': dto.networkType,
      'carrier': dto.carrier,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Check if telephony features are available
  Future<bool> isTelephonyAvailable() async {
    if (!_isAndroid) return false;
    try {
      return await _hostApi.isTelephonyAvailable();
    } catch (_) {
      try {
        final res = await _channel.invokeMethod<bool>('isTelephonyAvailable');
        return res ?? false;
      } catch (_) {
        return false;
      }
    }
  }
}
