import 'dart:io';

import 'package:flutter/services.dart';

import '../android/android_bridge.dart';
import '../desktop/desktop_driver.dart';

/// Signature for injectable OS command execution used by desktop operations.
typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Cross-platform hardware, media, clipboard, storage, network, and OS settings
/// operations across Android, Linux, Windows, and macOS.
class DeviceOperationsService {
  final AndroidBridge? androidBridge;
  final DesktopDriver? desktopDriver;
  final CommandRunner _runCommand;
  final Future<String?> Function() _readClipboard;
  final Future<void> Function(String text) _writeClipboard;
  final Future<bool> Function()? _lockStateProbe;
  final String _operatingSystem;

  DeviceOperationsService({
    this.androidBridge,
    this.desktopDriver,
    CommandRunner? commandRunner,
    Future<String?> Function()? readClipboard,
    Future<void> Function(String text)? writeClipboard,
    this._lockStateProbe,
    String? operatingSystem,
  }) : _runCommand = commandRunner ?? _defaultCommandRunner,
       _readClipboard = readClipboard ?? _defaultReadClipboard,
       _writeClipboard = writeClipboard ?? _defaultWriteClipboard,
       _operatingSystem = operatingSystem ?? Platform.operatingSystem;

  bool get _isAndroid =>
      _operatingSystem == 'android' || (androidBridge?.isAndroid ?? false);

  static Future<ProcessResult> _defaultCommandRunner(
    String executable,
    List<String> arguments,
  ) {
    return Process.run(executable, arguments).timeout(
      const Duration(seconds: 6),
      onTimeout: () => ProcessResult(0, 124, '', 'Command timed out'),
    );
  }

  static Future<String?> _defaultReadClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  static Future<void> _defaultWriteClipboard(String text) {
    return Clipboard.setData(ClipboardData(text: text));
  }

