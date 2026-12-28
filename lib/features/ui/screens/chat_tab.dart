import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../theme/zen_theme.dart';
import '../widgets/markdown_text.dart';

/// Representation of a single message in the chat thread.
class ChatMessage {
  final String id;
  final bool isUser;
  String text;
  String? thinking;
  String? modelUsed;
  bool isStreamingThinking;
  final DateTime timestamp;
  final Map<String, dynamic>? toolData;
  final bool isError;

  ChatMessage({
    required this.id,
    required this.isUser,
    required this.text,
    this.thinking,
    this.modelUsed,
    this.isStreamingThinking = false,
    required this.timestamp,
    this.toolData,
    this.isError = false,
  });
}

/// Dedicated, uncluttered text chat surface for Device Assistant, powered by
/// NVIDIA NIM cloud inference with real-time tool calling.
class ChatTab extends StatefulWidget {
  final List<ChatMessage> messages;
  final Future<void> Function(String text) onSendMessage;
  final bool isLiveConnected;
  final VoidCallback? onToggleLive;
  final VoidCallback? onClearChat;
  final Future<void> Function(String toolName, Map<String, dynamic> args)?
      onDispatchTool;

  /// Subtitle shown in the top bar when voice is idle (e.g. active
  /// provider name). Defaults to a provider-agnostic label.
  final String? statusSubtitle;

  /// Subtitle shown while live voice is connected.
  final String? liveStatusText;

