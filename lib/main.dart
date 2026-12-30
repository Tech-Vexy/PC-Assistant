import 'dart:io';
import 'dart:ui' show PlatformDispatcher;
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';
import 'core/database/local_database.dart';
import 'core/security/key_vault.dart';
import 'core/security/sensitive_app_guard.dart';
import 'features/ui/screens/home_screen.dart';
import 'features/ui/theme/zen_theme.dart';

final Logger _log = Logger('DeviceAssistant');

void main() async {
  Logger.root.level = Level.INFO;
  Logger.root.onRecord.listen((record) {
    debugPrint('${record.level.name}: [${record.loggerName}] '
        '${record.message}'
        '${record.error != null ? ' — ${record.error}' : ''}'
        '${record.stackTrace != null ? '\n${record.stackTrace}' : ''}');
  });

  // Route uncaught framework and async errors to the log instead of
  // letting them die silently (release builds have no console otherwise).
  FlutterError.onError = (details) {
    _log.severe(
      'Flutter framework error',
      details.exception,
      details.stack,
    );
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    _log.severe('Uncaught async error', error, stack);
    return true;
  };

  WidgetsFlutterBinding.ensureInitialized();

  // Desktop Window Configuration
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      size: Size(950, 680),
      minimumSize: Size(700, 500),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      title: 'Zen',
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }

  // Security Vault & Local Database Initialization
  final keyVault = KeyVault();
  final passphrase = await keyVault.getOrCreateDatabasePassphrase();

  final database = LocalDatabase();
  await database.initialize(passphrase: passphrase);

  // Initialize Sensitive App Guard with saved custom packages
  final customBlacklist = database.loadCustomProtectedPackages();
  final guard = SensitiveAppGuard(customBlacklist: customBlacklist);

  runApp(DeviceAssistantApp(
    keyVault: keyVault,
    database: database,
    guard: guard,
  ));
}

class DeviceAssistantApp extends StatelessWidget {
  final KeyVault keyVault;
  final LocalDatabase database;
  final SensitiveAppGuard guard;

  const DeviceAssistantApp({
    super.key,
    required this.keyVault,
    required this.database,
    required this.guard,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Zen',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ZenTheme.light(),
      darkTheme: ZenTheme.dark(),
      home: HomeScreen(
        keyVault: keyVault,
        database: database,
        guard: guard,
      ),
    );
  }
}
