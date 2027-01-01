import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../../core/database/local_database.dart';
import '../../../core/network/byok_provider_catalog.dart';
import '../../../core/network/decision_engine.dart';
import '../../../core/network/discovery_service.dart';
import '../../../core/network/llm_client.dart';
import '../../../core/network/local_bridge_daemon.dart';
import '../../../core/network/netmesh_kotlin_bridge.dart';
import '../../../core/network/netmesh_node.dart';
import '../../../core/network/pc_bridge_client.dart';
import '../../../core/security/key_vault.dart';
import '../../../core/sync/sync_protocol.dart';
import '../../../core/voice/voice_providers.dart';
import '../../../platform/android/android_bridge.dart';
import '../../../platform/common/device_operations_service.dart';
import '../theme/zen_theme.dart';
import '../widgets/adaptive_components.dart';

class SettingsScreen extends StatefulWidget {
  final KeyVault keyVault;
  final LocalDatabase database;
  final LocalBridgeDaemon? localBridgeDaemon;

  /// The running desktop NetMesh node (null on Android, where the
  /// Kotlin SDK inside the foreground service owns the mesh).
  final NetMeshNode? netMeshNode;

  /// Restarts the desktop NetMesh node (stop + start). Null disables
  /// the restart control.
  final Future<void> Function()? onRestartNetMesh;

