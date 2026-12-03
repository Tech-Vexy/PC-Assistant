import 'dart:typed_data';

/// Shield to safeguard sensitive applications from being accessed,
/// inspected, automated, or screenshotted by Device Assistant while
/// cloud inference is active.
class SensitiveAppGuard {
  static const int categoryFinance =
      3; // Android ApplicationInfo.CATEGORY_FINANCE

  /// Default package blacklist covering Banking, FinTech, SIM Toolkit,
  /// 2FA, Crypto Wallets, and Password Managers.
  static final Set<String> defaultBlacklist = {
    // SIM Toolkit (STK) & Carrier Menus
    'com.android.stk',
    'com.android.stk2',
    'com.mediatek.stk',
    'com.qualcomm.qti.uim',
    'com.samsung.android.app.telephonyui.stk',
    'com.sec.android.app.servicemodeapp',

    // Mobile Money & Carrier STK Menus
    'ke.co.safaricom.mpesa',
    'com.safaricom.mpesa.lifestyle',
    'com.airtel.africa.airtelmoney',
    'com.mtn.mymtn',

    // Global Banking & FinTech Apps
    'com.chase.sig.android',
    'com.infonow.bofa',
    'com.wf.wellsfargomobile',
    'com.citi.citimobile',
    'com.capitalone.mobile.banking',
    'com.revolut.revolut',
    'co.monzo',
    'com.paypal.android.p2pmobile',
    'com.squareup.cash',
    'com.venmo',
    'com.transferwise.android',

    // Crypto & Web3 Wallets
    'io.metamask',
    'com.coinbase.android',
    'com.wallet.crypto.trustapp',
    'com.binance.dev',
    'com.ledger.live',

    // 2FA & Password Managers
    'com.onepassword.android',
    'com.x8bit.bitwarden',
    'com.lastpass.lpandroid',
    'org.keepassdroid',
    'keepass2android.keepass2android',
    'com.google.android.apps.authenticator2',
    'com.authy.authy',
    'com.yubico.yubioath',
    'com.duosecurity.duomobile',
    'com.microsoft.msa.authenticator',

    // Government & Identity
    'gov.id',
    'org.torproject.torbrowser',
  };

  /// Sensitive desktop executable names, process identifiers, and window keywords
  /// on Linux and Windows (Password Managers, 2FA, Hardware Wallets, OS Elevation).
  static final Set<String> desktopSensitiveIdentifiers = {
    '1password',
    '1password.exe',
    'bitwarden',
    'bitwarden.exe',
    'keepass',
    'keepass2',
    'keepassxc',
    'keepassxc.exe',
    'lastpass',
    'authy',
    'yubico authenticator',
    'yubioath-desktop',
    'ledger live',
    'ledger live.exe',
    'trezor suite',
    'metamask',
    'tor browser',
    'gnome-keyring',
    'gcr-prompter',
    'polkit-gnome-authentication-agent',
    'lxqt-policykit-agent',
    'credentialuibroker',
    'credentialuibroker.exe',
    'consent.exe',
  };

  final Set<String> _customBlacklist = {};
  final Set<String> _dynamicHeuristicBlacklist = {};

  static final RegExp _otpKeywordPattern = RegExp(
    r'\b(otp|verification|passcode|security code|one-time|2fa|auth code|login code)\b',
    caseSensitive: false,
  );
  static final RegExp _otpDigitsPattern = RegExp(r'\b\d{4,8}\b');

  SensitiveAppGuard({
    Set<String>? customBlacklist,
    Set<String>? dynamicHeuristicBlacklist,
  }) {
    if (customBlacklist != null) {
      _customBlacklist.addAll(
        customBlacklist.map((e) => e.trim().toLowerCase()),
      );
    }
    if (dynamicHeuristicBlacklist != null) {
      _dynamicHeuristicBlacklist.addAll(
        dynamicHeuristicBlacklist.map((e) => e.trim().toLowerCase()),
      );
    }
  }

  /// Returns an unmodifiable view of custom user-protected packages
  Set<String> get customProtectedPackages => Set.unmodifiable(_customBlacklist);
  Set<String> get customBlacklist => Set.unmodifiable(_customBlacklist);

  /// Packages automatically flagged by AutofillService, Biometric, or OTP heuristics.
  Set<String> get dynamicHeuristicPackages =>
      Set.unmodifiable(_dynamicHeuristicBlacklist);

  /// Adds a package to the user's custom protected list
  void addProtectedPackage(String packageName) {
    final normalized = packageName.trim().toLowerCase();
    if (normalized.isNotEmpty) {
      _customBlacklist.add(normalized);
    }
  }

  /// Removes a package from the custom protected list
  void removeProtectedPackage(String packageName) {
    _customBlacklist.remove(packageName.trim().toLowerCase());
  }

