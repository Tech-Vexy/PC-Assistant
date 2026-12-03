import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../../../core/database/local_database.dart';
import '../../../core/security/key_vault.dart';
import '../../../core/security/sensitive_app_guard.dart';
import '../../../platform/android/android_bridge.dart';
import '../theme/zen_theme.dart';
import '../widgets/adaptive_components.dart';

/// Standalone route/sheet wrapper for [SecurityShieldTab] with adaptive
/// Cupertino / Material 3 navigation chrome.
class SecurityShieldScreen extends StatelessWidget {
  final LocalDatabase database;
  final SensitiveAppGuard guard;
  final AndroidBridge? androidBridge;
  final KeyVault? keyVault;

  const SecurityShieldScreen({
    super.key,
    required this.database,
    required this.guard,
    this.androidBridge,
    this.keyVault,
  });

  @override
  Widget build(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final isWide = ZenAdaptive.isWide(context);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !isWide,
        leading: isWide
            ? IconButton(
                icon: Icon(
                  isCupertino ? CupertinoIcons.xmark : Icons.close_rounded,
                ),
                tooltip: 'Close',
                onPressed: () => Navigator.pop(context),
              )
            : null,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isCupertino
                  ? CupertinoIcons.shield_lefthalf_fill
                  : Icons.shield_outlined,
              size: 20,
              color: scheme.primary,
            ),
            const SizedBox(width: 8),
            const Text(
              'Privacy Shield',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
            ),
          ],
        ),
      ),
      body: SecurityShieldTab(
        database: database,
        guard: guard,
        androidBridge: androidBridge,
        keyVault: keyVault,
      ),
    );
  }
}

class SecurityShieldTab extends StatefulWidget {
  final LocalDatabase database;
  final SensitiveAppGuard guard;
  final AndroidBridge? androidBridge;
  final KeyVault? keyVault;
  final Map<String, dynamic>? initialAdminStatus;

  const SecurityShieldTab({
    super.key,
    required this.database,
    required this.guard,
    this.androidBridge,
    this.keyVault,
    this.initialAdminStatus,
  });

  @override
  State<SecurityShieldTab> createState() => _SecurityShieldTabState();
}

class _SecurityShieldTabState extends State<SecurityShieldTab> {
  int _selectedSection = 0;
  Set<String> _customPackages = {};
  List<Map<String, dynamic>> _auditLogs = [];
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  Map<String, dynamic>? _adminStatus;
  bool _assistantUnlockEnabled = true;
  bool _isAccessibilityEnabled = false;
  bool _isNotifListenerEnabled = false;
  bool _isBatteryExempt = true;
  bool _isShizukuAuthorized = false;
  String? _foregroundPkg;

  @override
  void initState() {
    super.initState();
    _adminStatus = widget.initialAdminStatus;
    _loadData();
    _loadAdminSecurityPosture();
  }

  Future<void> _loadAdminSecurityPosture() async {
    if (widget.keyVault != null) {
      final enabled = await widget.keyVault!.isAssistantUnlockEnabled();
      if (mounted) {
        setState(() => _assistantUnlockEnabled = enabled);
      }
    }
    final bridge = widget.androidBridge;
    if (bridge != null && bridge.isAndroid) {
      final status = await bridge.getDeviceAdminStatus();
      final a11y = await bridge.isAccessibilityEnabled();
      final notif = await bridge.isNotificationListenerEnabled();
      final battery = await bridge.isBatteryOptimizationIgnored();
      final shizuku = await bridge.getShizukuStatus();
      final fg = await bridge.getActivePackageName();
      final heuristics = await bridge.scanDynamicSensitivePackages();
      if (heuristics.isNotEmpty) {
        widget.guard.registerHeuristicPackages(heuristics);
      }
      if (mounted) {
        setState(() {
          if (status['status'] == 'done') {
            _adminStatus = status;
            if (status['assistant_unlock_enabled'] is bool) {
              _assistantUnlockEnabled =
                  status['assistant_unlock_enabled'] as bool;
            }
          }
          _isAccessibilityEnabled = a11y;
          _isNotifListenerEnabled = notif;
          _isBatteryExempt = battery;
          _isShizukuAuthorized = shizuku['authorized'] == true;
          _foregroundPkg = fg;
        });
      }
    }
  }

