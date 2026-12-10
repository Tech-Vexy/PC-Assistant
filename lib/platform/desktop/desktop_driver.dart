// ignore_for_file: deprecated_member_use, deprecated_member_use_from_same_package
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:tray_manager/legacy.dart';
import 'package:window_manager/window_manager.dart';
import 'cua_driver_client.dart';
import 'desktop_automation_service.dart';
import 'desktop_shell_integration.dart';

// Re-export types for convenience
export 'cua_driver_client.dart' show CuaDriverClient, CuaToolResult;
export 'desktop_automation_service.dart' show MouseButton;

/// Desktop platform integration managing system tray, global hotkeys,
/// background window behavior, and **CUA Driver** (`cua-driver`) automation
/// across Windows and Linux.
class DesktopDriver with TrayListener, WindowListener {
  final VoidCallback onToggleVoice;
  final void Function(String message)? onMessage;

  HotKey? _summonHotKey;
  bool _isInitialized = false;
  bool _trayAvailable = false;
  DesktopAutomationService? _automationService;
  final DesktopShellIntegration _shellIntegration;

  DesktopDriver({
    required this.onToggleVoice,
    this.onMessage,
    DesktopAutomationService? automationService,
    DesktopShellIntegration? shellIntegration,
  })  : _automationService = automationService,
        _shellIntegration = shellIntegration ?? DesktopShellIntegration();

  /// Creates a headless `DesktopDriver` wired to a specific [DesktopAutomationService]
  /// without initializing native Flutter tray/window plugins (for unit testing or CLI runners).
  DesktopDriver.headless({
    required DesktopAutomationService automationService,
    VoidCallback? onToggleVoice,
    this.onMessage,
    DesktopShellIntegration? shellIntegration,
  })  : _automationService = automationService,
        _shellIntegration = shellIntegration ?? DesktopShellIntegration(),
        onToggleVoice = onToggleVoice ?? (() {});

