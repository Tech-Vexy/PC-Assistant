import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../../../core/database/local_database.dart';
import '../../../core/network/byok_provider_catalog.dart';
import '../../../core/network/discovery_service.dart';
import '../../../core/network/gemini_live_client.dart';
import '../../../core/network/pc_bridge_client.dart';
import '../../../core/security/key_vault.dart';
import '../../../platform/android/android_bridge.dart';
import '../theme/zen_theme.dart';
import '../widgets/adaptive_components.dart';

class SettingsScreen extends StatefulWidget {
  final KeyVault keyVault;
  final LocalDatabase database;

  const SettingsScreen({
    super.key,
    required this.keyVault,
    required this.database,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _geminiCtrl = TextEditingController();
  final _geminiAgentModelCtrl = TextEditingController();
  final _geminiFlashModelCtrl = TextEditingController();
  final _geminiModelCtrl = TextEditingController();
  final _geminiEndpointCtrl = TextEditingController();
  final _firebaseVertexLocationCtrl = TextEditingController();
  final _pcUrlCtrl = TextEditingController();
  final _pcRelayUrlCtrl = TextEditingController();
  final _hotwordPhraseCtrl = TextEditingController();
  final _openRouterCtrl = TextEditingController();
  final _nvidiaCtrl = TextEditingController();

  String _activeProvider = 'hybrid';
  String? _openRouterModel;
  String? _nvidiaModel;
  List<String> _openRouterModels = const [];
  List<String> _nvidiaModels = const [];
  bool _isFetchingOpenRouter = false;
  bool _isFetchingNvidia = false;

  String _hybridInferenceMode = 'prefer_on_device';
  bool _isGeminiNanoAvailable = false;
  String _geminiNanoReason = '';
  bool _isFirebaseInitialized = false;
  bool _obscureApiKey = true;
  bool _hasUnsavedChanges = false;
  bool _isInitialLoadComplete = false;

  final _discoveryService = DiscoveryService();
  bool _isScanningPc = false;
  List<DiscoveredPcServer> _discoveredServers = [];

  bool _isTestingPc = false;
  Map<String, dynamic>? _pcHealthResult;

  bool _isTestingGemini = false;
  Map<String, dynamic>? _geminiTestResult;

  bool _isSaving = false;
  bool _hotwordEnabled = false;

  bool _isDeviceAdminActive = false;
  bool _assistantUnlockEnabled = true;
  bool _isNotificationListenerActive = false;
  bool _isVolumeShortcutEnabled = false;
  bool _voiceThoughtsEnabled = true;
  final AndroidBridge _androidBridge = AndroidBridge();

  List<TextEditingController> get _allControllers => [
        _geminiCtrl,
        _geminiAgentModelCtrl,
        _geminiFlashModelCtrl,
        _geminiModelCtrl,
        _geminiEndpointCtrl,
        _firebaseVertexLocationCtrl,
        _pcUrlCtrl,
        _pcRelayUrlCtrl,
        _hotwordPhraseCtrl,
        _openRouterCtrl,
        _nvidiaCtrl,
      ];

  @override
  void initState() {
    super.initState();
    for (final ctrl in _allControllers) {
      ctrl.addListener(_onFieldEdited);
    }
    _loadCurrentValues();
  }

  void _onFieldEdited() {
    if (!_isInitialLoadComplete || _hasUnsavedChanges) return;
    setState(() => _hasUnsavedChanges = true);
  }

  Future<void> _loadCurrentValues() async {
    _geminiCtrl.text = (await widget.keyVault.getGeminiApiKey()) ?? '';
    _geminiAgentModelCtrl.text = await widget.keyVault.getGeminiAgentModel();
    _geminiFlashModelCtrl.text = await widget.keyVault.getGeminiFlashModel();
    _geminiModelCtrl.text = await widget.keyVault.getGeminiModel();
    _hybridInferenceMode = await widget.keyVault.getHybridInferenceMode();
    _geminiEndpointCtrl.text = await widget.keyVault.getGeminiEndpoint();
    _firebaseVertexLocationCtrl.text =
        (await widget.keyVault.getFirebaseVertexLocation()) ?? '';

    try {
      _isFirebaseInitialized = Firebase.apps.isNotEmpty;
    } catch (_) {
      _isFirebaseInitialized = false;
    }

    if (Platform.isAndroid) {
      final nanoStatus = await _androidBridge.getGeminiNanoStatus();
      _isGeminiNanoAvailable = nanoStatus['available'] == true;
      _geminiNanoReason = (nanoStatus['reason'] ?? '').toString();
    }

    _pcUrlCtrl.text = await widget.keyVault.getPcServerUrl();
    _pcRelayUrlCtrl.text = (await widget.keyVault.getPcRelayUrl()) ?? '';
    _hotwordEnabled = await widget.keyVault.isHotwordEnabled();
    _hotwordPhraseCtrl.text = await widget.keyVault.getCustomHotword();
    _voiceThoughtsEnabled = await widget.keyVault.isVoiceThoughtsEnabled();
    _assistantUnlockEnabled = await widget.keyVault.isAssistantUnlockEnabled();
    if (Platform.isAndroid) {
      _isDeviceAdminActive = await _androidBridge.isDeviceAdminActive();
      _isNotificationListenerActive =
          await _androidBridge.isNotificationListenerEnabled();
      _isVolumeShortcutEnabled = await _androidBridge.isVolumeShortcutEnabled();
    }

    var activeProvider = await widget.keyVault.getActiveProvider();
    if (activeProvider == 'firebase_ai') activeProvider = 'hybrid';
    const knownProviders = {'hybrid', 'google', 'openrouter', 'nvidia_nim'};
    if (!knownProviders.contains(activeProvider)) {
      activeProvider = 'hybrid';
    }
    _activeProvider = activeProvider;
    _openRouterCtrl.text = (await widget.keyVault.getOpenRouterApiKey()) ?? '';
    _nvidiaCtrl.text = (await widget.keyVault.getNvidiaNimApiKey()) ?? '';
    _openRouterModel = await widget.keyVault.getOpenRouterModel();
    _nvidiaModel = await widget.keyVault.getNvidiaNimModel();

    if (mounted) {
      setState(() {
        _hasUnsavedChanges = false;
        _isInitialLoadComplete = true;
      });
    }
  }

  Future<void> _saveAll() async {
    setState(() => _isSaving = true);
    try {
      if (_geminiCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setGeminiApiKey(_geminiCtrl.text.trim());
      }
      if (_geminiAgentModelCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setGeminiAgentModel(
          _geminiAgentModelCtrl.text.trim(),
        );
      }
      if (_geminiFlashModelCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setGeminiFlashModel(
          _geminiFlashModelCtrl.text.trim(),
        );
      }
      if (_geminiModelCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setGeminiModel(_geminiModelCtrl.text.trim());
      }
      await widget.keyVault.setHybridInferenceMode(_hybridInferenceMode);
      if (_openRouterCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setOpenRouterApiKey(_openRouterCtrl.text.trim());
      }
      if (_nvidiaCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setNvidiaNimApiKey(_nvidiaCtrl.text.trim());
      }
      final openRouterModel = _openRouterModel?.trim();
      if (openRouterModel != null && openRouterModel.isNotEmpty) {
        await widget.keyVault.setOpenRouterModel(openRouterModel);
      }
      final nvidiaModel = _nvidiaModel?.trim();
      if (nvidiaModel != null && nvidiaModel.isNotEmpty) {
        await widget.keyVault.setNvidiaNimModel(nvidiaModel);
      }
      await widget.keyVault.setActiveProvider(_activeProvider);
      if (_geminiEndpointCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setGeminiEndpoint(
          _geminiEndpointCtrl.text.trim(),
        );
      }
      await widget.keyVault.setFirebaseVertexLocation(
        _firebaseVertexLocationCtrl.text.trim(),
      );
      await widget.keyVault.setPcServerUrl(_pcUrlCtrl.text.trim());
      await widget.keyVault.setPcRelayUrl(_pcRelayUrlCtrl.text.trim());
      await widget.keyVault.setHotwordEnabled(_hotwordEnabled);
      if (_hotwordPhraseCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setCustomHotword(_hotwordPhraseCtrl.text.trim());
      }

      HapticFeedback.lightImpact();
      if (mounted) {
        setState(() => _hasUnsavedChanges = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Settings saved securely to keystore.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _toggleHotword(bool value) async {
    HapticFeedback.selectionClick();
    setState(() => _hotwordEnabled = value);
    await widget.keyVault.setHotwordEnabled(value);
  }

  Future<void> _changeHybridMode(String mode) async {
    setState(() => _hybridInferenceMode = mode);
    await widget.keyVault.setHybridInferenceMode(mode);
  }

  Future<void> _changeActiveProvider(String provider) async {
    HapticFeedback.selectionClick();
    setState(() => _activeProvider = provider);
    await widget.keyVault.setActiveProvider(provider);
  }

  Future<void> _fetchByokModels({
    required ByokProviderSpec spec,
    required String apiKey,
    required void Function(List<String> models) applyModels,
    required void Function(bool fetching) setFetching,
  }) async {
    if (apiKey.trim().isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Enter a ${spec.displayName} API key first.'),
          ),
        );
      }
      return;
    }

    setFetching(true);
    try {
      final models = await ByokProviderCatalog.fetchModels(
        spec,
        apiKey.trim(),
      );
      applyModels(models);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${spec.displayName}: loaded ${models.length} models.',
            ),
          ),
        );
      }
    } on ByokCatalogException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Failed to fetch ${spec.displayName} models: ${e.message}',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to fetch ${spec.displayName} models: $e'),
          ),
        );
      }
    } finally {
      setFetching(false);
    }
  }

  void _applyByokModels({
    required bool isOpenRouter,
    required List<String> models,
  }) {
    setState(() {
      if (isOpenRouter) {
        _openRouterModels = models;
        if (_openRouterModel == null || !models.contains(_openRouterModel)) {
          _openRouterModel = models.isNotEmpty ? models.first : null;
          _hasUnsavedChanges = true;
        }
      } else {
        _nvidiaModels = models;
        if (_nvidiaModel == null || !models.contains(_nvidiaModel)) {
          _nvidiaModel = models.isNotEmpty ? models.first : null;
          _hasUnsavedChanges = true;
        }
      }
    });
  }

  Future<void> _testGeminiConnection() async {
    setState(() {
      _isTestingGemini = true;
      _geminiTestResult = null;
    });

    try {
      final key = _geminiCtrl.text.trim();
      final endpoint = _geminiEndpointCtrl.text.trim();
      final agentModel = _geminiAgentModelCtrl.text.trim();

      if (key.isEmpty) {
        setState(() {
          _geminiTestResult = {
            'success': false,
            'error': 'Gemini API Key required to test direct endpoint.',
          };
        });
        return;
      }

      final client = GeminiLiveClient(
        apiKey: key,
        host: endpoint.isNotEmpty ? endpoint : null,
        model: agentModel.isNotEmpty ? agentModel : 'gemini-4-hydrogen',
      );

      final res = await client.testConnection();
      if (mounted) setState(() => _geminiTestResult = res);
    } catch (e) {
      if (mounted) {
        setState(() {
          _geminiTestResult = {'success': false, 'error': e.toString()};
        });
      }
    } finally {
      if (mounted) setState(() => _isTestingGemini = false);
    }
  }

  Future<void> _testPcConnection() async {
    setState(() {
      _isTestingPc = true;
      _pcHealthResult = null;
    });

    try {
      final url = _pcUrlCtrl.text.trim();
      if (url.isEmpty) {
        setState(() {
          _pcHealthResult = {'connected': false, 'error': 'No URL configured'};
        });
        return;
      }

      final bridge = PcBridgeClient(serverUrl: url);
      final result = await bridge.checkHealth();
      if (mounted) {
        setState(() => _pcHealthResult = result);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pcHealthResult = {'connected': false, 'error': e.toString()};
        });
      }
    } finally {
      if (mounted) setState(() => _isTestingPc = false);
    }
  }

  Future<void> _scanForPcServers() async {
    setState(() {
      _isScanningPc = true;
      _discoveredServers = [];
    });
    try {
      final servers = await _discoveryService.discoverServers(
        timeout: const Duration(seconds: 2),
      );
      if (mounted) {
        setState(() => _discoveredServers = servers);
        if (servers.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'No PC Assistant servers found on LAN via UDP broadcast.',
              ),
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Scan failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isScanningPc = false);
    }
  }

  void _selectDiscoveredServer(DiscoveredPcServer server) {
    setState(() {
      _pcUrlCtrl.text = server.url;
      _hasUnsavedChanges = true;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Selected ${server.hostname} (${server.url})')),
    );
  }

  Future<void> _confirmClearKeys() async {
    final confirmed = await AdaptiveNavigation.confirmDialog(
      context,
      title: 'Clear All API Keys?',
      message: 'This will purge all API keys and custom server configurations '
          'from secure hardware storage.',
      confirmLabel: 'Clear All Keys',
      isDestructive: true,
    );

    if (!confirmed) return;

    await widget.keyVault.clearAllKeys();
    _isInitialLoadComplete = false;
    _geminiCtrl.clear();
    _geminiAgentModelCtrl.text = 'gemini-4-hydrogen';
    _geminiFlashModelCtrl.text = 'gemini-3.8-flash';
    _geminiModelCtrl.text = 'gemini-3.8-live';
    _hybridInferenceMode = 'prefer_on_device';
    _geminiEndpointCtrl.text = 'generativelanguage.googleapis.com';
    _pcUrlCtrl.clear();
    _isInitialLoadComplete = true;

    if (mounted) {
      setState(() => _hasUnsavedChanges = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Keystore cleared.')),
      );
    }
  }

  @override
  void dispose() {
    for (final ctrl in _allControllers) {
      ctrl.removeListener(_onFieldEdited);
      ctrl.dispose();
    }
    super.dispose();
  }

  Widget _buildSaveAction() {
    final isCupertino = ZenAdaptive.isCupertino(context);
    if (_isSaving) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: SizedBox(
          width: 18,
          height: 18,
          child: isCupertino
              ? const CupertinoActivityIndicator(radius: 9)
              : const CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    if (isCupertino) {
      return CupertinoButton(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        onPressed: _saveAll,
        child: const Text(
          'Save',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: FilledButton.tonalIcon(
        onPressed: _saveAll,
        icon: const Icon(Icons.check_rounded, size: 18),
        label: const Text('Save'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final isWide = ZenAdaptive.isWide(context);
    final isDark = ZenAdaptive.isDark(context);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: isWide
          ? AppBar(
              automaticallyImplyLeading: false,
              leading: IconButton(
                icon: Icon(
                  isCupertino ? CupertinoIcons.xmark : Icons.close_rounded,
                ),
                tooltip: 'Close',
                onPressed: () => Navigator.pop(context),
              ),
              title: const Text(
                'Settings',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
              ),
              actions: [_buildSaveAction()],
            )
          : null,
      bottomNavigationBar: _hasUnsavedChanges
          ? SafeArea(
              top: false,
              child: Container(
                margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: scheme.inverseSurface,
                  borderRadius: BorderRadius.circular(18),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.2),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.edit_note_rounded,
                      color: scheme.onInverseSurface,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Unsaved configuration changes',
                        style: TextStyle(
                          color: scheme.onInverseSurface,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    FilledButton(
                      onPressed: _isSaving ? null : _saveAll,
                      child: const Text('Save Changes'),
                    ),
                  ],
                ),
              ),
            )
          : null,
      body: CustomScrollView(
        slivers: [
          if (!isWide)
            if (isCupertino)
              CupertinoSliverNavigationBar(
                largeTitle: const Text('Settings'),
                trailing: _buildSaveAction(),
              )
            else
              SliverAppBar.large(
                title: const Text('Settings'),
                actions: [_buildSaveAction()],
              ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildAppearanceSection(context, isDark),
                      const SizedBox(height: 24),
                      if (Platform.isAndroid) ...[
                        _buildAndroidElevationSection(context),
                        const SizedBox(height: 24),
                      ],
                      _buildVoiceSection(context),
                      const SizedBox(height: 24),
                      _buildGeminiHybridSection(context, isDark),
                      const SizedBox(height: 24),
                      _buildByokSection(context),
                      const SizedBox(height: 24),
                      _buildPcBridgeSection(context, isDark),
                      const SizedBox(height: 24),
                      _buildAboutSection(context),
                      const SizedBox(height: 24),
                      _buildDangerSection(context),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAppearanceSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.paintbrush : Icons.palette_outlined,
      title: 'Appearance & Native UI',
      subtitle: 'Automatically synced with your operating system',
      child: Column(
        children: [
          _buildInfoRow(
            context,
            'Design Language',
            ZenAdaptive.designSystemName(context),
          ),
          const Divider(height: 18),
          _buildInfoRow(
            context,
            'System Color Theme',
            isDark ? 'Dark Mode (System)' : 'Light Mode (System)',
          ),
        ],
      ),
    );
  }

  Widget _buildAndroidElevationSection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final okColor = ZenAdaptive.isDark(context)
        ? const Color(0xFF34D399)
        : const Color(0xFF059669);

    return AdaptiveSection(
      icon: Icons.admin_panel_settings_outlined,
      title: 'System Elevation & Ambient Assistant',
      subtitle: 'Digital assistant role, device policy, and notifications',
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Column(
        children: [
          ListTile(
            leading: Icon(Icons.assistant_outlined, color: scheme.primary),
            title: const Text(
              'Default Digital Assistant',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: const Text(
              'Invoke Zen from long-press power or assistant gesture',
              style: TextStyle(fontSize: 12),
            ),
            trailing: FilledButton.tonal(
              onPressed: () => _androidBridge.openDefaultAssistantSettings(),
              child: const Text('Configure'),
            ),
          ),
          const Divider(height: 8),
          ListTile(
            leading: Icon(
              Icons.shield_outlined,
              color: _isDeviceAdminActive ? okColor : scheme.tertiary,
            ),
            title: const Text(
              'Device Administrator',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: Text(
              _isDeviceAdminActive
                  ? 'Least-privilege active: screen lock & 3-strike freeze.'
                  : 'Allow Zen to lock the screen and guard unlock attempts.',
              style: const TextStyle(fontSize: 12),
            ),
            trailing: _isDeviceAdminActive
                ? OutlinedButton(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      final res = await _androidBridge.revokeDeviceAdmin();
                      final active = await _androidBridge.isDeviceAdminActive();
                      if (!mounted) return;
                      setState(() => _isDeviceAdminActive = active);
                      if (res['error'] != null) {
                        messenger.showSnackBar(
                          SnackBar(content: Text(res['error'].toString())),
                        );
                      }
                    },
                    child: const Text('Revoke'),
                  )
                : FilledButton.tonal(
                    onPressed: () async {
                      await _androidBridge.requestDeviceAdmin();
                      final active = await _androidBridge.isDeviceAdminActive();
                      if (mounted) {
                        setState(() => _isDeviceAdminActive = active);
                      }
                    },
                    child: const Text('Grant'),
                  ),
          ),
          SwitchListTile.adaptive(
            secondary: Icon(Icons.lock_open_rounded, color: scheme.primary),
            title: const Text(
              'Allow OS Keyguard Unlock Prompts',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: const Text(
              'Wake display & prompt Face / Biometric / Extend Unlock only',
              style: TextStyle(fontSize: 12),
            ),
            value: _assistantUnlockEnabled,
            onChanged: (val) async {
              final res = await _androidBridge.setAssistantUnlockEnabled(val);
              if (res['status'] != 'done') return;
              await widget.keyVault.setAssistantUnlockEnabled(val);
              if (mounted) {
                setState(() => _assistantUnlockEnabled = val);
              }
            },
          ),
          const Divider(height: 8),
          ListTile(
            leading: Icon(
              Icons.notifications_active_outlined,
              color: _isNotificationListenerActive ? okColor : scheme.tertiary,
            ),
            title: const Text(
              'Notification Listener & Inline Reply',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: Text(
              _isNotificationListenerActive
                  ? 'Active: notification summaries and inline replies ready.'
                  : 'Summarize notifications and reply hands-free.',
              style: const TextStyle(fontSize: 12),
            ),
            trailing: _isNotificationListenerActive
                ? _buildActiveBadge(okColor)
                : FilledButton.tonal(
                    onPressed: () async {
                      await _androidBridge.openNotificationListenerSettings();
                      final active =
                          await _androidBridge.isNotificationListenerEnabled();
                      if (mounted) {
                        setState(() => _isNotificationListenerActive = active);
                      }
                    },
                    child: const Text('Configure'),
                  ),
          ),
          SwitchListTile.adaptive(
            secondary: Icon(
              Icons.volume_down_alt,
              color: _isVolumeShortcutEnabled ? okColor : scheme.tertiary,
            ),
            title: const Text(
              'Volume Button Shortcut',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: const Text(
              'Double-tap Volume Down to toggle voice listening '
              '(requires accessibility service)',
              style: TextStyle(fontSize: 12),
            ),
            value: _isVolumeShortcutEnabled,
            onChanged: (val) async {
              await _androidBridge.setVolumeShortcutEnabled(val);
              if (mounted) {
                setState(() => _isVolumeShortcutEnabled = val);
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _buildActiveBadge(Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        'Active',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _buildVoiceSection(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    return AdaptiveSection(
      icon: isCupertino
          ? CupertinoIcons.waveform_circle
          : Icons.record_voice_over_outlined,
      title: 'Voice Wake-Up & Device STT',
      subtitle: 'On-device wake word detection and speech recognition',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Always-On Hotword Detection',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Listens locally for wake phrases with minimal battery '
                      'impact',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(
                value: _hotwordEnabled,
                onChanged: _toggleHotword,
              ),
            ],
          ),
          if (_hotwordEnabled) ...[
            const SizedBox(height: 14),
            TextField(
              controller: _hotwordPhraseCtrl,
              decoration: InputDecoration(
                labelText: 'Primary Wake Phrase',
                hintText: 'e.g. hey assistant, computer, zen',
                prefixIcon: Icon(
                  isCupertino ? CupertinoIcons.mic : Icons.mic_none_rounded,
                ),
                helperText: 'Processed on-device before routing to Gemini AI.',
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGeminiHybridSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;
    final okColor = isDark ? const Color(0xFF34D399) : const Color(0xFF059669);

    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.sparkles : Icons.auto_awesome_outlined,
      title: 'Firebase AI Logic & Gemini Hybrid AI',
      subtitle: 'gemini-4-hydrogen, gemini-3.8-flash & gemini-3.8-live',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: (_isFirebaseInitialized ? okColor : scheme.primary)
                  .withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: (_isFirebaseInitialized ? okColor : scheme.primary)
                    .withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _isFirebaseInitialized
                      ? Icons.check_circle_outline_rounded
                      : Icons.info_outline_rounded,
                  color: _isFirebaseInitialized ? okColor : scheme.primary,
                  size: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _isFirebaseInitialized
                        ? 'Firebase AI Logic active (FirebaseAIProvider ready).'
                        : 'Gemini Live BiDi & hybrid inference run key-free '
                            'through Firebase AI Logic when initialized; a '
                            'Gemini API Key enables the Developer API path.',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _buildSecureField(
            controller: _geminiCtrl,
            label: 'Gemini API Key (Developer API — optional w/ Firebase)',
            hint: 'AIzaSy...',
            icon: isCupertino ? CupertinoIcons.lock : Icons.key_rounded,
          ),
          const SizedBox(height: 16),
          Text(
            'Hybrid Inference Routing',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          AdaptiveSegmentedControl<String>(
            selected: _hybridInferenceMode,
            onChanged: _changeHybridMode,
            segments: const [
              AdaptiveSegment(
                value: 'prefer_on_device',
                label: 'On-Device',
                icon: Icons.smartphone_rounded,
              ),
              AdaptiveSegment(
                value: 'prefer_in_cloud',
                label: 'Cloud Flash',
                icon: Icons.bolt_rounded,
              ),
              AdaptiveSegment(
                value: 'only_in_cloud',
                label: 'Cloud Only',
                icon: Icons.cloud_outlined,
              ),
            ],
          ),
          if (Platform.isAndroid) ...[
            const SizedBox(height: 8),
            Text(
              _isGeminiNanoAvailable
                  ? 'Gemini Nano (Android AICore): Ready on device'
                  : _geminiNanoReason.isNotEmpty
                      ? 'Cloud fallback ($_geminiNanoReason)'
                      : 'Automatic cloud fallback to gemini-3.8-flash',
              style: TextStyle(
                fontSize: 11.5,
                color:
                    _isGeminiNanoAvailable ? okColor : scheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 14),
          TextField(
            controller: _geminiAgentModelCtrl,
            decoration: const InputDecoration(
              labelText: 'Agentic Model (Tools / Vision / CUA)',
              hintText: 'gemini-4-hydrogen',
              prefixIcon: Icon(Icons.auto_awesome_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _geminiFlashModelCtrl,
            decoration: const InputDecoration(
              labelText: 'Fast Flash Model (Chat / Distill)',
              hintText: 'gemini-3.8-flash',
              prefixIcon: Icon(Icons.bolt_rounded),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _geminiModelCtrl,
            decoration: const InputDecoration(
              labelText: 'Live Voice Model (BiDi Audio)',
              hintText: 'gemini-3.8-live',
              prefixIcon: Icon(Icons.graphic_eq_rounded),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _geminiEndpointCtrl,
            decoration: const InputDecoration(
              labelText: 'Gemini Endpoint Host',
              hintText: 'generativelanguage.googleapis.com',
              prefixIcon: Icon(Icons.cloud_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _firebaseVertexLocationCtrl,
            decoration: const InputDecoration(
              labelText: 'Firebase Vertex AI Location (optional)',
              hintText: 'Leave empty for Google AI backend',
              helperText:
                  'e.g. us-central1 — set only if your Firebase project '
                  'uses the Vertex AI backend for AI Logic',
              prefixIcon: Icon(Icons.place_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Voice Agent Thoughts (Streaming CoT)',
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              'Let Gemini Live voice concise reasoning & Computer Use thoughts '
              'from Gemini 4 Hydrogen and Gemini 3.8 Flash',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
            value: _voiceThoughtsEnabled,
            onChanged: (val) async {
              setState(() => _voiceThoughtsEnabled = val);
              await widget.keyVault.setVoiceThoughtsEnabled(val);
            },
          ),
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
            onPressed: _isTestingGemini ? null : _testGeminiConnection,
            icon: _isTestingGemini
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                  )
                : const Icon(Icons.network_check_rounded, size: 18),
            label: Text(
              _isTestingGemini ? 'Testing Gemini...' : 'Test Gemini 4 Hydrogen',
            ),
          ),
          if (_geminiTestResult != null) ...[
            const SizedBox(height: 10),
            _buildStatusResultBanner(
              context,
              success: _geminiTestResult!['success'] == true,
              message: (_geminiTestResult!['message'] ??
                      _geminiTestResult!['error'] ??
                      'Unknown response')
                  .toString(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildByokSection(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.cloud : Icons.hub_outlined,
      title: 'BYOK Cloud Providers',
      subtitle: 'OpenRouter & NVIDIA NIM (OpenAI-compatible)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Pick a provider for text and tool-calling turns. BYOK providers '
            'replace the Gemini cascade; Gemini Live voice still uses your '
            'Gemini key above.',
            style: TextStyle(
              fontSize: 12,
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            'Active Cloud Provider',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          AdaptiveSegmentedControl<String>(
            selected: _activeProvider,
            onChanged: _changeActiveProvider,
            segments: [
              AdaptiveSegment(
                value: 'hybrid',
                label: 'Gemini',
                icon: Icons.auto_awesome_outlined,
              ),
              AdaptiveSegment(
                value: 'google',
                label: 'Gemini API',
                icon: Icons.key_outlined,
              ),
              AdaptiveSegment(
                value: 'openrouter',
                label: 'OpenRouter',
                icon: Icons.hub_outlined,
              ),
              AdaptiveSegment(
                value: 'nvidia_nim',
                label: 'NVIDIA NIM',
                icon: Icons.memory_outlined,
              ),
            ],
          ),
          const SizedBox(height: 18),
          _buildByokProviderCard(
            context: context,
            spec: ByokProviderCatalog.openRouter,
            keyController: _openRouterCtrl,
            selectedModel: _openRouterModel,
            models: _openRouterModels,
            isFetching: _isFetchingOpenRouter,
            onModelChanged: (model) => setState(() {
              _openRouterModel = model;
              _hasUnsavedChanges = true;
            }),
            onFetchModels: () => _fetchByokModels(
              spec: ByokProviderCatalog.openRouter,
              apiKey: _openRouterCtrl.text,
              applyModels: (models) => _applyByokModels(
                isOpenRouter: true,
                models: models,
              ),
              setFetching: (v) => setState(() => _isFetchingOpenRouter = v),
            ),
          ),
          const SizedBox(height: 16),
          _buildByokProviderCard(
            context: context,
            spec: ByokProviderCatalog.nvidiaNim,
            keyController: _nvidiaCtrl,
            selectedModel: _nvidiaModel,
            models: _nvidiaModels,
            isFetching: _isFetchingNvidia,
            onModelChanged: (model) => setState(() {
              _nvidiaModel = model;
              _hasUnsavedChanges = true;
            }),
            onFetchModels: () => _fetchByokModels(
              spec: ByokProviderCatalog.nvidiaNim,
              apiKey: _nvidiaCtrl.text,
              applyModels: (models) => _applyByokModels(
                isOpenRouter: false,
                models: models,
              ),
              setFetching: (v) => setState(() => _isFetchingNvidia = v),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildByokProviderCard({
    required BuildContext context,
    required ByokProviderSpec spec,
    required TextEditingController keyController,
    required String? selectedModel,
    required List<String> models,
    required bool isFetching,
    required ValueChanged<String?> onModelChanged,
    required VoidCallback onFetchModels,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final itemIds = <String>{
      ...models,
      if (selectedModel != null && selectedModel.isNotEmpty) selectedModel,
    }.toList()
      ..sort();

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      spec.displayName,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      spec.baseUrl,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _buildSecureField(
            controller: keyController,
            label: '${spec.displayName} API Key',
            hint: spec.id == 'openrouter' ? 'sk-or-...' : 'nvapi-...',
            icon: Icons.key_rounded,
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  initialValue: selectedModel,
                  isExpanded: true,
                  isDense: true,
                  decoration: InputDecoration(
                    labelText: 'Model',
                    hintText: models.isEmpty
                        ? 'Tap refresh to load models'
                        : 'Select a model',
                    prefixIcon: const Icon(Icons.smart_toy_outlined),
                  ),
                  items: [
                    for (final id in itemIds)
                      DropdownMenuItem(value: id, child: Text(id)),
                  ],
                  onChanged: onModelChanged,
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                onPressed: isFetching ? null : onFetchModels,
                tooltip: 'Fetch models from ${spec.displayName}',
                icon: isFetching
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.sync_rounded, size: 18),
              ),
            ],
          ),
          if (models.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${models.length} models available',
                style: TextStyle(
                  fontSize: 11,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPcBridgeSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    return AdaptiveSection(
      icon:
          isCupertino ? CupertinoIcons.desktopcomputer : Icons.computer_rounded,
      title: 'PC Assistant Bridge',
      subtitle: 'Bidirectional desktop delegation and mobile approvals',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _pcUrlCtrl,
            decoration: const InputDecoration(
              labelText: 'PC Server URL (LAN or Tailscale/WireGuard IP)',
              hintText: 'http://100.84.12.9:3000 or http://192.168.1.50:3000',
              prefixIcon: Icon(Icons.lan_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _pcRelayUrlCtrl,
            decoration: const InputDecoration(
              labelText: 'Off-LAN E2E-Signed WebSocket Relay (Optional)',
              hintText: 'wss://relay.example.com/zen-bridge',
              prefixIcon: Icon(Icons.vpn_lock_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                icon: _isTestingPc
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.network_check_rounded, size: 17),
                label: const Text('Test Connection'),
                onPressed: _isTestingPc ? null : _testPcConnection,
              ),
              OutlinedButton.icon(
                icon: _isScanningPc
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.radar_rounded, size: 17),
                label: const Text('Scan LAN'),
                onPressed: _isScanningPc ? null : _scanForPcServers,
              ),
            ],
          ),
          if (_pcHealthResult != null) ...[
            const SizedBox(height: 10),
            _buildStatusResultBanner(
              context,
              success: _pcHealthResult!['connected'] == true,
              message: _pcHealthResult!['connected'] == true
                  ? 'Connected — PC Assistant host healthy'
                  : 'Failed: ${_pcHealthResult!['error'] ?? 'Unreachable'}',
            ),
          ],
          if (_discoveredServers.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Divider(),
            ..._discoveredServers.map(
              (s) => ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.desktop_windows_outlined),
                title: Text(
                  s.hostname,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(s.url, style: const TextStyle(fontSize: 12)),
                trailing: FilledButton.tonal(
                  onPressed: () => _selectDiscoveredServer(s),
                  child: const Text('Select'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAboutSection(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.info : Icons.info_outline_rounded,
      title: 'System & Runtime',
      subtitle: 'Local encrypted database and engine diagnostics',
      child: Column(
        children: [
          _buildInfoRow(
            context,
            'Platform',
            '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
          ),
          const Divider(height: 16),
          _buildInfoRow(
            context,
            'Dart Runtime',
            Platform.version.split(' ').first,
          ),
          const Divider(height: 16),
          _buildInfoRow(
            context,
            'CPU Cores',
            '${Platform.numberOfProcessors} cores',
          ),
          const Divider(height: 16),
          _buildInfoRow(
            context,
            'Local Database',
            widget.database.isInitialized
                ? 'Initialized (Encrypted SQLite)'
                : 'Not initialized',
          ),
          const Divider(height: 16),
          _buildInfoRow(
            context,
            'AI Engine',
            'Gemini 4 Hydrogen & 3.8 Hybrid',
          ),
          const Divider(height: 16),
          _buildInfoRow(context, 'Version', '1.0.0+1'),
        ],
      ),
    );
  }

  Widget _buildDangerSection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AdaptiveSection(
      icon: Icons.warning_amber_rounded,
      title: 'Danger Zone',
      subtitle: 'Irreversible credential actions',
      accentColor: scheme.error,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: ListTile(
        leading: Icon(Icons.key_off_rounded, color: scheme.error),
        title: const Text(
          'Clear All API Keys',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
        subtitle: Text(
          'Purges all credentials from the hardware keystore',
          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
        ),
        trailing: OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: scheme.error,
            side: BorderSide(color: scheme.error.withValues(alpha: 0.6)),
          ),
          onPressed: _confirmClearKeys,
          child: const Text('Clear'),
        ),
      ),
    );
  }

  Widget _buildStatusResultBanner(
    BuildContext context, {
    required bool success,
    required String message,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final okColor = ZenAdaptive.isDark(context)
        ? const Color(0xFF34D399)
        : const Color(0xFF059669);
    final accent = success ? okColor : scheme.error;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            success
                ? Icons.check_circle_outline_rounded
                : Icons.error_outline_rounded,
            size: 17,
            color: accent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12,
                color: accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSecureField({
    required TextEditingController controller,
    required String label,
    required String hint,
    required IconData icon,
  }) {
    return TextField(
      controller: controller,
      obscureText: _obscureApiKey,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: Icon(icon),
        isDense: true,
        suffixIcon: IconButton(
          icon: Icon(
            _obscureApiKey
                ? Icons.visibility_off_outlined
                : Icons.visibility_outlined,
            size: 18,
          ),
          tooltip: _obscureApiKey ? 'Show key' : 'Hide key',
          onPressed: () => setState(() => _obscureApiKey = !_obscureApiKey),
        ),
      ),
    );
  }

  Widget _buildInfoRow(BuildContext context, String label, String value) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