  // ── CLIPBOARD ──────────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> getClipboard() async {
    final text = await _readClipboard();
    return {
      'status': 'done',
      'has_text': text != null && text.isNotEmpty,
      'text': text ?? '',
    };
  }

  Future<Map<String, dynamic>> setClipboard(String text) async {
    final previous = await _readClipboard();
    await _writeClipboard(text);
    return {'status': 'done', 'length': text.length, 'previous_text': previous};
  }

  // ── BATTERY & POWER ────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> getBatteryStatus() async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.getBatteryStatus();
    }

    if (_operatingSystem == 'linux') {
      try {
        final powerDir = Directory('/sys/class/power_supply');
        if (await powerDir.exists()) {
          final entries = await powerDir.list().toList();
          for (final entry in entries) {
            final name = entry.uri.pathSegments
                .where((s) => s.isNotEmpty)
                .lastOrNull;
            if (name != null && name.startsWith('BAT')) {
              final capFile = File('${entry.path}/capacity');
              final statFile = File('${entry.path}/status');
              final pct = await capFile.exists()
                  ? int.tryParse((await capFile.readAsString()).trim())
                  : null;
              final state = await statFile.exists()
                  ? (await statFile.readAsString()).trim().toLowerCase()
                  : 'unknown';
              return {
                'status': 'done',
                'percentage': pct ?? -1,
                'is_charging': state == 'charging' || state == 'full',
                'power_state': state,
                'platform': 'linux',
              };
            }
          }
        }
        return {
          'status': 'done',
          'percentage': 100,
          'is_charging': true,
          'power_source': 'ac_desktop',
          'platform': 'linux',
        };
      } catch (e) {
        return {'status': 'error', 'error': e.toString()};
      }
    }

    if (_operatingSystem == 'windows') {
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        r'$ErrorActionPreference = "Stop"; '
            r'try { $b = Get-CimInstance Win32_Battery -ErrorAction Stop; '
            r'if ($b) { "$($b.EstimatedChargeRemaining)|$($b.BatteryStatus)" } '
            r'else { "AC" } } catch { exit 1 }',
      ]);
      if (res.exitCode != 0) {
        final error = res.stderr.toString().trim();
        return {
          'status': 'error',
          'error': error.isEmpty ? 'Windows battery query failed' : error,
        };
      }
      final out = res.stdout.toString().trim();
      if (out == 'AC') {
        return {
          'status': 'done',
          'percentage': 100,
          'is_charging': true,
          'power_source': 'ac_desktop',
          'platform': 'windows',
        };
      }
      if (out.isEmpty) {
        return {
          'status': 'error',
          'error': 'Windows battery query returned no data',
        };
      }
      final parts = out.split('|');
      final pct = parts.length == 2 ? int.tryParse(parts[0]) : null;
      final code = parts.length == 2 ? int.tryParse(parts[1]) : null;
      if (pct == null || pct < 0 || pct > 100 || code == null) {
        return {
          'status': 'error',
          'error': 'Could not parse Windows battery data',
        };
      }
      return {
        'status': 'done',
        'percentage': pct,
        'is_charging':
            code == 2 || code == 6 || code == 7 || code == 8 || code == 9,
        'platform': 'windows',
      };
    }

    if (_operatingSystem == 'macos') {
      final res = await _runCommand('pmset', ['-g', 'batt']);
      final out = res.stdout.toString();
      final match = RegExp(r'(\d+)%').firstMatch(out);
      final pct = match != null ? int.tryParse(match.group(1)!) ?? -1 : 100;
      return {
        'status': 'done',
        'percentage': pct,
        'is_charging': out.contains('AC Power') && !out.contains('discharging'),
        'platform': 'macos',
      };
    }

    return {'status': 'error', 'error': 'Unsupported platform'};
  }

  // ── STORAGE & MEMORY ───────────────────────────────────────────────────────

  Future<Map<String, dynamic>> getStorageInfo() async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.getStorageInfo();
    }

    if (_operatingSystem == 'linux' || _operatingSystem == 'macos') {
      final df = await _runCommand('df', ['-k', '/']);
      if (df.exitCode != 0) {
        final error = df.stderr.toString().trim();
        return {
          'status': 'error',
          'error': error.isEmpty ? 'Disk usage query failed' : error,
        };
      }
      final lines = df.stdout.toString().trim().split('\n');
      if (lines.length >= 2) {
        final cols = lines.last.trim().split(RegExp(r'\s+'));
        if (cols.length >= 5) {
          final totalKb = double.tryParse(cols[1]);
          final availKb = double.tryParse(cols[3]);
          if (totalKb == null ||
              availKb == null ||
              !totalKb.isFinite ||
              !availKb.isFinite ||
              totalKb <= 0 ||
              availKb < 0 ||
              availKb > totalKb) {
            return {'status': 'error', 'error': 'Could not parse disk metrics'};
          }
          final totalGb =
              ((totalKb / (1024 * 1024)) * 100).roundToDouble() / 100;
          final availGb =
              ((availKb / (1024 * 1024)) * 100).roundToDouble() / 100;
          final usedPct = totalKb > 0
              ? (((totalKb - availKb) * 1000 / totalKb).roundToDouble() / 10)
              : 0.0;
          return {
            'status': 'done',
            'storage_total_gb': totalGb,
            'storage_available_gb': availGb,
            'storage_used_percent': usedPct,
            'platform': _operatingSystem,
          };
        }
      }
      return {'status': 'error', 'error': 'Could not parse disk metrics'};
    }

    if (_operatingSystem == 'windows') {
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        r'$d = Get-PSDrive C; "$($d.Used)|$($d.Free)"',
      ]);
      if (res.exitCode != 0) {
        final error = res.stderr.toString().trim();
        return {
          'status': 'error',
          'error': error.isEmpty ? 'Windows storage query failed' : error,
        };
      }
      final parts = res.stdout.toString().trim().split('|');
      if (parts.length == 2) {
        final used = double.tryParse(parts[0]);
        final free = double.tryParse(parts[1]);
        if (used == null ||
            free == null ||
            !used.isFinite ||
            !free.isFinite ||
            used < 0 ||
            free < 0) {
          return {
            'status': 'error',
            'error': 'Could not parse Windows storage metrics',
          };
        }
        final total = used + free;
        if (!total.isFinite || total <= 0) {
          return {
            'status': 'error',
            'error': 'Windows storage capacity is unavailable',
          };
        }
        return {
          'status': 'done',
          'storage_total_gb':
              ((total / 1073741824) * 100).roundToDouble() / 100,
          'storage_available_gb':
              ((free / 1073741824) * 100).roundToDouble() / 100,
          'storage_used_percent': total > 0
              ? (((used * 1000) / total).roundToDouble() / 10)
              : 0.0,
          'platform': 'windows',
        };
      }
    }

    return {'status': 'error', 'error': 'Storage info unavailable'};
  }

  // ── AUDIO VOLUME & RINGER ──────────────────────────────────────────────────

  Future<Map<String, dynamic>> getVolume({String stream = 'media'}) async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.getVolume(stream: stream);
    }

    if (_operatingSystem == 'linux') {
      final pactl = await _runCommand('pactl', [
        'get-sink-volume',
        '@DEFAULT_SINK@',
      ]);
      if (pactl.exitCode == 0) {
        final match = RegExp(r'(\d+)%').firstMatch(pactl.stdout.toString());
        final muteRes = await _runCommand('pactl', [
          'get-sink-mute',
          '@DEFAULT_SINK@',
        ]);
        final muted = muteRes.stdout.toString().toLowerCase().contains('yes');
        return {
          'status': 'done',
          'stream': stream,
          'level_percent': match != null
              ? int.tryParse(match.group(1)!) ?? 0
              : 0,
          'is_muted': muted,
          'platform': 'linux',
        };
      }
      final amixer = await _runCommand('amixer', ['get', 'Master']);
      if (amixer.exitCode == 0) {
        final match = RegExp(r'\[(\d+)%\]')
            .firstMatch(amixer.stdout.toString());
        return {
          'status': 'done',
          'stream': stream,
          'level_percent': match != null
              ? int.tryParse(match.group(1)!) ?? 0
              : 0,
          'is_muted': amixer.stdout.toString().contains('[off]'),
          'platform': 'linux',
        };
      }
    }

    if (_operatingSystem == 'macos') {
      final res = await _runCommand('osascript', [
        '-e',
        'output volume of (get volume settings)',
      ]);
      if (res.exitCode == 0) {
        return {
          'status': 'done',
          'stream': stream,
          'level_percent': int.tryParse(res.stdout.toString().trim()) ?? 0,
          'platform': 'macos',
        };
      }
    }

    return {
      'status': 'error',
      'error': 'Volume inspection not supported on $_operatingSystem',
    };
  }

  Future<Map<String, dynamic>> setVolume({
    String stream = 'media',
    int? level,
    String? action,
  }) async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.setVolume(
        stream: stream,
        level: level,
        action: action,
      );
    }

    final clamped = level?.clamp(0, 100);
    final act = action?.toLowerCase();

    if (_operatingSystem == 'linux') {
      final prev = await getVolume(stream: stream);
      final prevLevel = prev['level_percent'] as int?;

      ProcessResult res;
      if (act == 'mute' || act == 'unmute') {
        res = await _runCommand('pactl', [
          'set-sink-mute',
          '@DEFAULT_SINK@',
          act == 'mute' ? '1' : '0',
        ]);
      } else if (act == 'up' || act == 'raise' || act == 'increase') {
        res = await _runCommand('pactl', [
          'set-sink-volume',
          '@DEFAULT_SINK@',
          '+10%',
        ]);
      } else if (act == 'down' || act == 'lower' || act == 'decrease') {
        res = await _runCommand('pactl', [
          'set-sink-volume',
          '@DEFAULT_SINK@',
          '-10%',
        ]);
      } else if (clamped != null) {
        res = await _runCommand('pactl', [
          'set-sink-volume',
          '@DEFAULT_SINK@',
          '$clamped%',
        ]);
        if (res.exitCode != 0) {
          res = await _runCommand('amixer', ['sset', 'Master', '$clamped%']);
        }
      } else {
        return {'status': 'error', 'error': 'Provide level (0-100) or action'};
      }

      if (res.exitCode == 0) {
        return {
          'status': 'done',
          'stream': stream,
          'previous_level_percent': ?prevLevel,
          'level_percent': ?clamped,
          'action': ?act,
          'platform': 'linux',
        };
      }
      return {'status': 'error', 'error': res.stderr.toString().trim()};
    }

    if (_operatingSystem == 'macos') {
      if (act == 'mute' || act == 'unmute') {
        final res = await _runCommand('osascript', [
          '-e',
          'set volume ${act == 'mute' ? 'with' : 'without'} output muted',
        ]);
        return {
          'status': res.exitCode == 0 ? 'done' : 'error',
          'action': act,
          'platform': 'macos',
        };
      }
      if (clamped != null) {
        final res = await _runCommand('osascript', [
          '-e',
          'set volume output volume $clamped',
        ]);
        return {
          'status': res.exitCode == 0 ? 'done' : 'error',
          'level_percent': clamped,
          'platform': 'macos',
        };
      }
    }

    if (_operatingSystem == 'windows') {
      final keyCode = act == 'mute'
          ? 173
          : (act == 'down' || act == 'lower')
          ? 174
          : 175;
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '(New-Object -ComObject WScript.Shell).SendKeys([char]$keyCode)',
      ]);
      return {
        'status': res.exitCode == 0 ? 'done' : 'error',
        'action': act ?? 'adjust',
        'platform': 'windows',
      };
    }

    return {'status': 'error', 'error': 'Volume control unavailable'};
  }

  Future<Map<String, dynamic>> setRingerMode(String mode) async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.setRingerMode(mode);
    }
    if (mode.toLowerCase() == 'silent' || mode.toLowerCase() == 'mute') {
      return setVolume(action: 'mute');
    }
    return setVolume(action: 'unmute');
  }

  // ── MEDIA PLAYBACK CONTROL ─────────────────────────────────────────────────

  Future<Map<String, dynamic>> controlMedia(String command) async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.controlMedia(command);
    }

    final normalized = command.toLowerCase().trim();
    if (_operatingSystem == 'linux') {
      final playerCmd = switch (normalized) {
        'play' => 'play',
        'pause' => 'pause',
        'next' || 'skip' => 'next',
        'previous' || 'prev' => 'previous',
        'stop' => 'stop',
        _ => 'play-pause',
      };
      final res = await _runCommand('playerctl', [playerCmd]);
      if (res.exitCode == 0) {
        return {'status': 'done', 'command': normalized, 'engine': 'playerctl'};
      }
      final xdoKey = switch (normalized) {
        'next' || 'skip' => 'XF86AudioNext',
        'previous' || 'prev' => 'XF86AudioPrev',
        'stop' => 'XF86AudioStop',
        _ => 'XF86AudioPlay',
      };
      final xdo = await _runCommand('xdotool', ['key', xdoKey]);
      if (xdo.exitCode == 0) {
        return {'status': 'done', 'command': normalized, 'engine': 'xdotool'};
      }
    }

    if (_operatingSystem == 'windows') {
      final vk = switch (normalized) {
        'next' || 'skip' => 176,
        'previous' || 'prev' => 177,
        'stop' => 178,
        _ => 179,
      };
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '(New-Object -ComObject WScript.Shell).SendKeys([char]$vk)',
      ]);
      if (res.exitCode == 0) {
        return {'status': 'done', 'command': normalized, 'platform': 'windows'};
      }
    }

    if (desktopDriver != null) {
      final key = switch (normalized) {
        'next' || 'skip' => 'MediaTrackNext',
        'previous' || 'prev' => 'MediaTrackPrevious',
        'stop' => 'MediaStop',
        _ => 'MediaPlayPause',
      };
      final ok = await desktopDriver!.pressKey(key);
      if (ok) {
        return {
          'status': 'done',
          'command': normalized,
          'engine': 'cua-driver',
        };
      }
    }

    return {'status': 'error', 'error': 'No active media player controller'};
  }

  // ── DISPLAY BRIGHTNESS ─────────────────────────────────────────────────────

  Future<Map<String, dynamic>> setBrightness({int? level, bool? auto}) async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.setBrightness(level: level, auto: auto);
    }

    final clamped = (level ?? 70).clamp(1, 100);

    if (_operatingSystem == 'linux') {
      final bctl = await _runCommand('brightnessctl', ['set', '$clamped%']);
      if (bctl.exitCode == 0) {
        return {
          'status': 'done',
          'level_percent': clamped,
          'engine': 'brightnessctl',
        };
      }
      final gdbus = await _runCommand('gdbus', [
        'call',
        '--session',
        '--dest',
        'org.gnome.SettingsDaemon.Power',
        '--object-path',
        '/org/gnome/SettingsDaemon/Power',
        '--method',
        'org.freedesktop.DBus.Properties.Set',
        'org.gnome.SettingsDaemon.Power.Screen',
        'Brightness',
        '<int32 $clamped>',
      ]);
      if (gdbus.exitCode == 0) {
        return {
          'status': 'done',
          'level_percent': clamped,
          'engine': 'gnome-power',
        };
      }
    }

    if (_operatingSystem == 'windows') {
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '(Get-WmiObject -Namespace root/WMI -Class '
            'WmiMonitorBrightnessMethods).WmiSetBrightness(1,$clamped)',
      ]);
      if (res.exitCode == 0) {
        return {
          'status': 'done',
          'level_percent': clamped,
          'platform': 'windows',
        };
      }
    }

    return {
      'status': 'error',
      'error': 'Hardware backlight adjustment not available on this display',
    };
  }

  // ── URL, FILE PATH & SYSTEM SETTINGS ───────────────────────────────────────

  Future<Map<String, dynamic>> openUrl(String url) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return {'status': 'error', 'error': 'url is required'};
    }
    final normalized =
        trimmed.contains('://') ||
            trimmed.startsWith('mailto:') ||
            trimmed.startsWith('tel:') ||
            trimmed.startsWith('geo:')
        ? trimmed
        : 'https://$trimmed';

    if (_isAndroid && androidBridge != null) {
      final ok = await androidBridge!.launchSystemIntent(
        action: 'view',
        uri: normalized,
      );
      return {
        'status': ok ? 'done' : 'error',
        'url': normalized,
        if (!ok) 'error': 'Failed to open URL on Android',
      };
    }

    final ProcessResult res;
    if (_operatingSystem == 'linux') {
      res = await _runCommand('xdg-open', [normalized]);
    } else if (_operatingSystem == 'macos') {
      res = await _runCommand('open', [normalized]);
    } else if (_operatingSystem == 'windows') {
      res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        'Start-Process "$normalized"',
      ]);
    } else {
      return {'status': 'error', 'error': 'Unsupported platform'};
    }

    return {
      'status': res.exitCode == 0 ? 'done' : 'error',
      'url': normalized,
      if (res.exitCode != 0) 'error': res.stderr.toString().trim(),
    };
  }

  Future<Map<String, dynamic>> openPath(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return {'status': 'error', 'error': 'path is required'};
    }
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    final expanded = trimmed.startsWith('~/') && home.isNotEmpty
        ? '$home${trimmed.substring(1)}'
        : trimmed;

    final ProcessResult res;
    if (_operatingSystem == 'linux') {
      res = await _runCommand('xdg-open', [expanded]);
    } else if (_operatingSystem == 'macos') {
      res = await _runCommand('open', [expanded]);
    } else if (_operatingSystem == 'windows') {
      res = await _runCommand('explorer.exe', [expanded]);
    } else {
      return {'status': 'error', 'error': 'open_path is supported on Desktop'};
    }

    return {
      'status': res.exitCode == 0 ? 'done' : 'error',
      'path': expanded,
      if (res.exitCode != 0) 'error': res.stderr.toString().trim(),
    };
  }

  Future<Map<String, dynamic>> openSystemSettings({String? panel}) async {
    final target = panel?.toLowerCase().trim();
    if (_isAndroid && androidBridge != null) {
      final ok = await androidBridge!.openSystemSettings(panel: target);
      return {'status': ok ? 'done' : 'error', 'panel': target ?? 'main'};
    }

    if (_operatingSystem == 'linux') {
      final args = target != null && target.isNotEmpty ? [target] : <String>[];
      final res = await _runCommand('gnome-control-center', args);
      if (res.exitCode == 0) {
        return {'status': 'done', 'panel': target ?? 'main'};
      }
      final kde = await _runCommand('systemsettings', []);
      return {
        'status': kde.exitCode == 0 ? 'done' : 'error',
        'panel': target ?? 'main',
      };
    }

    if (_operatingSystem == 'windows') {
      final uri = switch (target) {
        'wifi' || 'network' => 'ms-settings:network-wifi',
        'bluetooth' => 'ms-settings:bluetooth',
        'sound' || 'volume' => 'ms-settings:sound',
        'display' || 'brightness' => 'ms-settings:display',
        'battery' || 'power' => 'ms-settings:powersleep',
        'storage' => 'ms-settings:storagesense',
        'apps' => 'ms-settings:appsfeatures',
        _ => 'ms-settings:',
      };
      final res = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        'Start-Process "$uri"',
      ]);
      return {
        'status': res.exitCode == 0 ? 'done' : 'error',
        'panel': target ?? 'main',
      };
    }

    if (_operatingSystem == 'macos') {
      final res = await _runCommand('open', ['-a', 'System Settings']);
      return {
        'status': res.exitCode == 0 ? 'done' : 'error',
        'panel': target ?? 'main',
      };
    }

    return {'status': 'error', 'error': 'Unsupported platform'};
  }

  // ── LOCK SCREEN, SECURE UNLOCK & DEVICE ADMIN STATUS ───────────────────────

  /// Fast check of whether the OS screen lock / keyguard is currently engaged.
  /// On Desktop without an injected [_lockStateProbe], returns `false` unless
  /// queried via [getDeviceAdminStatus] so fast tool calls never spawn
  /// background subprocesses on every turn.
  Future<bool> isDeviceLocked() async {
    if (_lockStateProbe != null) {
      return _lockStateProbe();
    }
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.isDeviceLocked();
    }
    return false;
  }

  /// Queries comprehensive Device Admin, OS lockscreen security, biometric
  /// capability, storage encryption, and brute-force freeze status.
  Future<Map<String, dynamic>> getDeviceAdminStatus({
    bool assistantUnlockEnabled = true,
  }) async {
    if (_isAndroid && androidBridge != null) {
      final res = await androidBridge!.getDeviceAdminStatus();
      return {...res, 'lockscreen_tool_policy': 'safe_hands_free_only'};
    }

    if (_operatingSystem == 'linux') {
      final uidRes = await _runCommand('id', ['-u']);
      final grpRes = await _runCommand('id', ['-Gn']);
      final uid = int.tryParse(uidRes.stdout.toString().trim()) ?? -1;
      final groups = grpRes.stdout
          .toString()
          .trim()
          .split(RegExp(r'\s+'))
          .where((g) => g.isNotEmpty)
          .toSet();
      final isAdmin =
          uid == 0 ||
          groups.contains('sudo') ||
          groups.contains('wheel') ||
          groups.contains('adm');

      var isLocked = false;
      if (_lockStateProbe != null) {
        isLocked = await _lockStateProbe();
      } else {
        final sessionRes = await _runCommand('loginctl', [
          'show-session',
          '-p',
          'LockedHint',
        ]);
        isLocked = sessionRes.stdout.toString().toLowerCase().contains(
          'lockedhint=yes',
        );
      }

      final blkRes = await _runCommand('lsblk', ['-no', 'TYPE']);
      final encrypted = blkRes.stdout
          .toString()
          .split('\n')
          .any((l) => l.trim() == 'crypt');

      return {
        'status': 'done',
        'platform': 'linux',
        'is_device_admin_active': isAdmin,
        'is_root_process': uid == 0,
        'admin_groups': groups.toList(),
        'is_device_locked': isLocked,
        'is_device_secure': true,
        'storage_encrypted': encrypted,
        'assistant_unlock_enabled': assistantUnlockEnabled,
        'lockscreen_tool_policy': 'safe_hands_free_only',
        'security_warnings': <String>[],
      };
    }

    if (_operatingSystem == 'windows') {
      final adminRes = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '([Security.Principal.WindowsPrincipal]'
            '[Security.Principal.WindowsIdentity]::GetCurrent())'
            '.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)',
      ]);
      final isAdmin = adminRes.stdout.toString().trim().toLowerCase() == 'true';
      final lockRes = await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '(Get-Process -Name LogonUI -ErrorAction SilentlyContinue) -ne \$null',
      ]);
      final isLocked = _lockStateProbe != null
          ? await _lockStateProbe()
          : lockRes.stdout.toString().trim().toLowerCase() == 'true';

      return {
        'status': 'done',
        'platform': 'windows',
        'is_device_admin_active': isAdmin,
        'is_device_locked': isLocked,
        'is_device_secure': true,
        'assistant_unlock_enabled': assistantUnlockEnabled,
        'lockscreen_tool_policy': 'safe_hands_free_only',
        'security_warnings': <String>[],
      };
    }

    if (_operatingSystem == 'macos') {
      final grpRes = await _runCommand('groups', []);
      final isAdmin = grpRes.stdout.toString().split(' ').contains('admin');
      final fdeRes = await _runCommand('fdesetup', ['isactive']);
      final encrypted =
          fdeRes.exitCode == 0 &&
          fdeRes.stdout.toString().trim().toLowerCase() == 'true';
      final isLocked = _lockStateProbe != null
          ? await _lockStateProbe()
          : false;

      return {
        'status': 'done',
        'platform': 'macos',
        'is_device_admin_active': isAdmin,
        'is_device_locked': isLocked,
        'is_device_secure': true,
        'storage_encrypted': encrypted,
        'assistant_unlock_enabled': assistantUnlockEnabled,
        'lockscreen_tool_policy': 'safe_hands_free_only',
        'security_warnings': <String>[],
      };
    }

    return {'status': 'error', 'error': 'Unsupported platform'};
  }

  /// Wakes the display and invokes the native OS unlock mechanism without
  /// ever storing or typing passwords/PINs.
  ///
  /// - Android: `KeyguardManager.requestDismissKeyguard` (hands-free with
  ///   Face Unlock / Extend Unlock / Trusted Watch, or native Biometric
  ///   prompt; refuses unsecured swipe screens and brute-force freeze).
  /// - Desktop: wakes display so native OS PAM / Windows Hello / Touch ID /
  ///   Apple Watch Auto Unlock prompts the owner directly.
  Future<Map<String, dynamic>> unlockDevice({
    bool assistantUnlockEnabled = true,
  }) async {
    if (!assistantUnlockEnabled) {
      return {
        'status': 'disabled_by_policy',
        'error': 'Assistant unlock requests are disabled in Privacy Shield.',
      };
    }

    if (_isAndroid && androidBridge != null) {
      return androidBridge!.unlockDevice();
    }

    if (_operatingSystem == 'linux') {
      await _runCommand('xset', ['dpms', 'force', 'on']);
      final dbus = await _runCommand('dbus-send', [
        '--session',
        '--dest=org.gnome.ScreenSaver',
        '--type=method_call',
        '/org/gnome/ScreenSaver',
        'org.gnome.ScreenSaver.SetActive',
        'boolean:false',
      ]);
      return {
        'status': 'prompted_os_auth',
        'platform': 'linux',
        'greeter_triggered': dbus.exitCode == 0,
        'message':
            'Display woken and native PAM lockscreen greeter requested '
            '(passwords are never stored by Zen).',
      };
    }

    if (_operatingSystem == 'windows') {
      await _runCommand('powershell', [
        '-NoProfile',
        '-Command',
        '(Add-Type -MemberDefinition "[DllImport(\\"user32.dll\\")]'
            'public static extern int SendMessage(int h,int m,int w,int l);"'
            ' -Name U -PassThru)::SendMessage(-1,0x0112,0xF170,-1)',
      ]);
      return {
        'status': 'prompted_os_auth',
        'platform': 'windows',
        'message':
            'Display woken for Windows Hello Face / Fingerprint '
            'authentication (credentials are never stored by Zen).',
      };
    }

    if (_operatingSystem == 'macos') {
      await _runCommand('caffeinate', ['-u', '-t', '2']);
      return {
        'status': 'prompted_os_auth',
        'platform': 'macos',
        'message':
            'Display woken for Apple Watch Auto Unlock or Touch ID '
            '(credentials are never stored by Zen).',
      };
    }

    return {'status': 'error', 'error': 'Unlock device unavailable'};
  }

  /// Revokes Android Device Administrator privileges after owner Biometric /
  /// Device Credential confirmation.
  Future<Map<String, dynamic>> revokeDeviceAdmin() async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.revokeDeviceAdmin();
    }
    return {
      'status': 'error',
      'error': 'Device Admin revocation is only applicable on Android.',
    };
  }

  Future<Map<String, dynamic>> lockScreen() async {
    if (_isAndroid && androidBridge != null) {
      final isAdmin = await androidBridge!.isDeviceAdminActive();
      if (!isAdmin) {
        await androidBridge!.requestDeviceAdmin();
        return {
          'status': 'admin_required',
          'message':
              'Device Administrator permission is required. '
              'Elevation prompt opened.',
        };
      }
      final ok = await androidBridge!.lockDeviceNow();
      return {
        'status': ok ? 'locked' : 'failed',
        'message': ok
            ? 'Device screen locked successfully.'
            : 'Could not lock screen.',
      };
    }

    if (_operatingSystem == 'linux') {
      var res = await _runCommand('loginctl', ['lock-session']);
      if (res.exitCode != 0) {
        res = await _runCommand('xdg-screensaver', ['lock']);
      }
      return {
        'status': res.exitCode == 0 ? 'locked' : 'error',
        'platform': 'linux',
      };
    }

    if (_operatingSystem == 'windows') {
      final res = await _runCommand('rundll32.exe', [
        'user32.dll,LockWorkStation',
      ]);
      return {
        'status': res.exitCode == 0 ? 'locked' : 'error',
        'platform': 'windows',
      };
    }

    if (_operatingSystem == 'macos') {
      final res = await _runCommand('pmset', ['displaysleepnow']);
      return {
        'status': res.exitCode == 0 ? 'locked' : 'error',
        'platform': 'macos',
      };
    }

    return {'status': 'error', 'error': 'Lock screen unavailable'};
  }

  Future<Map<String, dynamic>> getNetworkDetails() async {
    if (_isAndroid && androidBridge != null) {
      return androidBridge!.getNetworkInfo();
    }

    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.any,
      );
      final items = interfaces
          .map(
            (iface) => {
              'name': iface.name,
              'addresses': iface.addresses.map((a) => a.address).toList(),
            },
          )
          .toList();
      return {
        'status': 'done',
        'hostname': Platform.localHostname,
        'interfaces': items,
        'online': items.isNotEmpty,
        'platform': _operatingSystem,
      };
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }
}
