import 'dart:io';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../../../core/database/local_database.dart';
import '../../../core/network/byok_provider_catalog.dart';
import '../../../core/network/discovery_service.dart';
import '../../../core/network/llm_client.dart';
import '../../../core/network/pc_bridge_client.dart';
import '../../../core/security/key_vault.dart';
import '../../../platform/android/android_bridge.dart';
import '../../../platform/common/device_operations_service.dart';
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
  final _pcUrlCtrl = TextEditingController();
  final _pcRelayUrlCtrl = TextEditingController();
  final _hotwordPhraseCtrl = TextEditingController();
  final _openRouterCtrl = TextEditingController();
  final _nvidiaCtrl = TextEditingController();

  String _activeProvider = 'nvidia_nim';
  String? _openRouterModel;
  String? _nvidiaModel;
  List<String> _openRouterModels = const [];
  List<String> _nvidiaModels = const [];
  bool _isFetchingOpenRouter = false;
  bool _isFetchingNvidia = false;

  bool _hasUnsavedChanges = false;
  bool _isInitialLoadComplete = false;

  final _discoveryService = DiscoveryService();
  bool _isScanningPc = false;
  List<DiscoveredPcServer> _discoveredServers = [];

  bool _isTestingPc = false;
  Map<String, dynamic>? _pcHealthResult;

  bool _isTestingProvider = false;
  Map<String, dynamic>? _providerTestResult;

  bool _isSaving = false;
  bool _hotwordEnabled = false;

  bool _isDeviceAdminActive = false;
  bool _assistantUnlockEnabled = true;
  bool _isNotificationListenerActive = false;
  bool _isVolumeShortcutEnabled = false;
  bool _voiceThoughtsEnabled = true;
  bool _floatingButtonEnabled = false;
  bool _canDrawOverlays = false;
  final AndroidBridge _androidBridge = AndroidBridge();

  List<TextEditingController> get _allControllers => [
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
      _floatingButtonEnabled = await widget.keyVault.isFloatingButtonEnabled();
      _canDrawOverlays = await _androidBridge.canDrawOverlays();
    }

    var activeProvider = await widget.keyVault.getActiveProvider();
    const knownProviders = {'nvidia_nim', 'openrouter'};
    if (!knownProviders.contains(activeProvider)) {
      activeProvider = 'nvidia_nim';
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

  Future<void> _testActiveProvider() async {
    setState(() {
      _isTestingProvider = true;
      _providerTestResult = null;
    });

    try {
      final client = await ByokProviderCatalog.resolveActiveClient(
        widget.keyVault,
      );
      if (client == null) {
        setState(() {
          _providerTestResult = {
            'success': false,
            'error': 'No API key configured for the active provider.',
          };
        });
        return;
      }

      final res = await LlmClient(
        apiKey: client.apiKey,
        baseUrl: client.baseUrl,
        model: client.model,
      ).testConnection();
      if (mounted) setState(() => _providerTestResult = res);
    } catch (e) {
      if (mounted) {
        setState(() {
          _providerTestResult = {'success': false, 'error': e.toString()};
        });
      }
    } finally {
      if (mounted) setState(() => _isTestingProvider = false);
    }
  }

  Future<void> _openModelCatalog() async {
    final spec = ByokProviderCatalog.byId(_activeProvider) ??
        ByokProviderCatalog.nvidiaNim;
    final url = spec.id == 'openrouter'
        ? 'https://openrouter.ai/models'
        : 'https://build.nvidia.com/models';
    final ops = DeviceOperationsService(androidBridge: _androidBridge);
    await ops.openUrl(url);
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
    _activeProvider = 'nvidia_nim';
    _openRouterModel = null;
    _nvidiaModel = null;
    _openRouterModels = const [];
    _nvidiaModels = const [];
    _pcUrlCtrl.clear();
    _openRouterCtrl.clear();
    _nvidiaCtrl.clear();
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
                      _buildInferenceSection(context, isDark),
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
          const Divider(height: 8),
          ListTile(
            leading: Icon(
              Icons.picture_in_picture_alt_outlined,
              color: _floatingButtonEnabled && _canDrawOverlays
                  ? okColor
                  : scheme.tertiary,
            ),
            title: const Text(
              'Floating Onscreen Button',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: Text(
              _canDrawOverlays
                  ? 'Draggable mic bubble over other apps — tap to toggle '
                      'voice listening.'
                  : 'Requires "Display over other apps" permission.',
              style: const TextStyle(fontSize: 12),
            ),
            trailing: _floatingButtonEnabled && _canDrawOverlays
                ? _buildActiveBadge(okColor)
                : FilledButton.tonal(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      if (!_canDrawOverlays) {
                        await _androidBridge.openOverlayPermissionSettings();
                      }
                      setState(() => _floatingButtonEnabled = true);
                      await widget.keyVault.setFloatingButtonEnabled(true);
                      await _androidBridge.setFloatingButton(true);
                      final granted = await _androidBridge.canDrawOverlays();
                      if (mounted) {
                        setState(() => _canDrawOverlays = granted);
                        if (!granted) {
                          messenger.showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Grant "Display over other apps" permission '
                                'to enable the floating button.',
                              ),
                            ),
                          );
                        }
                      }
                    },
                    child: const Text('Enable'),
                  ),
          ),
          if (_floatingButtonEnabled && _canDrawOverlays)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () async {
                  setState(() => _floatingButtonEnabled = false);
                  await widget.keyVault.setFloatingButtonEnabled(false);
                  await _androidBridge.setFloatingButton(false);
                },
                child: const Text('Disable'),
              ),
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
                helperText: 'Detected on-device, then sent to the cloud model.',
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildInferenceSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;
    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.sparkles : Icons.auto_awesome_outlined,
      title: 'Cloud Inference & Voice',
      subtitle: 'NVIDIA NIM cloud inference + on-device speech',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: scheme.primary.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  color: scheme.primary,
                  size: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Cloud inference runs through the provider selected '
                    'below (NVIDIA NIM by default). Voice uses on-device '
                    'SpeechRecognizer + TextToSpeech — no live audio model.',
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
          const SizedBox(height: 12),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Voice Agent Thoughts (Streaming CoT)',
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              'Let device TTS voice concise reasoning & Computer Use '
              'thoughts from the active cloud model',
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
            onPressed: _isTestingProvider ? null : _testActiveProvider,
            icon: _isTestingProvider
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                  )
                : const Icon(Icons.network_check_rounded, size: 18),
            label: Text(
              _isTestingProvider
                  ? 'Testing ${ByokProviderCatalog.byId(_activeProvider)?.displayName ?? 'provider'}...'
                  : 'Test Active Provider',
            ),
          ),
          if (_providerTestResult != null) ...[
            const SizedBox(height: 10),
            _buildStatusResultBanner(
              context,
              success: _providerTestResult!['success'] == true,
              message: (_providerTestResult!['message'] ??
                      _providerTestResult!['error'] ??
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
      title: 'Cloud Provider & Model',
      subtitle: 'NVIDIA NIM (default) & OpenRouter (BYOK)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Pick a provider for text, vision, and tool-calling turns. '
            'NVIDIA NIM is the default; get a key and browse models at '
            'build.nvidia.com/models.',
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
                value: 'nvidia_nim',
                label: 'NVIDIA NIM',
                icon: Icons.memory_outlined,
              ),
              AdaptiveSegment(
                value: 'openrouter',
                label: 'OpenRouter',
                icon: Icons.hub_outlined,
              ),
            ],
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _openModelCatalog,
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: Text(
                _activeProvider == 'openrouter'
                    ? 'Browse models at openrouter.ai/models'
                    : 'Browse models at build.nvidia.com/models',
              ),
            ),
          ),
          const SizedBox(height: 8),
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
            'NVIDIA NIM (cloud)',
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
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: Icon(icon),
        isDense: true,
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