  /// Registers packages discovered dynamically via Android PackageManager
  /// capability heuristics (AutofillService, BiometricPrompt, SMS Retriever).
  void registerHeuristicPackages(Iterable<String> packages) {
    for (final pkg in packages) {
      final normalized = pkg.trim().toLowerCase();
      if (normalized.isNotEmpty) {
        _dynamicHeuristicBlacklist.add(normalized);
      }
    }
  }

  /// Convenience helper to check if a package is protected
  bool isPackageProtected(String packageName) {
    return evaluate(packageName: packageName).isBlocked;
  }

  /// Alias for isPackageProtected
  bool isPackageSensitive(String packageName) =>
      isPackageProtected(packageName);

  /// Returns whether a given application package or category is protected.
  /// If protected, screen capture, UI inspection, and automated input must be rejected.
  SecurityDecision evaluate({
    required String? packageName,
    int? applicationCategory,
    bool isFlagSecure = false,
  }) {
    // 1. Android Window FLAG_SECURE check
    if (isFlagSecure) {
      return const SecurityDecision(
        isBlocked: true,
        reason:
            'Window has FLAG_SECURE enabled. Screen capture and reading blocked.',
      );
    }

    if (packageName == null || packageName.isEmpty) {
      return const SecurityDecision(isBlocked: false);
    }

    final pkg = packageName.trim().toLowerCase();

    // 2. SIM Toolkit check (exact or substring heuristic)
    if (pkg.contains('.stk') ||
        pkg.endsWith('.stk') ||
        pkg.contains('simtoolkit')) {
      return SecurityDecision(
        isBlocked: true,
        reason:
            'SIM Toolkit ($pkg) is protected. Device Assistant cannot view or automate SIM operations.',
      );
    }

    // 3. Explicit default blacklist
    if (defaultBlacklist.contains(pkg)) {
      return SecurityDecision(
        isBlocked: true,
        reason:
            'Package $pkg is in the sensitive security blacklist (Banking/FinTech/2FA/Wallet).',
      );
    }

    // 4. Custom blacklist
    if (_customBlacklist.contains(pkg)) {
      return SecurityDecision(
        isBlocked: true,
        reason: 'Package $pkg was marked as protected by user policy.',
      );
    }

    // 5. Desktop sensitive process / executable check
    if (desktopSensitiveIdentifiers.contains(pkg)) {
      return SecurityDecision(
        isBlocked: true,
        reason:
            'Desktop application "$pkg" is in the sensitive security blacklist (Password Manager/2FA/Wallet/Elevation).',
      );
    }

    // 6. Dynamic capability heuristic blocklist
    if (_dynamicHeuristicBlacklist.contains(pkg)) {
      return SecurityDecision(
        isBlocked: true,
        reason:
            'Package $pkg was flagged by dynamic security capability heuristics.',
      );
    }

    // 7. Android CATEGORY_FINANCE check
    if (applicationCategory != null && applicationCategory == categoryFinance) {
      return SecurityDecision(
        isBlocked: true,
        reason: 'Application $pkg is categorized as Finance. Action blocked.',
      );
    }

    return const SecurityDecision(isBlocked: false);
  }

  /// Evaluates both static blocklists and dynamic OS capability declarations
  /// (`AutofillService`, `BiometricPrompt`, `SMS_RETRIEVED` receivers).
  SecurityDecision evaluateCapabilities({
    required String? packageName,
    int? applicationCategory,
    bool isFlagSecure = false,
    bool declaresAutofillService = false,
    bool usesBiometricPrompt = false,
    bool declaresSmsRetriever = false,
  }) {
    final baseDecision = evaluate(
      packageName: packageName,
      applicationCategory: applicationCategory,
      isFlagSecure: isFlagSecure,
    );
    if (baseDecision.isBlocked) return baseDecision;

    final pkg = packageName?.trim().toLowerCase() ?? '';
    if (declaresAutofillService) {
      if (pkg.isNotEmpty) _dynamicHeuristicBlacklist.add(pkg);
      return SecurityDecision(
        isBlocked: true,
        reason: 'App "$pkg" declares AutofillService (Password/Vault Guard).',
      );
    }

    final sensitiveNameHint = pkg.contains('bank') ||
        pkg.contains('wallet') ||
        pkg.contains('vault') ||
        pkg.contains('authenticator') ||
        pkg.contains('passkey') ||
        pkg.contains('mpesa') ||
        pkg.contains('fintech') ||
        pkg.contains('money') ||
        pkg.contains('cash');

    if (sensitiveNameHint && (usesBiometricPrompt || declaresSmsRetriever)) {
      if (pkg.isNotEmpty) _dynamicHeuristicBlacklist.add(pkg);
      return SecurityDecision(
        isBlocked: true,
        reason:
            'App "$pkg" matched dynamic Biometric/OTP financial security heuristics.',
      );
    }

    if (usesBiometricPrompt && declaresSmsRetriever && pkg.isNotEmpty) {
      _dynamicHeuristicBlacklist.add(pkg);
      return SecurityDecision(
        isBlocked: true,
        reason:
            'App "$pkg" combines BiometricPrompt and SMS OTP Retriever capabilities.',
      );
    }

    return const SecurityDecision(isBlocked: false);
  }

