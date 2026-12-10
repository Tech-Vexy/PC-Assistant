import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

class DesktopShellIntegration {
  static const _taskbarChannel = MethodChannel('com.veldrine.zen_ai/taskbar');

  static String? get bundledIconPath {
    final executableDirectory = p.dirname(Platform.resolvedExecutable);
    final candidates = [
      p.join(
        executableDirectory,
        'data',
        'flutter_assets',
        'assets',
        'images',
        'icon.png',
      ),
      p.absolute('assets', 'images', 'icon.png'),
    ];

    for (final candidate in candidates) {
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  Future<String> pinToTaskbar() async {
    if (Platform.isWindows) return _pinWindowsTaskbar();
    if (Platform.isLinux) return _addLinuxLauncher();
    return 'Taskbar pinning is available only on Windows and Linux.';
  }

  Future<String> _pinWindowsTaskbar() async {
    try {
      final pinned = await _taskbarChannel.invokeMethod<bool>(
        'requestPinToTaskbar',
      );
      return pinned == true
          ? 'Zen is pinned to the taskbar.'
          : 'Windows did not pin Zen. You can pin the running app from its taskbar menu.';
    } on MissingPluginException {
      return 'Taskbar pinning is unavailable in this Windows build.';
    } on PlatformException catch (error) {
      return 'Windows could not pin Zen: ${error.message ?? error.code}';
    }
  }

  Future<String> _addLinuxLauncher() async {
    final dataHome = _linuxDataHome();
    if (dataHome == null) {
      return 'Could not find your Linux application data directory.';
    }

    try {
      final appImage = Platform.environment['APPIMAGE']?.trim();
      final executable = appImage?.isNotEmpty == true
          ? appImage!
          : Platform.resolvedExecutable;
      final applicationsDirectory = Directory(
        p.join(dataHome, 'applications'),
      );
      await applicationsDirectory.create(recursive: true);

      final iconPath = bundledIconPath;
      if (iconPath != null) {
        final iconDirectory = Directory(
          p.join(dataHome, 'icons', 'hicolor', '256x256', 'apps'),
        );
        await iconDirectory.create(recursive: true);
        await File(iconPath).copy(p.join(iconDirectory.path, 'zen.png'));
      }

      final launcher = File(
        p.join(applicationsDirectory.path, 'com.veldrine.zen_ai.desktop'),
      );
      await launcher.writeAsString(
        buildLinuxLauncherContents(executable),
        flush: true,
      );
      return 'Added Zen to your app launcher. Pin it to your taskbar or dock using your desktop environment’s menu.';
    } on FileSystemException catch (error) {
      return 'Could not create the Zen launcher: ${error.message}';
    }
  }

  String? _linuxDataHome() {
    final xdgDataHome = Platform.environment['XDG_DATA_HOME']?.trim();
    if (xdgDataHome != null &&
        xdgDataHome.isNotEmpty &&
        p.isAbsolute(xdgDataHome)) {
      return xdgDataHome;
    }

    final home = Platform.environment['HOME']?.trim();
    if (home == null || home.isEmpty) return null;
    return p.join(home, '.local', 'share');
  }

  static String buildLinuxLauncherContents(String executablePath) => [
        '[Desktop Entry]',
        'Version=1.0',
        'Type=Application',
        'Name=Zen',
        'GenericName=AI Assistant',
        'Comment=Voice-controlled desktop assistant',
        'Exec=${_quoteDesktopExecArgument(executablePath)}',
        'Icon=zen',
        'Terminal=false',
        'Categories=Utility;AudioVideo;ArtificialIntelligence;',
        'StartupWMClass=zen',
        '',
      ].join('\n');

  static String _quoteDesktopExecArgument(String value) {
    final escaped = value
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll(r'$', r'\$')
        .replaceAll('`', r'\`')
        .replaceAll('%', '%%');
    return '"$escaped"';
  }
}