  /// Initializes system tray, hotkeys, window listeners, and CUA Driver sidecar.
  Future<void> initialize() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return;
    }
    if (_isInitialized) {
      return;
    }

    // Initialize CUA Driver-backed desktop automation service
    _automationService ??= DesktopAutomationService.instance;
    await _automationService!.initialize();

    windowManager.addListener(this);
    trayManager.addListener(this);

    // Initialize global hotkey (Control + Alt + Space)
    await hotKeyManager.unregisterAll();
    _summonHotKey = HotKey(
      key: PhysicalKeyboardKey.space,
      modifiers: [HotKeyModifier.control, HotKeyModifier.alt],
      scope: HotKeyScope.system,
    );

    await hotKeyManager.register(
      _summonHotKey!,
      keyDownHandler: (hotKey) async {
        await _toggleWindowVisibility();
        onToggleVoice();
      },
    );

    // Keep the process alive on close only when a tray icon is available.
    _trayAvailable = await _initSystemTray();
    if (_trayAvailable) {
      try {
        await windowManager.setPreventClose(true);
      } catch (_) {
        _trayAvailable = false;
      }
    }
    _isInitialized = true;
  }

  Future<bool> _initSystemTray() async {
    try {
      final iconPath = DesktopShellIntegration.bundledIconPath;
      if (iconPath == null) return false;
      await trayManager.setIcon(iconPath);
      await trayManager.setToolTip('Zen Assistant');

      final menu = Menu(
        items: [
          MenuItem(
            key: 'show_window',
            label: 'Show Assistant',
          ),
          MenuItem(
            key: 'toggle_voice',
            label: 'Toggle Voice Assistant',
          ),
          if (Platform.isWindows || Platform.isLinux)
            MenuItem(
              key: 'pin_to_taskbar',
              label:
                  Platform.isWindows ? 'Pin to taskbar' : 'Add to app launcher',
            ),
          MenuItem.separator(),
          MenuItem(
            key: 'exit_app',
            label: 'Exit',
          ),
        ],
      );
      await trayManager.setContextMenu(menu);
      return true;
    } catch (_) {
      // Tray setup fallback
      return false;
    }
  }

  Future<void> _toggleWindowVisibility() async {
    final isVisible = await windowManager.isVisible();
    if (isVisible) {
      final isFocused = await windowManager.isFocused();
      if (isFocused) {
        await windowManager.hide();
      } else {
        await windowManager.focus();
      }
    } else {
      await windowManager.show();
      await windowManager.focus();
    }
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    switch (menuItem.key) {
      case 'show_window':
        await windowManager.show();
        await windowManager.focus();
        break;
      case 'toggle_voice':
        onToggleVoice();
        break;
      case 'pin_to_taskbar':
        await windowManager.show();
        await windowManager.focus();
        onMessage?.call(await _shellIntegration.pinToTaskbar());
        break;
      case 'exit_app':
        await dispose();
        exit(0);
    }
  }

  @override
  void onTrayIconMouseDown() async {
    await _toggleWindowVisibility();
  }

  @override
  void onTrayIconRightMouseDown() async {
    if (!Platform.isLinux) await trayManager.popUpContextMenu();
  }

  @override
  void onWindowClose() async {
    if (_trayAvailable) {
      // Minimize to tray instead of quitting.
      await windowManager.hide();
    }
  }

  Future<void> dispose() async {
    await _automationService?.dispose();
    if (!_isInitialized) {
      return;
    }
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    await hotKeyManager.unregisterAll();
    await trayManager.destroy();
    _isInitialized = false;
  }

  // ── CUA DRIVER & DESKTOP OPERATION METHODS ─────────────────────────────────

  /// Returns the underlying [DesktopAutomationService] instance.
  DesktopAutomationService? get automationService => _automationService;

  /// Whether `cua-driver mcp` is actively connected.
  bool get isCuaConnected => _automationService?.isCuaConnected ?? false;

  /// Direct access to [CuaDriverClient] for raw MCP tool invocations (`cua_act`, etc.).
  CuaDriverClient? get cuaClient => _automationService?.cuaClient;

  /// Lists all desktop windows with PID, window ID, title, app name, and bounds.
  Future<List<Map<String, dynamic>>> listWindows() async {
    if (_automationService == null) {
      return [];
    }
    return _automationService!.listWindows();
  }

  /// Captures a window's accessibility tree (`element_token` handles) and optional screenshot.
  Future<CuaToolResult> getWindowState({
    required int pid,
    dynamic windowId,
    bool includeScreenshot = true,
  }) async {
    if (_automationService == null) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage: 'Desktop automation service is not initialized',
      );
    }
    return _automationService!.getWindowState(
      pid: pid,
      windowId: windowId,
      includeScreenshot: includeScreenshot,
    );
  }

  /// Inspects the Windows UIA / Linux AT-SPI accessibility tree across a window or desktop.
  Future<List<Map<String, dynamic>>> inspectAccessibilityTree({
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return [];
    }
    return _automationService!.inspectAccessibilityTree(
      pid: pid,
      windowId: windowId,
    );
  }

  /// Clicks a UI element in the background via `element_token` or visible label text.
  Future<CuaToolResult> clickElement({
    String? elementToken,
    String? text,
    String? role,
    int? pid,
    dynamic windowId,
    String button = 'left',
    String? modifier,
  }) async {
    if (_automationService == null) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage: 'Desktop automation service is not initialized',
      );
    }
    return _automationService!.clickElement(
      elementToken: elementToken,
      text: text,
      role: role,
      pid: pid,
      windowId: windowId,
      button: button,
      modifier: modifier,
    );
  }

  /// Mutates an element's value directly via OS accessibility hooks (`set_value`).
  Future<bool> setElementValue(
    String elementToken,
    dynamic value, {
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.setElementValue(
      elementToken,
      value,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Move synthetic cursor to screen/window coordinates `(x, y)`.
  Future<bool> moveMouse(
    double x,
    double y, {
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.moveMouse(
      x,
      y,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Get current synthetic cursor position.
  Future<Map<String, int>?> getMousePosition() async {
    if (_automationService == null) {
      return null;
    }
    return _automationService!.getMousePosition();
  }

  /// Click mouse button via `elementToken` or `(x, y)` coordinates.
  Future<bool> clickMouse({
    MouseButton button = MouseButton.left,
    String? elementToken,
    double? x,
    double? y,
    String? modifier,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.clickMouse(
      button: button,
      elementToken: elementToken,
      x: x,
      y: y,
      modifier: modifier,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Double click mouse button via `elementToken` or `(x, y)` coordinates.
  Future<bool> doubleClick({
    MouseButton button = MouseButton.left,
    String? elementToken,
    double? x,
    double? y,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.doubleClick(
      button: button,
      elementToken: elementToken,
      x: x,
      y: y,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Press and hold mouse button.
  Future<bool> pressMouse({MouseButton button = MouseButton.left}) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.pressMouse(button: button);
  }

  /// Release mouse button.
  Future<bool> releaseMouse({MouseButton button = MouseButton.left}) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.releaseMouse(button: button);
  }

  /// Scroll mouse wheel over an `elementToken` or coordinates.
  Future<bool> scrollMouse({
    required int deltaX,
    required int deltaY,
    String? elementToken,
    double? x,
    double? y,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.scrollMouse(
      deltaX: deltaX,
      deltaY: deltaY,
      elementToken: elementToken,
      x: x,
      y: y,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Drag mouse from start to end coordinates.
  Future<bool> dragMouse({
    required double startX,
    required double startY,
    required double endX,
    required double endY,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.dragMouse(
      startX: startX,
      startY: startY,
      endX: endX,
      endY: endY,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Type a string of text into `elementToken` or active field.
  Future<bool> typeText(
    String text, {
    String? elementToken,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.typeText(
      text,
      elementToken: elementToken,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Press a single key.
  Future<bool> pressKey(
    String key, {
    String? modifier,
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.pressKey(
      key,
      modifier: modifier,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Press key combination (e.g., "ctrl+c", "alt+tab").
  Future<bool> hotkey(
    String keys, {
    int? pid,
    dynamic windowId,
  }) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.hotkey(
      keys,
      pid: pid,
      windowId: windowId,
    );
  }

  /// Press and hold a key.
  Future<bool> pressKeyDown(String key) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.pressKeyDown(key);
  }

  /// Release a held key.
  Future<bool> releaseKey(String key) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.releaseKey(key);
  }

  /// Get screen size.
  Future<Map<String, int>?> getScreenSize() async {
    if (_automationService == null) {
      return null;
    }
    return _automationService!.getScreenSize();
  }

  /// Capture screenshot (full display or targeted window via `pid`).
  Future<Uint8List?> captureScreen({int? pid, dynamic windowId}) async {
    if (_automationService == null) {
      return null;
    }
    return _automationService!.captureScreen(pid: pid, windowId: windowId);
  }

  /// Launch an application by path or command.
  Future<bool> launchApp(String pathOrCommand) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.launchApp(pathOrCommand);
  }

  /// Get list of running applications.
  Future<List<Map<String, String>>> getRunningApps() async {
    if (_automationService == null) {
      return [];
    }
    return _automationService!.getRunningApps();
  }

  /// Close application by name or PID.
  Future<bool> closeApp(String identifier) async {
    if (_automationService == null) {
      return false;
    }
    return _automationService!.closeApp(identifier);
  }
}
