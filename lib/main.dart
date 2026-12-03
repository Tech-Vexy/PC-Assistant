import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';
import 'core/database/local_database.dart';
import 'core/security/key_vault.dart';
import 'core/security/sensitive_app_guard.dart';
import 'features/ui/screens/home_screen.dart';
import 'features/ui/theme/zen_theme.dart';
import 'firebase_options.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Firebase Initialization with Dartantic
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (e) {
    debugPrint('Firebase initialization notice: $e');
  }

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