  const ChatTab({
    super.key,
    required this.messages,
    required this.onSendMessage,
    this.isLiveConnected = false,
    this.onToggleLive,
    this.onClearChat,
    this.onDispatchTool,
    this.statusSubtitle,
    this.liveStatusText,
  });

  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab> {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final FocusNode _focusNode = FocusNode();
  bool _isSending = false;
  int _lastMessageCount = 0;
  int _unseenCount = 0;

  static const Set<String> _undoableTools = <String>{
    'remember',
    'set_clipboard',
    'set_volume',
    'save_workflow',
  };

  final List<String> _quickSuggestions = const <String>[
    'System status',
    'Battery status',
    'Storage info',
    'Take a screenshot',
    'List memories',
    'Scroll down',
    'Go home',
  ];

  @override
  void didUpdateWidget(covariant ChatTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.messages.length > oldWidget.messages.length) {
      _unseenCount += widget.messages.length - oldWidget.messages.length;
    }
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) return true;
    final pos = _scrollController.position;
    return pos.maxScrollExtent - pos.pixels < 120;
  }

  void _jumpToBottom() {
    _scrollToBottom();
    if (_unseenCount != 0 && mounted) {
      setState(() => _unseenCount = 0);
    }
  }

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _handleSend([String? presetText]) async {
    final text = (presetText ?? _textController.text).trim();
    if (text.isEmpty || _isSending) return;

    if (presetText == null) {
      _textController.clear();
    }

    setState(() => _isSending = true);
    try {
      await widget.onSendMessage(text);
      _jumpToBottom();
    } finally {
      if (mounted) {
        setState(() => _isSending = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);
    final isDark = ZenAdaptive.isDark(context);
    final liveAccent =
        isDark ? const Color(0xFF34D399) : const Color(0xFF059669);

    // Auto-scroll only when the thread actually grew and the user is
    // already near the bottom — never yank the viewport while they're
    // reading history.
    if (widget.messages.length != _lastMessageCount) {
      _lastMessageCount = widget.messages.length;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_isNearBottom) {
          _scrollToBottom();
          if (_unseenCount != 0 && mounted) {
            setState(() => _unseenCount = 0);
          }
        }
      });
    }

    return Column(
      children: [
        // Top status & utility bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(
              alpha: isDark ? 0.35 : 0.65,
            ),
            border: Border(
              bottom: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(
                isCupertino ? CupertinoIcons.sparkles : Icons.psychology,
                size: 20,
                color: widget.isLiveConnected ? cs.secondary : cs.primary,
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Cloud Agent',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                  Text(
                    widget.isLiveConnected
                        ? (widget.liveStatusText ?? 'Voice: listening…')
                        : (widget.statusSubtitle ?? 'Cloud agent ready'),
                    style: TextStyle(
                      fontSize: 10,
                      color: widget.isLiveConnected
                          ? liveAccent
                          : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const Spacer(),
              if (widget.messages.isNotEmpty && widget.onClearChat != null)
                IconButton(
                  icon: Icon(
                    isCupertino
                        ? CupertinoIcons.trash
                        : Icons.delete_sweep_outlined,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                  tooltip: 'Clear Chat History',
                  onPressed: widget.onClearChat,
                ),
              if (widget.onToggleLive != null)
                IconButton(
                  icon: Icon(
                    widget.isLiveConnected
                        ? (isCupertino ? CupertinoIcons.mic_fill : Icons.mic)
                        : (isCupertino ? CupertinoIcons.mic : Icons.mic_none),
                    size: 20,
                    color: widget.isLiveConnected
                        ? cs.secondary
                        : cs.onSurfaceVariant,
                  ),
                  tooltip: widget.isLiveConnected
                      ? 'Stop voice listening'
                      : 'Start voice listening',
                  onPressed: widget.onToggleLive,
                ),
            ],
          ),
        ),

        // Message Thread Area
        Expanded(
          child: widget.messages.isEmpty
              ? _buildEmptyState(context, theme)
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  itemCount: widget.messages.length,
                  itemBuilder: (ctx, idx) =>
                      _buildMessageBubble(context, widget.messages[idx], theme),
                ),
        ),

        // Quick Suggestion Chips (when idle or list empty)
        if (widget.messages.isEmpty)
          Container(
            height: 44,
            margin: const EdgeInsets.only(bottom: 6),
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              scrollDirection: Axis.horizontal,
              itemCount: _quickSuggestions.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (ctx, idx) {
                final suggestion = _quickSuggestions[idx];
                return ActionChip(
                  label: Text(
                    suggestion,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  backgroundColor: cs.surfaceContainerHighest.withValues(
                    alpha: isDark ? 0.5 : 0.85,
                  ),
                  side: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.5),
                  ),
                  onPressed: () => _handleSend(suggestion),
                );
              },
            ),
          ),

        // Jump-to-latest pill when new messages arrive while scrolled up.
        if (_unseenCount > 0)
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(right: 14, bottom: 4),
              child: ActionChip(
                avatar: Icon(
                  Icons.arrow_downward_rounded,
                  size: 16,
                  color: cs.primary,
                ),
                label: Text(
                  _unseenCount == 1
                      ? 'New message'
                      : '$_unseenCount new messages',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
                backgroundColor: cs.surfaceContainerHighest.withValues(
                  alpha: isDark ? 0.7 : 0.9,
                ),
                side: BorderSide(color: cs.primary.withValues(alpha: 0.4)),
                onPressed: _jumpToBottom,
              ),
            ),
          ),

        // Bottom Text Input Bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: theme.scaffoldBackgroundColor,
            border: Border(
              top: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
          ),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _textController,
                    focusNode: _focusNode,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: TextInputAction.send,
                    style: TextStyle(fontSize: 13.5, color: cs.onSurface),
                    onSubmitted: (_) => _handleSend(),
                    decoration: InputDecoration(
                      hintText: 'Ask or command Zen...',
                      hintStyle: TextStyle(
                        fontSize: 13,
                        color: cs.onSurfaceVariant,
                      ),
                      isDense: true,
                      filled: true,
                      fillColor: cs.surfaceContainerLow,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: BorderSide(
                          color: cs.outlineVariant.withValues(alpha: 0.6),
                        ),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: BorderSide(
                          color: cs.outlineVariant.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _isSending
                    ? Padding(
                        padding: const EdgeInsets.all(10),
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: isCupertino
                              ? const CupertinoActivityIndicator(radius: 9)
                              : const CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : IconButton(
                        icon: Icon(
                          Icons.send_rounded,
                          size: 20,
                          color: cs.primary,
                        ),
                        tooltip: 'Send message',
                        onPressed: () => _handleSend(),
                      ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyState(BuildContext context, ThemeData theme) {
    final cs = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: cs.primaryContainer.withValues(alpha: 0.55),
                border: Border.all(
                  color: cs.primary.withValues(alpha: 0.3),
                ),
              ),
              child: Icon(
                isCupertino ? CupertinoIcons.sparkles : Icons.psychology,
                size: 48,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Cloud Inference Agent',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 16,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Type a command, ask factual queries, or tap the microphone to '
              'use continuous on-device speech recognition.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageBubble(
    BuildContext context,
    ChatMessage msg,
    ThemeData theme,
  ) {
    final cs = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);

    if (msg.toolData != null) {
      final tool = (msg.toolData!['tool'] ?? 'device_tool').toString();
      final isBlocked = msg.toolData!['status'] == 'blocked';
      final result = (msg.toolData!['result'] as Map<dynamic, dynamic>?)
              ?.cast<String, dynamic>() ??
          <String, dynamic>{};
      final canUndo = _undoableTools.contains(tool) &&
          !isBlocked &&
          widget.onDispatchTool != null;

      return Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isBlocked
              ? cs.errorContainer.withValues(alpha: isDark ? 0.35 : 0.65)
              : cs.secondaryContainer.withValues(alpha: isDark ? 0.28 : 0.55),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isBlocked
                ? cs.error.withValues(alpha: 0.38)
                : cs.secondary.withValues(alpha: 0.35),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  isBlocked ? Icons.block : Icons.build_circle_outlined,
                  size: 16,
                  color: isBlocked ? cs.error : cs.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Device Tool: $tool',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: isBlocked ? cs.error : cs.primary,
                    ),
                  ),
                ),
                if (canUndo)
                  TextButton(
                    onPressed: () => widget.onDispatchTool!(
                      'undo_last',
                      <String, dynamic>{},
                    ),
                    child: Text(
                      'Undo',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: cs.tertiary,
                      ),
                    ),
                  ),
              ],
            ),
            if (msg.toolData!['args'] != null &&
                (msg.toolData!['args'] as Map).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2, bottom: 4),
                child: Text(
                  'Args: ${msg.toolData!['args']}',
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 4),
            _buildToolResultContent(context, result, theme),
          ],
        ),
      );
    }

    final isUser = msg.isUser;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.82,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: isUser
              ? cs.primary
              : cs.surfaceContainerHighest.withValues(
                  alpha: isDark ? 0.72 : 0.92,
                ),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(16),
            topRight: const Radius.circular(16),
            bottomLeft: Radius.circular(isUser ? 16 : 4),
            bottomRight: Radius.circular(isUser ? 4 : 16),
          ),
          border: Border.all(
            color: isUser
                ? cs.primary.withValues(alpha: 0.4)
                : cs.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Column(
          crossAxisAlignment:
              isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            if (!isUser && (msg.thinking?.trim().isNotEmpty ?? false)) ...[
              AgentThoughtCollapsible(
                thinking: msg.thinking!,
                modelUsed: msg.modelUsed,
                isStreaming: msg.isStreamingThinking,
              ),
              if (msg.text.isNotEmpty) const SizedBox(height: 8),
            ],
            if (msg.text.isNotEmpty || isUser)
              isUser
                  ? SelectableText(
                      msg.text,
                      style: TextStyle(
                        fontSize: 13.5,
                        color: cs.onPrimary,
                      ),
                    )
                  : MarkdownText(
                      data: msg.text,
                      style: TextStyle(
                        fontSize: 13.5,
                        color: cs.onSurface,
                      ),
                    ),
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _formatTime(msg.timestamp),
                  style: TextStyle(
                    fontSize: 10,
                    color: isUser
                        ? cs.onPrimary.withValues(alpha: 0.75)
                        : cs.onSurfaceVariant,
                  ),
                ),
                if (!isUser) ...[
                  const SizedBox(width: 6),
                  GestureDetector(
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: msg.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Copied to clipboard'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                    child: Icon(
                      Icons.copy,
                      size: 12,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToolResultContent(
    BuildContext context,
    Map<String, dynamic> result,
    ThemeData theme,
  ) {
    final cs = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final okColor = isDark ? const Color(0xFF34D399) : const Color(0xFF047857);
    final warnColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309);

    if (result.isEmpty) {
      return Text(
        'Action executed successfully.',
        style: TextStyle(fontSize: 11, color: okColor),
      );
    }
    if (result.containsKey('error')) {
      return Text(
        'Error: ${result['error']}',
        style: TextStyle(fontSize: 11, color: cs.error),
      );
    }
    if (result.containsKey('blocked') || result['status'] == 'blocked') {
      final reason = result['security_alert'] ??
          result['reason'] ??
          'Sensitive application active';
      return Text(
        'Blocked by Security Shield: $reason',
        style: TextStyle(fontSize: 11, color: warnColor),
      );
    }
    if (result.containsKey('os')) {
      return Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          _buildInfoChip(
            cs,
            Icons.desktop_windows,
            '${result['os']} ${result['os_version'] ?? ''}'.trim(),
          ),
          _buildInfoChip(cs, Icons.memory, '${result['cores'] ?? 1} cores'),
          _buildInfoChip(cs, Icons.devices, '${result['device'] ?? 'Device'}'),
        ],
      );
    }
    if ((result.containsKey('percentage') || result.containsKey('level')) &&
        result.containsKey('is_charging')) {
      final level = result['percentage'] ?? result['level'];
      final charging =
          result['is_charging'] == true ? 'Charging' : 'On battery';
      return Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          _buildInfoChip(cs, Icons.battery_charging_full, '$level%'),
          _buildInfoChip(cs, Icons.power, charging),
        ],
      );
    }
    if ((result.containsKey('storage_available_gb') &&
            result.containsKey('storage_total_gb')) ||
        (result.containsKey('free_gb') && result.containsKey('total_gb'))) {
      final avail = result['storage_available_gb'] ?? result['free_gb'];
      final total = result['storage_total_gb'] ?? result['total_gb'];
      final used = result['storage_used_percent'] ?? result['used_percent'];
      return Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          _buildInfoChip(
            cs,
            Icons.storage_rounded,
            '$avail GB free / $total GB',
          ),
          if (used != null)
            _buildInfoChip(cs, Icons.pie_chart_outline, '$used% used'),
        ],
      );
    }
    if (result.containsKey('level_percent') ||
        result.containsKey('volume_percent')) {
      final pct = result['level_percent'] ?? result['volume_percent'];
      final stream = result['stream'] ?? 'media';
      return _buildInfoChip(cs, Icons.volume_up_rounded, '$stream: $pct%');
    }
    if (result.containsKey('memories')) {
      final list = result['memories'] as List<dynamic>? ?? <dynamic>[];
      if (list.isEmpty) {
        return Text(
          'No memories stored in database.',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: list.take(5).map((m) {
          final map = m is Map ? m : {'key': 'key', 'value': m.toString()};
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            child: Text(
              '• ${map['key']}: ${map['value']}',
              style: TextStyle(fontSize: 11, color: cs.primary),
            ),
          );
        }).toList(),
      );
    }
    if (result.containsKey('answer')) {
      return Text(
        '${result['answer']}',
        style: TextStyle(fontSize: 11, color: cs.onSurface),
      );
    }
    if (result.containsKey('steps')) {
      final steps = result['steps'] as List<dynamic>? ?? <dynamic>[];
      return Text(
        'Plan generated with ${steps.length} steps for: '
        '"${result['goal'] ?? ''}"',
        style: TextStyle(fontSize: 11, color: okColor),
      );
    }
    if (result.containsKey('format') && result['format'] == 'image/jpeg') {
      return Text(
        'Screenshot captured (${result['size_bytes'] ?? 0} bytes)',
        style: TextStyle(fontSize: 11, color: okColor),
      );
    }
    if (result.containsKey('status')) {
      return Text(
        'Status: ${result['status']}',
        style: TextStyle(fontSize: 11, color: okColor),
      );
    }
    return Text(
      result.toString(),
      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
    );
  }

  Widget _buildInfoChip(ColorScheme cs, IconData icon, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: cs.primary.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: cs.primary),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: cs.onPrimaryContainer,
            ),
          ),
        ],
      ),
    );
  }

  String _formatTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// Adaptive Material 3 / Cupertino collapsible Chain-of-Thought trace card