  /// Synchronously zeroes out [rawPixelBuffer] in-place BEFORE JPEG/PNG
  /// compression whenever a protected mobile app or desktop window is active.
  /// Returns `true` if the pixel buffer was blacked out.
  bool redactRawFrameBufferInPlace(
    Uint8List rawPixelBuffer, {
    String? packageName,
    int? applicationCategory,
    bool isFlagSecure = false,
    bool declaresAutofillService = false,
    bool usesBiometricPrompt = false,
    bool declaresSmsRetriever = false,
    List<Map<String, dynamic>>? desktopWindows,
  }) {
    final mobileDecision = evaluateCapabilities(
      packageName: packageName,
      applicationCategory: applicationCategory,
      isFlagSecure: isFlagSecure,
      declaresAutofillService: declaresAutofillService,
      usesBiometricPrompt: usesBiometricPrompt,
      declaresSmsRetriever: declaresSmsRetriever,
    );

    final desktopDecision = desktopWindows != null
        ? evaluateDesktopWindows(desktopWindows)
        : const SecurityDecision(isBlocked: false);

    if (mobileDecision.isBlocked || desktopDecision.isBlocked) {
      rawPixelBuffer.fillRange(0, rawPixelBuffer.length, 0);
      return true;
    }
    return false;
  }

  /// Filters an encoded JPEG/PNG frame against [SensitiveAppGuard], returning
  /// either `null` or a solid black 16x16 JPEG frame when blocked.
  Uint8List? guardEncodedFrame(
    Uint8List? frameBytes, {
    String? packageName,
    bool isFlagSecure = false,
    List<Map<String, dynamic>>? desktopWindows,
    bool returnBlackJpegWhenBlocked = false,
  }) {
    if (frameBytes == null) return null;
    final mobileBlocked = evaluate(
      packageName: packageName,
      isFlagSecure: isFlagSecure,
    ).isBlocked;
    final desktopBlocked = desktopWindows != null &&
        evaluateDesktopWindows(desktopWindows).isBlocked;

    if (mobileBlocked || desktopBlocked) {
      return returnBlackJpegWhenBlocked ? generateBlackoutJpeg() : null;
    }
    return frameBytes;
  }

  /// Scrubs OTP codes and blocks notifications originating from protected apps.
  /// Returns `null` if the notification must be completely dropped.
  Map<String, dynamic>? scrubNotification({
    required String packageName,
    required String title,
    required String text,
  }) {
    if (isPackageProtected(packageName)) {
      return null;
    }
    var scrubbedTitle = title;
    var scrubbedText = text;
    var otpRedacted = false;

    if (_otpKeywordPattern.hasMatch(title) &&
        _otpDigitsPattern.hasMatch(title)) {
      scrubbedTitle = title.replaceAll(_otpDigitsPattern, '[REDACTED_OTP]');
      otpRedacted = true;
    }
    if (_otpKeywordPattern.hasMatch(text) && _otpDigitsPattern.hasMatch(text)) {
      scrubbedText = text.replaceAll(_otpDigitsPattern, '[REDACTED_OTP]');
      otpRedacted = true;
    }
    return {
      'packageName': packageName,
      'title': scrubbedTitle,
      'text': scrubbedText,
      'otpRedacted': otpRedacted,
    };
  }