  Future<void> _shieldCurrentForegroundApp() async {
    final bridge = widget.androidBridge;
    final pkg = (await bridge?.getActivePackageName()) ?? _foregroundPkg;
    if (!mounted) return;
    if (pkg == null ||
        pkg.trim().isEmpty ||
        pkg.contains('com.veldrine.zen_ai')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'No external foreground app detected yet — enter package ID or '
            'switch apps first.',
          ),
        ),
      );
      return;
    }
    widget.database.saveProtectedPackage(pkg);
    widget.guard.addProtectedPackage(pkg);
    await bridge?.updateProtectedPackages(
      widget.guard.customProtectedPackages.toList(),
    );
    _loadData();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Shielded foreground app "$pkg".')),
    );
  }

  Future<void> _toggleAssistantUnlock(bool value) async {
    final bridge = widget.androidBridge;
    if (bridge != null && bridge.isAndroid) {
      final res = await bridge.setAssistantUnlockEnabled(value);
      if (res['status'] != 'done') {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              (res['error'] ?? 'Owner authentication required.').toString(),
            ),
          ),
        );
        return;
      }
    }
    await widget.keyVault?.setAssistantUnlockEnabled(value);
    if (!mounted) return;
    setState(() => _assistantUnlockEnabled = value);
    await _loadAdminSecurityPosture();
  }

  Future<void> _grantOrRevokeAdmin() async {
    final bridge = widget.androidBridge;
    if (bridge == null || !bridge.isAndroid) return;
    final isActive = _adminStatus?['is_device_admin_active'] == true;
    if (!isActive) {
      await bridge.requestDeviceAdmin();
      await _loadAdminSecurityPosture();
      return;
    }
    final res = await bridge.revokeDeviceAdmin();
    if (!mounted) return;
    if (res['status'] == 'revoked') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Device Administrator deactivated.')),
      );
    } else if (res['error'] != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res['error'].toString())),
      );
    }
    await _loadAdminSecurityPosture();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _loadData() {
    setState(() {
      _customPackages = widget.database.loadCustomProtectedPackages();
      _auditLogs = widget.database.getRecentAudits(limit: 100);
    });
  }

  Future<void> _showAddCustomPackageDialog() async {
    final pkg = await AdaptiveNavigation.promptTextDialog(
      context,
      title: 'Protect App Package',
      message:
          'Add an application package ID to block screen capture, inspection, '
          'and automation while foregrounded.',
      hintText: 'com.example.privateapp',
      confirmLabel: 'Protect',
    );

    if (pkg == null || pkg.isEmpty || !mounted) return;
    widget.database.saveProtectedPackage(pkg);
    widget.guard.addProtectedPackage(pkg);
    widget.androidBridge?.updateProtectedPackages(
      widget.guard.customProtectedPackages.toList(),
    );
    _loadData();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Package "$pkg" added to Privacy Shield.')),
    );
  }

  void _removeCustomPackage(String pkg) {
    widget.database.removeProtectedPackage(pkg);
    widget.guard.removeProtectedPackage(pkg);
    widget.androidBridge?.updateProtectedPackages(
      widget.guard.customProtectedPackages.toList(),
    );
    _loadData();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Package "$pkg" removed from Privacy Shield.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: AdaptiveSegmentedControl<int>(
                selected: _selectedSection,
                onChanged: (idx) => setState(() => _selectedSection = idx),
                segments: [
                  AdaptiveSegment(
                    value: 0,
                    label: 'Policies',
                    icon: isCupertino
                        ? CupertinoIcons.checkmark_shield
                        : Icons.verified_user_outlined,
                  ),
                  AdaptiveSegment(
                    value: 1,
                    label: 'Protected Apps',
                    icon: isCupertino
                        ? CupertinoIcons.lock_shield
                        : Icons.lock_outline_rounded,
                  ),
                  AdaptiveSegment(
                    value: 2,
                    label: 'Audit Log',
                    icon: isCupertino
                        ? CupertinoIcons.doc_text_search
                        : Icons.history_rounded,
                  ),
                ],
              ),
            ),
            if (_selectedSection != 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: AdaptiveSearchBar(
                        controller: _searchController,
                        placeholder: _selectedSection == 1
                            ? 'Filter protected packages...'
                            : 'Filter tool executions or block reasons...',
                        onChanged: (val) =>
                            setState(() => _searchQuery = val.trim()),
                      ),
                    ),
                    if (_selectedSection == 1) ...[
                      if (widget.androidBridge != null &&
                          widget.androidBridge!.isAndroid) ...[
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          tooltip: '1-Tap Shield Current Foreground App',
                          onPressed: _shieldCurrentForegroundApp,
                          icon: const Icon(Icons.bolt_rounded, size: 18),
                        ),
                      ],
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: _showAddCustomPackageDialog,
                        icon: Icon(
                          isCupertino ? CupertinoIcons.add : Icons.add_rounded,
                          size: 18,
                        ),
                        label: const Text('Add'),
                      ),
                    ] else ...[
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: 'Refresh audit log',
                        icon: Icon(
                          isCupertino
                              ? CupertinoIcons.refresh
                              : Icons.refresh_rounded,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                        onPressed: _loadData,
                      ),
                    ],
                  ],
                ),
              ),
            Expanded(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                child: switch (_selectedSection) {
                  0 => _buildPoliciesList(context),
                  1 => _buildCustomPackagesList(context),
                  _ => _buildAuditLogsList(context),
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPoliciesList(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final shieldAccent =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);

    return ListView(
      key: const ValueKey('policies'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: shieldAccent.withValues(alpha: isDark ? 0.12 : 0.10),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: shieldAccent.withValues(alpha: 0.45),
            ),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: shieldAccent.withValues(alpha: 0.18),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.verified_user_rounded,
                  color: shieldAccent,
                  size: 26,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Sensitive App Shield Active',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Automatically halts screenshots, camera frames, '
                      'accessibility tree reads, and synthetic input whenever '
                      'protected windows are foregrounded.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        _buildDeviceAdminLockCard(context),
        if (Platform.isAndroid ||
            (widget.androidBridge?.isAndroid ?? false)) ...[
          const SizedBox(height: 18),
          _buildRestrictedSettingsWizardCard(context),
        ],
        const SizedBox(height: 18),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            'Built-In Protection Policies',
            style: theme.textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(height: 10),
        _buildPolicyTile(
          context,
          icon: Icons.sim_card_outlined,
          title: 'SIM Toolkit & Carrier Menus',
          subtitle: 'com.android.stk, stk2, MediaTek STK, Qualcomm UIM, '
              'Samsung STK. Blocks SIM-based credential prompts.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.payments_outlined,
          title: 'Mobile Money & Carrier Wallets',
          subtitle: 'M-Pesa, Airtel Money, MTN MobileMoney, MyMTN. '
              'Prevents unintended mobile money transfers.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.account_balance_outlined,
          title: 'Banking & FinTech Applications',
          subtitle: 'Chase, BofA, Wells Fargo, Revolut, Monzo, PayPal, '
              'Cash App, Venmo, Wise.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.currency_bitcoin_outlined,
          title: 'Crypto & Web3 Wallets',
          subtitle:
              'MetaMask, Coinbase, Trust Wallet, Binance, Ledger Live.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.password_outlined,
          title: '2FA & Password Managers',
          subtitle: 'Bitwarden, 1Password, LastPass, KeePass, '
              'Google Authenticator, Authy, Duo.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.visibility_off_outlined,
          title: 'FLAG_SECURE & Confidential Windows',
          subtitle: 'Hardware-enforced secure surfaces and confidential '
              'desktop windows are strictly excluded from CUA vision.',
        ),
        _buildPolicyTile(
          context,
          icon: Icons.phonelink_lock_rounded,
          title: 'Lockscreen Bouncer & Safe-Only Gate',
          subtitle: 'Hard-blocks Accessibility taps, text input, and '
              'screenshots while locked; personal tools require OS Biometric '
              'or Extend Unlock.',
        ),
      ],
    );
  }

  Widget _buildDeviceAdminLockCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final okColor =
        isDark ? const Color(0xFF34D399) : const Color(0xFF059669);
    final warnColor =
        isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626);

    final status = _adminStatus;
    final isAndroidView = Platform.isAndroid ||
        (widget.androidBridge?.isAndroid ?? false) ||
        status != null;
    final isAdmin = status?['is_device_admin_active'] == true;
    final isSecure = status == null || status['is_device_secure'] != false;
    final isFrozen = status?['unlock_security_frozen'] == true;
    final failedCount = (status?['failed_unlock_attempts'] as int?) ?? 0;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: isFrozen
              ? warnColor.withValues(alpha: 0.55)
              : scheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.admin_panel_settings_outlined,
                color: isFrozen
                    ? warnColor
                    : (isAdmin ? okColor : scheme.primary),
                size: 22,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Device Admin & Secure Unlock Guard',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (isAndroidView && widget.androidBridge != null)
                FilledButton.tonal(
                  onPressed: _grantOrRevokeAdmin,
                  child: Text(isAdmin ? 'Revoke' : 'Grant'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Least-privilege policy (screen lock, 3-strike brute-force '
            'freeze, encryption check). Unlock uses OS Biometric / Extend '
            'Unlock and never stores or types your PIN.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _buildPostureChip(
                label: isAdmin
                    ? 'Admin: Least-Privilege Active'
                    : 'Admin: Inactive',
                color: isAdmin ? okColor : scheme.secondary,
              ),
              _buildPostureChip(
                label: isSecure
                    ? 'Keyguard: Hardware Secure'
                    : 'Keyguard: Unsecured Warning',
                color: isSecure ? okColor : warnColor,
              ),
              _buildPostureChip(
                label: isFrozen
                    ? 'Intrusion Freeze ($failedCount failed)'
                    : 'Intrusion Guard: Clear ($failedCount/3)',
                color: isFrozen ? warnColor : okColor,
              ),
              _buildPostureChip(
                label: 'Bouncer Accessibility: Blocked',
                color: scheme.primary,
              ),
              _buildPostureChip(
                label:
                    'Dynamic Heuristics: ${widget.guard.dynamicHeuristicPackages.length} apps',
                color: scheme.tertiary,
              ),
            ],
          ),
          const Divider(height: 22),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Allow OS Keyguard Unlock Prompts',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: Text(
              'Wakes screen and requests Face / Biometric / Extend Unlock '
              'when a command needs an unlocked device.',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            value: _assistantUnlockEnabled,
            onChanged: _toggleAssistantUnlock,
          ),
        ],
      ),
    );
  }

  Widget _buildPostureChip({required String label, required Color color}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.40)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _buildRestrictedSettingsWizardCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bridge = widget.androidBridge;
    final isAdmin = _adminStatus?['is_device_admin_active'] == true;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.rocket_launch_outlined, color: scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Restricted Settings & OS Survival Wizard',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'On Android 13/14+, open App Info first and tap ⋮ → Allow '
            'restricted settings before enabling Accessibility & Notification '
            'Access.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 10),
          _buildWizardStepRow(
            context,
            step: '1. App Info → Allow Restricted Settings',
            done: _isAccessibilityEnabled && _isNotifListenerEnabled,
            actionLabel: 'App Info',
            onPressed: () async {
              await bridge?.openRestrictedSettingsAppInfo();
            },
          ),
          _buildWizardStepRow(
            context,
            step: '2. Accessibility & SoM Screen Grounding',
            done: _isAccessibilityEnabled,
            actionLabel: 'Enable',
            onPressed: () async {
              await bridge?.openAccessibilitySettings();
            },
          ),
          _buildWizardStepRow(
            context,
            step: '3. Notification Daemon & Silent Reply',
            done: _isNotifListenerEnabled,
            actionLabel: 'Enable',
            onPressed: () async {
              await bridge?.openNotificationListenerSettings();
            },
          ),
          _buildWizardStepRow(
            context,
            step: '4. Unrestricted Battery Survival (FGS)',
            done: _isBatteryExempt,
            actionLabel: 'Exempt',
            onPressed: () async {
              await bridge?.requestIgnoreBatteryOptimization();
              await _loadAdminSecurityPosture();
            },
          ),
          _buildWizardStepRow(
            context,
            step: '5. Least-Privilege Device Admin',
            done: isAdmin,
            actionLabel: 'Grant',
            onPressed: _grantOrRevokeAdmin,
          ),
          _buildWizardStepRow(
            context,
            step: '6. Shizuku Tier-2 System Toggles (Optional)',
            done: _isShizukuAuthorized,
            actionLabel: 'Authorize',
            onPressed: () async {
              await bridge?.requestShizukuPermission();
              await _loadAdminSecurityPosture();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildWizardStepRow(
    BuildContext context, {
    required String step,
    required bool done,
    required String actionLabel,
    required VoidCallback onPressed,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final okColor = ZenAdaptive.isDark(context)
        ? const Color(0xFF34D399)
        : const Color(0xFF059669);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(
            done ? Icons.check_circle_rounded : Icons.radio_button_unchecked,
            size: 18,
            color: done ? okColor : scheme.outline,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              step,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (!done)
            TextButton(
              onPressed: onPressed,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(0, 30),
              ),
              child: Text(actionLabel),
            ),
        ],
      ),
    );
  }

  Widget _buildCustomPackagesList(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final query = _searchQuery.toLowerCase();
    final filtered = _customPackages
        .where((pkg) => query.isEmpty || pkg.toLowerCase().contains(query))
        .toList();

    if (filtered.isEmpty) {
      return Center(
        key: const ValueKey('packages_empty'),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.add_moderator_outlined,
                size: 46,
                color: scheme.outline,
              ),
              const SizedBox(height: 10),
              Text(
                _customPackages.isEmpty
                    ? 'No custom protected apps yet'
                    : 'No matching package IDs',
                style: theme.textTheme.titleSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Add any sensitive work or personal app ID to shield it from '
                'vision and automation.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (_customPackages.isEmpty) ...[
                const SizedBox(height: 16),
                FilledButton.tonalIcon(
                  onPressed: _showAddCustomPackageDialog,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('Protect an App'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      key: const ValueKey('packages_list'),
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      itemCount: filtered.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (ctx, idx) {
        final pkg = filtered[idx];
        return Dismissible(
          key: ValueKey('pkg_$pkg'),
          direction: DismissDirection.endToStart,
          onDismissed: (_) => _removeCustomPackage(pkg),
          background: Container(
            alignment: Alignment.centerRight,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            decoration: BoxDecoration(
              color: scheme.errorContainer,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(
              Icons.delete_outline_rounded,
              color: scheme.onErrorContainer,
            ),
          ),
          child: Card(
            child: ListTile(
              leading: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.lock_outline_rounded,
                  size: 18,
                  color: scheme.primary,
                ),
              ),
              title: Text(
                pkg,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  fontSize: 13,
                ),
              ),
              subtitle: Text(
                'User-defined shield rule · Swipe to remove',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
              trailing: IconButton(
                icon: Icon(
                  Icons.delete_outline_rounded,
                  color: scheme.error,
                  size: 20,
                ),
                tooltip: 'Remove package',
                onPressed: () => _removeCustomPackage(pkg),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildAuditLogsList(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final query = _searchQuery.toLowerCase();

    final filtered = _auditLogs.where((log) {
      if (query.isEmpty) return true;
      final tool = (log['tool_name'] ?? '').toString().toLowerCase();
      final reason = (log['block_reason'] ?? '').toString().toLowerCase();
      final args = (log['args_json'] ?? '').toString().toLowerCase();
      return tool.contains(query) ||
          reason.contains(query) ||
          args.contains(query);
    }).toList();

    if (filtered.isEmpty) {
      return Center(
        key: const ValueKey('audits_empty'),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.history_edu_outlined,
                size: 46,
                color: scheme.outline,
              ),
              const SizedBox(height: 10),
              Text(
                _auditLogs.isEmpty
                    ? 'No tool audit records yet'
                    : 'No matching audit entries',
                style: theme.textTheme.titleSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final okColor =
        isDark ? const Color(0xFF34D399) : const Color(0xFF059669);

    return ListView.separated(
      key: const ValueKey('audits_list'),
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      itemCount: filtered.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (ctx, idx) {
        final log = filtered[idx];
        final toolName = log['tool_name'] as String? ?? 'tool';
        final isBlocked = (log['is_blocked'] as int? ?? 0) == 1;
        final blockReason = log['block_reason'] as String?;
        final time = DateTime.fromMillisecondsSinceEpoch(
          log['timestamp'] as int? ?? 0,
        );
        final timeStr = '${time.hour.toString().padLeft(2, '0')}:'
            '${time.minute.toString().padLeft(2, '0')}:'
            '${time.second.toString().padLeft(2, '0')}';

        return Container(
          decoration: BoxDecoration(
            color: isBlocked
                ? scheme.errorContainer.withValues(alpha: isDark ? 0.25 : 0.45)
                : scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: isBlocked
                  ? scheme.error.withValues(alpha: 0.4)
                  : scheme.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          child: ListTile(
            leading: Icon(
              isBlocked
                  ? Icons.block_rounded
                  : Icons.check_circle_outline_rounded,
              color: isBlocked ? scheme.error : okColor,
              size: 20,
            ),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    toolName,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13.5,
                    ),
                  ),
                ),
                Text(
                  timeStr,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 3),
              child: isBlocked && blockReason != null
                  ? Text(
                      'BLOCKED: $blockReason',
                      style: TextStyle(
                        color: scheme.error,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  : Text(
                      log['args_json'] != null
                          ? 'Args: ${log['args_json']}'
                          : 'Executed cleanly',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPolicyTile(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        child: ListTile(
          leading: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: scheme.primary, size: 19),
          ),
          title: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              subtitle,
              style: TextStyle(
                fontSize: 11.5,
                color: scheme.onSurfaceVariant,
                height: 1.3,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