  const SettingsScreen({
    super.key,
    required this.keyVault,
    required this.database,
    this.localBridgeDaemon,
    this.netMeshNode,
    this.onRestartNetMesh,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _pcUrlCtrl = TextEditingController();
  final _pcRelayUrlCtrl = TextEditingController();
  final _pcTokenCtrl = TextEditingController();
  final _hotwordPhraseCtrl = TextEditingController();

  String _activeProvider = 'nvidia_nim';
  String _decisionModel = DecisionModels.defaultModel;

  // --- BYOK providers (keyed by ByokProviderSpec.id) ---
  final Map<String, TextEditingController> _byokKeyCtrls = {
    for (final spec in ByokProviderCatalog.all)
      spec.id: TextEditingController(),
  };
  final Map<String, String?> _byokSelectedModels = {};
  final Map<String, List<String>> _byokModels = {};
  final Map<String, bool> _byokFetching = {};

  // --- Cloud voice providers (BYOK LiveTalk STT/TTS) ---
  String _voiceSttProvider = 'deepgram';
  String _voiceTtsProvider = 'cartesia';
  final Map<String, TextEditingController> _voiceKeyCtrls = {
    for (final spec in VoiceProviders.all) spec.id: TextEditingController(),
  };
  final Map<String, TextEditingController> _voiceModelCtrls = {
    for (final spec in VoiceProviders.all) spec.id: TextEditingController(),
  };
  final Map<String, TextEditingController> _voiceVoiceCtrls = {
    for (final spec in VoiceProviders.ttsProviders)
      spec.id: TextEditingController(),
  };
  final Map<String, TextEditingController> _voiceBaseUrlCtrls = {
    for (final spec in VoiceProviders.all) spec.id: TextEditingController(),
  };

  bool _hasUnsavedChanges = false;
  bool _isInitialLoadComplete = false;

  final _discoveryService = DiscoveryService();
  bool _isScanningPc = false;
  List<DiscoveredPcServer> _discoveredServers = [];

  bool _isTestingPc = false;
  Map<String, dynamic>? _pcHealthResult;
  String? _daemonPairingToken;

  /// TLS certificate fingerprint (SHA-256 of DER) pinned for the configured
  /// PC server URL — populated when a discovered TLS server is selected or
  /// loaded from secure storage. Cleared when the URL is edited manually.
  String? _pcCertFingerprint;
  String? _pcUrlPinnedFor;

  bool _isTestingProvider = false;
  Map<String, dynamic>? _providerTestResult;

  // --- NetMesh ---
  final _netMeshPeerIdCtrl = TextEditingController();
  final _netMeshAddressCtrl = TextEditingController();
  bool _isNetMeshBusy = false;
  bool _netMeshRunning = false;
  String _netMeshPeerId = '';
  String _netMeshAddress = '';
  List<Map<String, String>> _netMeshPeers = const [];

  bool _isSaving = false;
  bool _hotwordEnabled = false;

  // --- Cross-device sync layers (Phone Link style) ---
  /// Effective enable state per layer id; falls back to per-layer defaults
  /// (files opt-in, everything else on) when unset in the vault.
  final Map<String, bool> _syncLayers = {
    for (final id in kSyncLayerIds) id: id != 'files',
  };

  bool _isDeviceAdminActive = false;

  // --- Section jump navigation ---
  /// Scroll anchors for the quick-jump chip bar at the top of settings.
  static const _sectionOrder = [
    ('permissions', 'Permissions'),
    ('voice', 'Voice'),
    ('cloud_voice', 'Cloud Voice'),
    ('inference', 'Inference'),
    ('byok', 'API Keys'),
    ('pc_bridge', 'PC Bridge'),
    ('netmesh', 'Agent Network'),
    ('sync', 'Sync'),
    ('about', 'About'),
    ('danger', 'Danger Zone'),
  ];
  final Map<String, GlobalKey> _sectionKeys = {
    for (final entry in _sectionOrder) entry.$1: GlobalKey(),
  };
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
    _pcTokenCtrl,
    _hotwordPhraseCtrl,
    ..._byokKeyCtrls.values,
    ..._voiceKeyCtrls.values,
    ..._voiceModelCtrls.values,
    ..._voiceVoiceCtrls.values,
    ..._voiceBaseUrlCtrls.values,
  ];

  @override
  void initState() {
    super.initState();
    for (final ctrl in _allControllers) {
      ctrl.addListener(_onFieldEdited);
    }
    _pcUrlCtrl.addListener(_onPcUrlEdited);
    _loadCurrentValues();
  }

  void _onFieldEdited() {
    if (!_isInitialLoadComplete || _hasUnsavedChanges) return;
    setState(() => _hasUnsavedChanges = true);
  }

  /// Clears the pinned certificate fingerprint when the PC server URL is
  /// edited by hand — the pin only applies to the URL it was discovered for.
  void _onPcUrlEdited() {
    if (!_isInitialLoadComplete) return;
    if (_pcUrlCtrl.text.trim() != (_pcUrlPinnedFor ?? '')) {
      _pcCertFingerprint = null;
      _pcUrlPinnedFor = null;
    }
  }

  Future<void> _loadCurrentValues() async {
    _pcUrlCtrl.text = await widget.keyVault.getPcServerUrl();
    _pcCertFingerprint = await widget.keyVault.getPcServerCertFingerprint();
    _pcUrlPinnedFor = _pcUrlCtrl.text.trim();
    _pcRelayUrlCtrl.text = (await widget.keyVault.getPcRelayUrl()) ?? '';
    _pcTokenCtrl.text = (await widget.keyVault.getPcBridgeAuthToken()) ?? '';
    _daemonPairingToken = await widget.keyVault.getOrCreateDaemonPairingToken();
    _hotwordEnabled = await widget.keyVault.isHotwordEnabled();
    _hotwordPhraseCtrl.text = await widget.keyVault.getCustomHotword();
    _voiceThoughtsEnabled = await widget.keyVault.isVoiceThoughtsEnabled();
    _assistantUnlockEnabled = await widget.keyVault.isAssistantUnlockEnabled();
    for (final id in kSyncLayerIds) {
      final stored = await widget.keyVault.getSyncLayerEnabled(id);
      if (stored != null) _syncLayers[id] = stored;
    }
    if (Platform.isAndroid) {
      _isDeviceAdminActive = await _androidBridge.isDeviceAdminActive();
      _isNotificationListenerActive = await _androidBridge
          .isNotificationListenerEnabled();
      _isVolumeShortcutEnabled = await _androidBridge.isVolumeShortcutEnabled();
      _floatingButtonEnabled = await widget.keyVault.isFloatingButtonEnabled();
      _canDrawOverlays = await _androidBridge.canDrawOverlays();
    }

    _activeProvider =
        ByokProviderCatalog.byId(await widget.keyVault.getActiveProvider())
            ?.id ??
        ByokProviderCatalog.nvidiaNim.id;
    _decisionModel = await widget.keyVault.getDecisionModel();
    for (final spec in ByokProviderCatalog.all) {
      _byokKeyCtrls[spec.id]!.text =
          (await widget.keyVault.getByokApiKey(spec.id)) ?? '';
      _byokSelectedModels[spec.id] = await widget.keyVault.getByokModel(
        spec.id,
      );
    }

    final loadedStt = await widget.keyVault.getVoiceSttProvider();
    _voiceSttProvider =
        (loadedStt == 'device' ||
            VoiceProviders.sttProviders.any((s) => s.id == loadedStt))
        ? loadedStt
        : VoiceProviders.deepgram.id;
    final loadedTts = await widget.keyVault.getVoiceTtsProvider();
    _voiceTtsProvider =
        (loadedTts == 'device' ||
            VoiceProviders.ttsProviders.any((s) => s.id == loadedTts))
        ? loadedTts
        : VoiceProviders.cartesia.id;
    for (final spec in VoiceProviders.all) {
      _voiceKeyCtrls[spec.id]!.text =
          (await widget.keyVault.getByokApiKey(spec.id)) ?? '';
      _voiceModelCtrls[spec.id]!.text =
          await widget.keyVault.getVoiceSetting(spec.id, 'model') ??
          spec.defaultModel;
      _voiceBaseUrlCtrls[spec.id]!.text =
          await widget.keyVault.getVoiceSetting(spec.id, 'base_url') ??
          spec.defaultBaseUrl;
      if (spec.role == 'tts') {
        _voiceVoiceCtrls[spec.id]!.text =
            await widget.keyVault.getVoiceSetting(spec.id, 'voice') ??
            spec.defaultVoice;
      }
    }

    if (mounted) {
      setState(() {
        _hasUnsavedChanges = false;
        _isInitialLoadComplete = true;
      });
    }
    await _refreshNetMesh();
  }

  // --- NetMesh ---

  Future<void> _refreshNetMesh() async {
    try {
      if (Platform.isAndroid) {
        if (!NetMeshKotlinBridge.isSupported) return;
        final status = await NetMeshKotlinBridge.status();
        final peers = await NetMeshKotlinBridge.peers();
        if (!mounted) return;
        setState(() {
          _netMeshRunning = status['running'] == true;
          _netMeshPeerId = status['peerId']?.toString() ?? '';
          _netMeshAddress = '';
          _netMeshPeers = peers
              .map(
                (p) => <String, String>{
                  'peerId': p['peerId']?.toString() ?? '',
                  'address': p['address']?.toString() ?? '',
                  'name':
                      p['name']?.toString() ??
                      p['displayName']?.toString() ??
                      '',
                },
              )
              .toList();
        });
        return;
      }
      final node = widget.netMeshNode;
      if (node == null) return;
      setState(() {
        _netMeshRunning = node.isRunning;
        _netMeshPeerId = node.peerId;
        _netMeshAddress = node.address;
        _netMeshPeers = node.peers
            .map(
              (id) => <String, String>{
                'peerId': id,
                'address': node.peerAddress(id) ?? '',
                'name': '',
              },
            )
            .toList();
      });
    } catch (_) {
      // Status refresh is best-effort.
    }
  }

  Future<void> _netMeshAddPeer() async {
    final peerId = _netMeshPeerIdCtrl.text.trim();
    final address = _netMeshAddressCtrl.text.trim();
    if (peerId.isEmpty || address.isEmpty) return;
    setState(() => _isNetMeshBusy = true);
    try {
      if (Platform.isAndroid) {
        if (NetMeshKotlinBridge.isSupported) {
          await NetMeshKotlinBridge.addPeer(peerId, address);
        }
      } else {
        widget.netMeshNode?.addPeer(peerId, address);
      }
      _netMeshPeerIdCtrl.clear();
      _netMeshAddressCtrl.clear();
      await _refreshNetMesh();
    } catch (_) {
      // Surfaced on next refresh; keep the fields for retry.
    } finally {
      if (mounted) setState(() => _isNetMeshBusy = false);
    }
  }

  Future<void> _netMeshToggle() async {
    setState(() => _isNetMeshBusy = true);
    try {
      if (Platform.isAndroid) {
        if (NetMeshKotlinBridge.isSupported) {
          if (_netMeshRunning) {
            await NetMeshKotlinBridge.stop();
          } else {
            await NetMeshKotlinBridge.start();
          }
        }
      } else {
        final restart = widget.onRestartNetMesh;
        if (restart != null) await restart();
      }
      await _refreshNetMesh();
    } catch (_) {
      // Best-effort; refresh shows the resulting state.
    } finally {
      if (mounted) setState(() => _isNetMeshBusy = false);
    }
  }

  Future<void> _saveAll() async {
    setState(() => _isSaving = true);
    try {
      for (final spec in ByokProviderCatalog.all) {
        final key = _byokKeyCtrls[spec.id]!.text.trim();
        if (key.isNotEmpty) {
          await widget.keyVault.setByokApiKey(spec.id, key);
        }
        final model = _byokSelectedModels[spec.id]?.trim();
        if (model != null && model.isNotEmpty) {
          await widget.keyVault.setByokModel(spec.id, model);
        }
      }
      await widget.keyVault.setActiveProvider(_activeProvider);
      await widget.keyVault.setDecisionModel(_decisionModel);
      await widget.keyVault.setVoiceSttProvider(_voiceSttProvider);
      await widget.keyVault.setVoiceTtsProvider(_voiceTtsProvider);
      for (final spec in VoiceProviders.all) {
        final key = _voiceKeyCtrls[spec.id]!.text.trim();
        if (key.isNotEmpty) {
          await widget.keyVault.setByokApiKey(spec.id, key);
        }
        final model = _voiceModelCtrls[spec.id]!.text.trim();
        if (model.isNotEmpty) {
          await widget.keyVault.setVoiceSetting(spec.id, 'model', model);
        }
        final baseUrl = _voiceBaseUrlCtrls[spec.id]!.text.trim();
        if (baseUrl.isNotEmpty) {
          await widget.keyVault.setVoiceSetting(spec.id, 'base_url', baseUrl);
        }
        if (spec.role == 'tts') {
          final voice = _voiceVoiceCtrls[spec.id]!.text.trim();
          if (voice.isNotEmpty) {
            await widget.keyVault.setVoiceSetting(spec.id, 'voice', voice);
          }
        }
      }
      await widget.keyVault.setPcServerUrl(_pcUrlCtrl.text.trim());
      await widget.keyVault.setPcServerCertFingerprint(
        _pcCertFingerprint ?? '',
      );
      await widget.keyVault.setPcRelayUrl(_pcRelayUrlCtrl.text.trim());
      await widget.keyVault.setPcBridgeAuthToken(_pcTokenCtrl.text.trim());
      await widget.keyVault.setHotwordEnabled(_hotwordEnabled);
      if (_hotwordPhraseCtrl.text.trim().isNotEmpty) {
        await widget.keyVault.setCustomHotword(_hotwordPhraseCtrl.text.trim());
      }

      HapticFeedback.lightImpact();
      if (mounted) {
        setState(() => _hasUnsavedChanges = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Settings saved securely to keystore.')),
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
          SnackBar(content: Text('Enter a ${spec.displayName} API key first.')),
        );
      }
      return;
    }

    setFetching(true);
    try {
      final models = await ByokProviderCatalog.fetchModels(spec, apiKey.trim());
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
    required String providerId,
    required List<String> models,
  }) {
    setState(() {
      _byokModels[providerId] = models;
      final selected = _byokSelectedModels[providerId];
      if (selected == null || !models.contains(selected)) {
        _byokSelectedModels[providerId] = models.isNotEmpty
            ? models.first
            : null;
        _hasUnsavedChanges = true;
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
    final spec =
        ByokProviderCatalog.byId(_activeProvider) ??
        ByokProviderCatalog.nvidiaNim;
    final url = spec.modelsCatalogUrl;
    if (url == null) return;
    final ops = DeviceOperationsService(androidBridge: _androidBridge);
    await ops.openUrl(url);
  }

  bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  bool get _daemonActive =>
      _isDesktop && widget.localBridgeDaemon?.isRunning == true;

  Future<void> _testPcConnection() async {
    setState(() {
      _isTestingPc = true;
      _pcHealthResult = null;
    });

    try {
      final url = _daemonActive
          ? widget.localBridgeDaemon!.baseUrl!
          : _pcUrlCtrl.text.trim();
      if (url.isEmpty) {
        setState(() {
          _pcHealthResult = {'connected': false, 'error': 'No URL configured'};
        });
        return;
      }

      final bridge = PcBridgeClient(
        serverUrl: url,
        serverCertFingerprint: _daemonActive
            ? widget.localBridgeDaemon!.tlsFingerprint
            : _pcCertFingerprint,
      );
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
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Scan failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _isScanningPc = false);
    }
  }

  void _selectDiscoveredServer(DiscoveredPcServer server) {
    // Pin the advertised TLS fingerprint before setting the URL so the
    // manual-edit listener doesn't clear it.
    _pcUrlPinnedFor = server.url;
    _pcCertFingerprint = server.tlsFingerprint;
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
      message:
          'This will purge all API keys and custom server configurations '
          'from secure hardware storage.',
      confirmLabel: 'Clear All Keys',
      isDestructive: true,
    );

    if (!confirmed) return;

    await widget.keyVault.clearAllKeys();
    _isInitialLoadComplete = false;
    _activeProvider = 'nvidia_nim';
    _byokSelectedModels.clear();
    _byokModels.clear();
    for (final ctrl in _byokKeyCtrls.values) {
      ctrl.clear();
    }
    _voiceSttProvider = 'deepgram';
    _voiceTtsProvider = 'cartesia';
    for (final ctrl in _voiceKeyCtrls.values) {
      ctrl.clear();
    }
    for (final ctrl in _voiceModelCtrls.values) {
      ctrl.clear();
    }
    for (final ctrl in _voiceVoiceCtrls.values) {
      ctrl.clear();
    }
    for (final ctrl in _voiceBaseUrlCtrls.values) {
      ctrl.clear();
    }
    _pcUrlCtrl.clear();
    _isInitialLoadComplete = true;

    if (mounted) {
      setState(() => _hasUnsavedChanges = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Keystore cleared.')));
    }
  }

  @override
  void dispose() {
    for (final ctrl in _allControllers) {
      ctrl.removeListener(_onFieldEdited);
      ctrl.dispose();
    }
    _netMeshPeerIdCtrl.dispose();
    _netMeshAddressCtrl.dispose();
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

  /// Wraps a section widget with its scroll-anchor key.
  Widget _section(String id, Widget child) =>
      KeyedSubtree(key: _sectionKeys[id], child: child);

  /// Horizontal chip bar that jumps to any settings section.
  Widget _buildSectionJumpBar() {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        children: [
          for (final (id, label) in _sectionOrder)
            if (id != 'permissions' || Platform.isAndroid)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ActionChip(
                  label: Text(label, style: const TextStyle(fontSize: 12)),
                  visualDensity: VisualDensity.compact,
                  backgroundColor: scheme.surfaceContainerHigh,
                  side: BorderSide.none,
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    final ctx = _sectionKeys[id]?.currentContext;
                    if (ctx == null) return;
                    Scrollable.ensureVisible(
                      ctx,
                      duration: const Duration(milliseconds: 350),
                      curve: Curves.easeOutCubic,
                      alignment: 0.05,
                    );
                  },
                ),
              ),
        ],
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
                      _buildSectionJumpBar(),
                      const SizedBox(height: 16),
                      if (Platform.isAndroid) ...[
                        _section(
                          'permissions',
                          _buildAndroidElevationSection(context),
                        ),
                        const SizedBox(height: 24),
                      ],
                      _section('voice', _buildVoiceSection(context)),
                      const SizedBox(height: 24),
                      _section('cloud_voice', _buildCloudVoiceSection(context)),
                      const SizedBox(height: 24),
                      _section(
                        'inference',
                        _buildInferenceSection(context, isDark),
                      ),
                      const SizedBox(height: 24),
                      _section('byok', _buildByokSection(context)),
                      const SizedBox(height: 24),
                      _section(
                        'pc_bridge',
                        _buildPcBridgeSection(context, isDark),
                      ),
                      const SizedBox(height: 24),
                      _section(
                        'netmesh',
                        _buildNetMeshSection(context, isDark),
                      ),
                      const SizedBox(height: 24),
                      _section(
                        'sync',
                        _buildSyncLayersSection(context, isDark),
                      ),
                      const SizedBox(height: 24),
                      _section('about', _buildAboutSection(context)),
                      const SizedBox(height: 24),
                      _section('danger', _buildDangerSection(context)),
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
              'Invoke ZenAI from long-press power or assistant gesture',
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
                  : 'Allow ZenAI to lock the screen and guard unlock attempts.',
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
                      final active = await _androidBridge
                          .isNotificationListenerEnabled();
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

  Widget _buildCloudVoiceSection(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    return AdaptiveSection(
      icon: isCupertino ? CupertinoIcons.waveform : Icons.graphic_eq_rounded,
      title: 'Cloud Voice (BYOK LiveTalk)',
      subtitle: 'Bring-Your-Own-Key streaming STT/TTS sessions',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'LiveTalk mode is BYOK by default: supply your own API key '
            '(and optional custom endpoint) for streaming STT and TTS. '
            'Select "On-device" below only as a local fallback.',
            style: TextStyle(
              fontSize: 12,
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            'Speech-to-Text Provider',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _voiceSttProvider,
            isExpanded: true,
            isDense: true,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.mic_none_rounded),
            ),
            items: const [
              DropdownMenuItem(value: 'deepgram', child: Text('Deepgram')),
              DropdownMenuItem(
                value: 'device',
                child: Text('On-device (fallback)'),
              ),
            ],
            onChanged: (value) {
              if (value != null) {
                setState(() {
                  _voiceSttProvider = value;
                  _hasUnsavedChanges = true;
                });
              }
            },
          ),
          const SizedBox(height: 14),
          Text(
            'Text-to-Speech Provider',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _voiceTtsProvider,
            isExpanded: true,
            isDense: true,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.record_voice_over_outlined),
            ),
            items: const [
              DropdownMenuItem(value: 'cartesia', child: Text('Cartesia')),
              DropdownMenuItem(value: 'elevenlabs', child: Text('ElevenLabs')),
              DropdownMenuItem(
                value: 'google_cloud',
                child: Text('Google Cloud TTS'),
              ),
              DropdownMenuItem(
                value: 'device',
                child: Text('On-device (fallback)'),
              ),
            ],
            onChanged: (value) {
              if (value != null) {
                setState(() {
                  _voiceTtsProvider = value;
                  _hasUnsavedChanges = true;
                });
              }
            },
          ),
          const SizedBox(height: 8),
          for (final spec in VoiceProviders.all) ...[
            _buildVoiceProviderCard(spec),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }

  Widget _buildVoiceProviderCard(VoiceProviderSpec spec) {
    final scheme = Theme.of(context).colorScheme;
    final isStt = spec.role == 'stt';
    final isSelected = isStt
        ? _voiceSttProvider == spec.id
        : _voiceTtsProvider == spec.id;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isSelected
              ? scheme.primary.withValues(alpha: 0.5)
              : scheme.outlineVariant.withValues(alpha: 0.5),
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
                      '${spec.displayName} (${isStt ? 'STT' : 'TTS'})',
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      isSelected ? 'Active provider' : 'Select above to use',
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
            controller: _voiceKeyCtrls[spec.id]!,
            label: '${spec.displayName} API Key',
            hint: 'API key…',
            icon: Icons.key_rounded,
          ),
          if (spec.id != 'google_cloud') ...[
            const SizedBox(height: 10),
            TextField(
              controller: _voiceModelCtrls[spec.id],
              decoration: InputDecoration(
                labelText: isStt ? 'STT Model' : 'TTS Model',
                hintText: spec.defaultModel,
                prefixIcon: const Icon(Icons.model_training_outlined),
                isDense: true,
              ),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            controller: _voiceBaseUrlCtrls[spec.id],
            decoration: InputDecoration(
              labelText: 'Endpoint Base URL (optional)',
              hintText: spec.defaultBaseUrl,
              prefixIcon: const Icon(Icons.link_rounded),
              isDense: true,
            ),
          ),
          if (!isStt) ...[
            const SizedBox(height: 10),
            TextField(
              controller: _voiceVoiceCtrls[spec.id],
              decoration: InputDecoration(
                labelText: 'Voice ID',
                hintText: spec.defaultVoice,
                prefixIcon: const Icon(Icons.record_voice_over_outlined),
                isDense: true,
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
      subtitle: 'BYOK cloud inference + BYOK streaming voice',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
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
                    'All inference, LiveTalk, STT, and TTS run BYOK by '
                    'default — no API keys are bundled in releases. Configure '
                    'your provider keys below.',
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
          Text(
            'Decision Model',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'NIM decision model for fast structured decisions: task '
            'routing, shell-command safety checks, and memory '
            'classification. Uses your NVIDIA NIM key; falls back to '
            'local heuristics when unavailable.',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue:
                DecisionModels.options.any((o) => o.id == _decisionModel)
                ? _decisionModel
                : DecisionModels.defaultModel,
            isExpanded: true,
            isDense: true,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.alt_route_rounded),
            ),
            items: [
              for (final o in DecisionModels.options)
                DropdownMenuItem(value: o.id, child: Text(o.label)),
            ],
            onChanged: (value) {
              if (value != null) {
                setState(() {
                  _decisionModel = value;
                  _hasUnsavedChanges = true;
                });
              }
            },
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
              message:
                  (_providerTestResult!['message'] ??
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
      subtitle: 'NVIDIA NIM (default) + free BYOK providers',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Pick a provider for text, vision, and tool-calling turns. '
            'NVIDIA NIM is the default; the rest are free-tier BYOK '
            'providers (Google Gemini, OpenRouter :free models, Groq, '
            'Mistral, Cerebras, GitHub Models, Z.ai, Hugging Face).',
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
          DropdownButtonFormField<String>(
            initialValue:
                ByokProviderCatalog.byId(_activeProvider)?.id ??
                ByokProviderCatalog.nvidiaNim.id,
            isExpanded: true,
            isDense: true,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.cloud_outlined),
            ),
            items: [
              for (final spec in ByokProviderCatalog.all)
                DropdownMenuItem(value: spec.id, child: Text(spec.displayName)),
            ],
            onChanged: (value) {
              if (value != null) _changeActiveProvider(value);
            },
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _openModelCatalog,
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: Text(
                'Browse ${ByokProviderCatalog.byId(_activeProvider)?.displayName ?? 'provider'} models',
              ),
            ),
          ),
          const SizedBox(height: 8),
          for (final spec in ByokProviderCatalog.all) ...[
            _buildByokProviderCard(
              context: context,
              spec: spec,
              keyController: _byokKeyCtrls[spec.id]!,
              selectedModel: _byokSelectedModels[spec.id] ?? spec.fallbackModel,
              models: _byokModels[spec.id] ?? spec.fallbackModels,
              isFetching: _byokFetching[spec.id] ?? false,
              onModelChanged: (model) => setState(() {
                _byokSelectedModels[spec.id] = model;
                _hasUnsavedChanges = true;
              }),
              onFetchModels: () => _fetchByokModels(
                spec: spec,
                apiKey: _byokKeyCtrls[spec.id]!.text,
                applyModels: (models) =>
                    _applyByokModels(providerId: spec.id, models: models),
                setFetching: (v) => setState(() => _byokFetching[spec.id] = v),
              ),
            ),
            const SizedBox(height: 16),
          ],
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
    }.toList()..sort();

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.5)),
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
            hint: 'API key…',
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
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPcBridgeSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    return AdaptiveSection(
      icon: isCupertino
          ? CupertinoIcons.desktopcomputer
          : Icons.computer_rounded,
      title: 'PC Assistant Bridge',
      subtitle: _daemonActive
          ? 'Local daemon active — no server required'
          : 'Bidirectional desktop delegation and mobile approvals',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_daemonActive) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color:
                    (isCupertino ? CupertinoColors.systemGreen : Colors.green)
                        .withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color:
                      (isCupertino ? CupertinoColors.systemGreen : Colors.green)
                          .withValues(alpha: 0.3),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.check_circle_outline_rounded,
                        size: 18,
                        color: isCupertino
                            ? CupertinoColors.systemGreen
                            : Colors.green.shade700,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Local bridge daemon running',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'This device is the PC Assistant host. Point companion '
                    'apps at:',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  SelectableText(
                    widget.localBridgeDaemon!.lanUrl ??
                        widget.localBridgeDaemon!.baseUrl!,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                    ),
                  ),
                  Text(
                    'Discovered automatically on LAN via UDP broadcast.',
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (_daemonPairingToken != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Pairing token (enter on companion device):',
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    SelectableText(
                      _daemonPairingToken!,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        letterSpacing: 0.5,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
          ] else ...[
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
          ],
          TextField(
            controller: _pcRelayUrlCtrl,
            decoration: const InputDecoration(
              labelText: 'Off-LAN E2E-Signed WebSocket Relay (Optional)',
              hintText: 'wss://relay.example.com/zen-bridge',
              prefixIcon: Icon(Icons.vpn_lock_outlined),
              isDense: true,
            ),
          ),
          if (!_daemonActive) ...[
            const SizedBox(height: 10),
            TextField(
              controller: _pcTokenCtrl,
              decoration: const InputDecoration(
                labelText: 'Host Pairing Token (from PC Settings)',
                hintText: 'Required by hosts running the local bridge daemon',
                prefixIcon: Icon(Icons.key_outlined),
                isDense: true,
              ),
            ),
          ],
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
                subtitle: Text(
                  s.tlsFingerprint != null ? '${s.url}  ·  TLS' : s.url,
                  style: const TextStyle(fontSize: 12),
                ),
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

  Widget _buildNetMeshSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final okColor = isCupertino
        ? CupertinoColors.systemGreen
        : Colors.green.shade700;
    return AdaptiveSection(
      icon: isCupertino
          ? CupertinoIcons.dot_radiowaves_left_right
          : Icons.hub_outlined,
      title: 'Cross-Device Agent Network (NetMesh)',
      subtitle: _netMeshRunning
          ? 'Encrypted peer-to-peer mesh active'
          : 'Peer discovery and encrypted remote execution',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                _netMeshRunning
                    ? Icons.check_circle_outline_rounded
                    : Icons.circle_outlined,
                size: 18,
                color: _netMeshRunning
                    ? okColor
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _netMeshRunning ? 'Mesh node running' : 'Mesh node stopped',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (_netMeshPeerId.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Peer ID:',
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            SelectableText(
              _netMeshPeerId,
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            ),
          ],
          if (_netMeshAddress.isNotEmpty) ...[
            const SizedBox(height: 4),
            SelectableText(
              _netMeshAddress,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                icon: _isNetMeshBusy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      )
                    : Icon(
                        _netMeshRunning
                            ? Icons.refresh_rounded
                            : Icons.play_arrow_rounded,
                        size: 17,
                      ),
                label: Text(_netMeshRunning ? 'Restart' : 'Start'),
                onPressed: _isNetMeshBusy ? null : _netMeshToggle,
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.radar_rounded, size: 17),
                label: const Text('Refresh Peers'),
                onPressed: _isNetMeshBusy ? null : _refreshNetMesh,
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(),
          TextField(
            controller: _netMeshPeerIdCtrl,
            decoration: const InputDecoration(
              labelText: 'Peer ID (64-hex Ed25519 public key)',
              prefixIcon: Icon(Icons.badge_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _netMeshAddressCtrl,
            decoration: const InputDecoration(
              labelText: 'Peer Address (host:port)',
              hintText: '192.168.1.50:41000',
              prefixIcon: Icon(Icons.lan_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              icon: const Icon(Icons.link_rounded, size: 17),
              label: const Text('Add Peer'),
              onPressed: _isNetMeshBusy ? null : _netMeshAddPeer,
            ),
          ),
          if (_netMeshPeers.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Divider(),
            ..._netMeshPeers.map(
              (p) => ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: const Icon(Icons.devices_other_rounded, size: 20),
                title: Text(
                  p['name']?.isNotEmpty == true
                      ? p['name']!
                      : (p['peerId'] ?? ''),
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
                subtitle: Text(
                  [
                    if ((p['address'] ?? '').isNotEmpty) p['address']!,
                    if (p['peerId'] != null && p['name']?.isNotEmpty == true)
                      p['peerId']!,
                  ].join('  ·  '),
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSyncLayersSection(BuildContext context, bool isDark) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;
    return AdaptiveSection(
      icon: isCupertino
          ? CupertinoIcons.arrow_right_arrow_left
          : Icons.sync_alt_rounded,
      title: 'Cross-Device Sync',
      subtitle: 'Phone Link style layers over the paired-session channel',
      child: Column(
        children: [
          for (final id in kSyncLayerIds) ...[
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              secondary: Icon(switch (id) {
                'memory' => Icons.psychology_outlined,
                'notifications' => Icons.notifications_outlined,
                'clipboard' => Icons.content_paste_outlined,
                _ => Icons.folder_outlined,
              }, color: scheme.primary),
              title: Text(
                kSyncLayerCatalog[id]?.title ?? id,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                kSyncLayerCatalog[id]?.subtitle ?? '',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              value: _syncLayers[id] ?? false,
              onChanged: (val) async {
                setState(() => _syncLayers[id] = val);
                await widget.keyVault.setSyncLayerEnabled(id, val);
              },
            ),
            if (id != kSyncLayerIds.last) const Divider(height: 8),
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
          _buildInfoRow(context, 'AI Engine', 'NVIDIA NIM (cloud)'),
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
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
