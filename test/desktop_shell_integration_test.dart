import 'package:device_assistant/platform/desktop/desktop_shell_integration.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('creates a Linux launcher with an escaped executable path', () {
    final desktopEntry = DesktopShellIntegration.buildLinuxLauncherContents(
      '/home/user/Zen Assistant 100%.AppImage',
    );

    expect(desktopEntry, contains('Name=Zen'));
    expect(
      desktopEntry,
      contains('Exec="/home/user/Zen Assistant 100%%.AppImage"'),
    );
    expect(desktopEntry, contains('Icon=zen'));
    expect(desktopEntry, contains('StartupWMClass=zen'));
  });
}