  /// Minimal valid solid-black JFIF frame containing zero user pixels.
  static Uint8List generateBlackoutJpeg() {
    return Uint8List.fromList(const <int>[
      0xFF,
      0xD8,
      0xFF,
      0xE0,
      0x00,
      0x10,
      0x4A,
      0x46,
      0x49,
      0x46,
      0x00,
      0x01,
      0x01,
      0x00,
      0x00,
      0x01,
      0x00,
      0x01,
      0x00,
      0x00,
      0xFF,
      0xDB,
      0x00,
      0x43,
      0x00,
      0x08,
      0x06,
      0x06,
      0x07,
      0x06,
      0x05,
      0x08,
      0x07,
      0x07,
      0x07,
      0x09,
      0x09,
      0x08,
      0x0A,
      0x0C,
      0x14,
      0x0D,
      0x0C,
      0x0B,
      0x0B,
      0x0C,
      0x19,
      0x12,
      0x13,
      0x0F,
      0x14,
      0x1D,
      0x1A,
      0x1F,
      0x1E,
      0x1D,
      0x1A,
      0x1C,
      0x1C,
      0x20,
      0x24,
      0x2E,
      0x27,
      0x20,
      0x22,
      0x2C,
      0x23,
      0x1C,
      0x1C,
      0x28,
      0x37,
      0x29,
      0x2C,
      0x30,
      0x31,
      0x34,
      0x34,
      0x34,
      0x1F,
      0x27,
      0x39,
      0x3D,
      0x38,
      0x32,
      0x3C,
      0x2E,
      0x33,
      0x34,
      0x32,
      0xFF,
      0xC0,
      0x00,
      0x0B,
      0x08,
      0x00,
      0x10,
      0x00,
      0x10,
      0x01,
      0x01,
      0x11,
      0x00,
      0xFF,
      0xC4,
      0x00,
      0x14,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0xFF,
      0xC4,
      0x00,
      0x14,
      0x10,
      0x01,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0xFF,
      0xDA,
      0x00,
      0x08,
      0x01,
      0x01,
      0x00,
      0x00,
      0x3F,
      0x00,
      0x00,
      0xFF,
      0xD9,
    ]);
  }

  /// Evaluates a desktop window (reported by CUA Driver `list_windows`) for sensitive content.
  SecurityDecision evaluateDesktopWindow({
    String? appName,
    String? windowTitle,
    String? processName,
  }) {
    final candidates = [
      if (appName != null) appName.trim().toLowerCase(),
      if (processName != null) processName.trim().toLowerCase(),
    ].where((s) => s.isNotEmpty).toList();

    for (final candidate in candidates) {
      if (_customBlacklist.contains(candidate) ||
          defaultBlacklist.contains(candidate)) {
        return SecurityDecision(
          isBlocked: true,
          reason:
              'Desktop window "$candidate" is protected by security policy.',
        );
      }
      for (final sensitive in desktopSensitiveIdentifiers) {
        if (candidate == sensitive || candidate.contains(sensitive)) {
          return SecurityDecision(
            isBlocked: true,
            reason:
                'Desktop application "$candidate" is protected (Password Manager/2FA/Wallet/Elevation).',
          );
        }
      }
    }

    final title = windowTitle?.trim().toLowerCase() ?? '';
    if (title.isNotEmpty) {
      for (final custom in _customBlacklist) {
        if (custom.isNotEmpty && title.contains(custom)) {
          return SecurityDecision(
            isBlocked: true,
            reason:
                'Desktop window "$windowTitle" matches user-protected policy "$custom".',
          );
        }
      }
      for (final sensitive in desktopSensitiveIdentifiers) {
        if (title.contains(sensitive)) {
          return SecurityDecision(
            isBlocked: true,
            reason:
                'Desktop window "$windowTitle" contains sensitive content ($sensitive). CUA Driver inspection blocked.',
          );
        }
      }
    }

    return const SecurityDecision(isBlocked: false);
  }

  /// Evaluates a list of CUA Driver windows.
  /// - If [targetPid] or [targetWindowId] is provided, checks only the targeted window
  ///   (allowing safe background automation of non-sensitive windows even if another app is open!).
  /// - Otherwise (e.g. full-screen `get_desktop_state` capture), checks all visible non-minimized windows.
  SecurityDecision evaluateDesktopWindows(
    List<Map<String, dynamic>> windows, {
    int? targetPid,
    dynamic targetWindowId,
  }) {
    for (final win in windows) {
      final winPid = (win['pid'] as num?)?.toInt();
      final winId = win['window_id'];

      if (targetPid != null || targetWindowId != null) {
        final matchesPid = targetPid != null && winPid == targetPid;
        final matchesId = targetWindowId != null &&
            winId != null &&
            winId.toString() == targetWindowId.toString();
        if (!matchesPid && !matchesId) {
          continue;
        }
      } else {
        final isMinimized =
            win['minimized'] == true || win['is_minimized'] == true;
        final isVisible = win['visible'] != false;
        if (isMinimized || !isVisible) {
          continue;
        }
      }

      final decision = evaluateDesktopWindow(
        appName: (win['app_name'] ?? win['owner'])?.toString(),
        processName: (win['process_name'] ?? win['name'])?.toString(),
        windowTitle: win['title']?.toString(),
      );
      if (decision.isBlocked) {
        return decision;
      }
    }

    return const SecurityDecision(isBlocked: false);
  }
}

class SecurityDecision {
  final bool isBlocked;
  final String? reason;

  const SecurityDecision({
    required this.isBlocked,
    this.reason,
  });

  @override
  String toString() => isBlocked ? 'BLOCKED: $reason' : 'ALLOWED';
}