/// rendered inside streaming assistant bubbles in `HomeScreen` and `ChatTab`.
class AgentThoughtCollapsible extends StatefulWidget {
  final String thinking;
  final String? modelUsed;
  final bool isStreaming;

  const AgentThoughtCollapsible({
    super.key,
    required this.thinking,
    this.modelUsed,
    this.isStreaming = false,
  });

  @override
  State<AgentThoughtCollapsible> createState() =>
      _AgentThoughtCollapsibleState();
}

class _AgentThoughtCollapsibleState extends State<AgentThoughtCollapsible> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);
    final isDark = ZenAdaptive.isDark(context);
    final showExpanded = _expanded || widget.isStreaming;
    final modelBadge = widget.modelUsed != null && widget.modelUsed!.isNotEmpty
        ? ' · ${widget.modelUsed}'
        : '';
    final headerText = widget.isStreaming
        ? 'Thinking$modelBadge…'
        : 'Thought process$modelBadge';

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: isDark ? 0.22 : 0.42),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.primary.withValues(alpha: isDark ? 0.32 : 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isCupertino
                        ? CupertinoIcons.sparkles
                        : Icons.psychology_alt_outlined,
                    size: 14,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      headerText,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    showExpanded
                        ? (isCupertino
                            ? CupertinoIcons.chevron_up
                            : Icons.expand_less_rounded)
                        : (isCupertino
                            ? CupertinoIcons.chevron_down
                            : Icons.expand_more_rounded),
                    size: 15,
                    color: cs.primary,
                  ),
                ],
              ),
            ),
          ),
          if (showExpanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
              child: SelectableText(
                widget.thinking.trim(),
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.38,
                  fontStyle: FontStyle.italic,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
