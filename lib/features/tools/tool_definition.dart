/// Unified tool definitions for cloud function calling
class ToolDefinitions {
  static List<Map<String, dynamic>> getAllDeclarations(
      {required bool isAndroid}) {
    return [
      {
        'name': 'system_status',
        'description':
            'Retrieves device system metrics (battery, memory, platform, active app)',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'remember',
        'description':
            'Saves a persistent user preference, fact, or location to encrypted memory',
        'parameters': {
          'type': 'object',
          'properties': {
            'key': {
              'type': 'string',
              'description':
                  'Short identifier (e.g. coffee_preference, home_address)',
            },
            'value': {
              'type': 'string',
              'description': 'Detailed value or description to remember',
            },
            'category': {
              'type': 'string',
              'description':
                  'Category: preference, location, workflow, or general',
            },
          },
          'required': ['key', 'value'],
        },
      },
      {
        'name': 'recall',
        'description':
            'Recalls a saved fact or preference from encrypted memory by key',
        'parameters': {
          'type': 'object',
          'properties': {
            'key': {
              'type': 'string',
              'description': 'Identifier to look up',
            },
          },
          'required': ['key'],
        },
      },
      {
        'name': 'list_memories',
        'description':
            'Lists saved user preferences, locations, and facts from encrypted memory',
        'parameters': {
          'type': 'object',
          'properties': {
            'category': {
              'type': 'string',
              'description':
                  'Optional filter category: preference, location, workflow, general',
            },
          },
        },
      },
      {
        'name': 'forget',
        'description':
            'Removes a saved preference, fact, or location from encrypted memory by key',
        'parameters': {
          'type': 'object',
          'properties': {
            'key': {
              'type': 'string',
              'description': 'Identifier of the memory to forget',
            },
          },
          'required': ['key'],
        },
      },
      {
        'name': 'save_memory',
        'description':
            'Saves a durable fact about the user into long-term memory with semantic indexing. '
                'Automatically deduplicates and supersedes stale memories. '
                'Use this for facts that should persist across sessions (name, preferences, projects, goals).',
        'parameters': {
          'type': 'object',
          'properties': {
            'content': {
              'type': 'string',
              'description':
                  'Third-person statement about the user (e.g. "User prefers dark mode", '
                      '"User is building a Flutter assistant app")',
            },
            'category': {
              'type': 'string',
              'description':
                  'Category: identity, preference, project, location, goal, or general',
            },
            'importance': {
              'type': 'number',
              'description': 'Importance score 0.0–1.0 (default 0.5)',
            },
            'source': {
              'type': 'string',
              'description':
                  'Provenance channel: user | agent | auto | import '
                      '(default agent)',
            },
            'origin': {
              'type': 'string',
              'description':
                  'Optional provenance detail, e.g. the conversation or '
                      'session the fact came from',
            },
          },
          'required': ['content'],
        },
      },
      {
        'name': 'search_memories',
        'description':
            'Searches long-term memory using hybrid semantic + keyword search. '
                'Returns the most relevant memories for the query. '
                'Use this instead of recall when you need to find memories by meaning, not exact key.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': 'Natural language query to search memories for',
            },
          },
          'required': ['query'],
        },
      },
      {
        'name': 'forget_topic',
        'description':
            'Erases all memories related to a topic from long-term memory. '
                'Use when the user says "forget about X" or "delete X from your memory".',
        'parameters': {
          'type': 'object',
          'properties': {
            'topic': {
              'type': 'string',
              'description':
                  'Topic or subject to erase (e.g. "my gym routine", "the Kyoto trip")',
            },
          },
          'required': ['topic'],
        },
      },
      {
        'name': 'memory_summary',
        'description':
            'Returns a summary of all long-term memories — what the assistant knows about this user. '
                'Use when the user asks "what do you know about me?" or "what do you remember?".',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'generate_skill',
        'description':
            'Generates a new reusable workflow skill from a natural language description of a task. '
                'The skill is saved as a workflow that can be run or scheduled. '
                'Use when the user describes a repeatable task they want automated.',
        'parameters': {
          'type': 'object',
          'properties': {
            'description': {
              'type': 'string',
              'description':
                  'Natural language description of the task (e.g. "Every morning check the weather and open my calendar")',
            },
            'platform': {
              'type': 'string',
              'description': 'Target platform: "android" or "desktop"',
            },
          },
          'required': ['description'],
        },
      },
      {
        'name': 'learn_skill',
        'description':
            'Synthesizes a reusable workflow skill by observing a sequence of tool calls from recent history. '
                'Use to turn a just-completed sequence of actions into a named, reusable automation.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Name for the skill to learn (snake_case)',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'undo_last',
        'description':
            'Reverses the last automated modification made by the assistant',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'plan_task',
        'description':
            'Decomposes a complex multi-step user task into an executable plan using the cloud reasoning model',
        'parameters': {
          'type': 'object',
          'properties': {
            'goal': {
              'type': 'string',
              'description': 'The high-level user goal to plan',
            },
          },
          'required': ['goal'],
        },
      },
      {
        'name': 'execute_plan',
        'description':
            'Executes an existing plan decomposed by plan_task or a plan ID. '
                'On step failure the planner may replan the remaining steps '
                '(self-critique) up to max_replans times before halting.',
        'parameters': {
          'type': 'object',
          'properties': {
            'plan_id': {
              'type': 'string',
              'description': 'ID of the plan to execute',
            },
            'max_replans': {
              'type': 'integer',
              'description':
                  'Max planner replan attempts after a step failure (default 2, max 5; 0 disables)',
            },
          },
          'required': ['plan_id'],
        },
      },
      {
        'name': 'list_plans',
        'description':
            'Lists all current and recent task plans with their execution status',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'save_workflow',
        'description':
            'Saves a recurring multi-step procedure/workflow by name',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Unique workflow identifier',
            },
            'description': {
              'type': 'string',
              'description': 'What this workflow accomplishes',
            },
            'steps': {
              'type': 'array',
              'description':
                  'List of steps to execute, each with tool and args',
              'items': {
                'type': 'object',
                'properties': {
                  'tool': {
                    'type': 'string',
                    'description': 'Name of the tool to execute',
                  },
                  'args': {
                    'type': 'object',
                    'properties': {},
                    'description': 'Arguments for the tool',
                  },
                },
                'required': ['tool'],
              },
            },
          },
          'required': ['name', 'steps'],
        },
      },
      {
        'name': 'save_workflow_skill',
        'description':
            'Saves a Hermes-format procedural workflow skill (YAML frontmatter + markdown execution guide + parameters). '
                'Features automatic static security scanning and append-only version ledger tracking for rollback.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description':
                  'Snake-case unique skill name (e.g. morning_briefing, pr_review_flow)',
            },
            'description': {
              'type': 'string',
              'description':
                  'One-line summary shown in progressive disclosure lists',
            },
            'markdown_content': {
              'type': 'string',
              'description':
                  'Complete markdown execution instructions, rules, and constraints',
            },
            'version': {
              'type': 'string',
              'description': 'Semantic version (default 1.0.0)',
            },
            'parameters': {
              'type': 'object',
              'description':
                  'Template parameter declarations with descriptions and defaults',
            },
            'steps': {
              'type': 'array',
              'description': 'Structured executable tool steps for automation',
              'items': {'type': 'object'},
            },
            'tags': {
              'type': 'array',
              'items': {'type': 'string'},
              'description':
                  'Tags for organization (e.g. ["routine", "productivity"])',
            },
            'change_summary': {
              'type': 'string',
              'description': 'Audit note explaining this version',
            },
          },
          'required': ['name', 'description', 'markdown_content'],
        },
      },
      {
        'name': 'patch_workflow_skill',
        'description':
            'Applies a surgical patch (search-and-replace) to an existing workflow skill without full rewrite. '
                'Increments the patch version and logs the change to the audit ledger.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Name of the workflow skill to patch',
            },
            'search_target': {
              'type': 'string',
              'description': 'Exact block of text in the workflow to replace',
            },
            'replacement': {
              'type': 'string',
              'description': 'Replacement content to substitute',
            },
            'change_summary': {
              'type': 'string',
              'description': 'Audit note describing what was changed',
            },
          },
          'required': ['name', 'search_target', 'replacement'],
        },
      },
      {
        'name': 'view_workflow_skill',
        'description':
            'Progressive Disclosure Level 2: Fetches full markdown instructions, rules, and parameter definitions for a specific workflow skill.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Name of the workflow skill to view',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'list_workflow_skills',
        'description':
            'Progressive Disclosure Level 1: Lists lightweight summaries of all saved workflow skills (name, description, version, tags) to minimize token consumption.',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'rollback_workflow_skill',
        'description':
            'Rolls back a workflow skill to a previous historical version from the version ledger.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Name of the workflow skill to roll back',
            },
            'version_id': {
              'type': 'integer',
              'description': 'Target ledger version ID',
            },
          },
          'required': ['name', 'version_id'],
        },
      },
      {
        'name': 'run_workflow',
        'description': 'Runs a saved automated workflow by name',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Workflow name to execute',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'list_workflows',
        'description': 'Lists all saved procedural workflows',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'delete_workflow',
        'description': 'Deletes a saved workflow by name',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Workflow name to delete',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'schedule_workflow',
        'description':
            'Schedules a saved workflow to run periodically on a recurring interval',
        'parameters': {
          'type': 'object',
          'properties': {
            'workflow_name': {
              'type': 'string',
              'description': 'Name of the workflow to schedule',
            },
            'interval_seconds': {
              'type': 'number',
              'description':
                  'Execution interval in seconds (minimum 10 seconds)',
            },
          },
          'required': ['workflow_name', 'interval_seconds'],
        },
      },
      {
        'name': 'list_scheduled_workflows',
        'description':
            'Lists all scheduled and recurring workflows with their next execution times',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'cancel_scheduled_workflow',
        'description':
            'Cancels a recurring scheduled workflow by its schedule ID',
        'parameters': {
          'type': 'object',
          'properties': {
            'schedule_id': {
              'type': 'string',
              'description': 'Unique identifier of the schedule to cancel',
            },
          },
          'required': ['schedule_id'],
        },
      },
      {
        'name': 'open_application',
        'description':
            'Launches an installed application. Use package_name (e.g. com.chrome.dev) when known for exact targeting — '
                'especially important when multiple variants exist (e.g. Chrome Stable vs Chrome Dev vs Chrome Beta). '
                'Use list_installed_apps first to find the exact package_name if you are unsure which variant the user wants.',
        'parameters': {
          'type': 'object',
          'properties': {
            'app_name': {
              'type': 'string',
              'description':
                  'Human-readable app name (e.g. "Google Chrome Dev", "Chrome Beta"). Used when package_name is unknown.',
            },
            'package_name': {
              'type': 'string',
              'description':
                  'Exact Android package name (e.g. com.chrome.dev). Preferred over app_name for precise targeting.',
            },
          },
        },
      },
      if (isAndroid) ...[
        {
          'name': 'list_installed_apps',
          'description':
              'Lists all installed launcher apps on the device with their human-readable name and exact package name. '
                  'Call this before open_application when you need to distinguish between similar app variants '
                  '(e.g. Chrome Stable vs Chrome Dev vs Chrome Beta, or multiple browser installs).',
          'parameters': {
            'type': 'object',
            'properties': {
              'filter': {
                'type': 'string',
                'description':
                    'Optional keyword to filter results (e.g. "chrome" returns only apps with "chrome" in name or package)',
              },
            },
          },
        },
      ],
      {
        'name': 'inspect_screen',
        'description':
            'Captures visual screen state or UI hierarchy to answer user queries',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description':
                  'What information the user wants to identify from the screen',
            },
          },
        },
      },
      {
        'name': 'reason_and_act',
        'description':
            'Delegates complex multi-step reasoning or GUI Computer Use tasks to a scoped cloud sub-agent while keeping the conversation active',
        'parameters': {
          'type': 'object',
          'properties': {
            'goal': {
              'type': 'string',
              'description':
                  'Detailed reasoning problem or Computer Use goal to execute',
            },
            'prefer_fast_flash': {
              'type': 'boolean',
              'description':
                  'Use the fast cloud tier for low-latency reasoning instead of the deep agentic model',
            },
          },
          'required': ['goal'],
        },
      },
      {
        'name': 'get_clipboard',
        'description':
            'Reads plain text from the device clipboard (protected by Privacy Shield when sensitive apps are open)',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'set_clipboard',
        'description':
            'Copies text to the system clipboard (undoable via undo_last)',
        'parameters': {
          'type': 'object',
          'properties': {
            'text': {
              'type': 'string',
              'description': 'Text content to copy to the clipboard',
            },
          },
          'required': ['text'],
        },
      },
      {
        'name': 'get_battery_status',
        'description':
            'Retrieves battery percentage, charging state, power source, temperature, and power-saver status',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'get_storage_info',
        'description':
            'Retrieves internal disk storage capacity, available free space, and RAM usage',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'get_volume',
        'description':
            'Gets the current audio volume percentage and mute/ringer state',
        'parameters': {
          'type': 'object',
          'properties': {
            'stream': {
              'type': 'string',
              'description':
                  'Audio stream: "media" (default), "ring", "alarm", "notification", or "call"',
            },
          },
        },
      },
      {
        'name': 'set_volume',
        'description':
            'Sets audio volume to a percentage (0-100) or adjusts it ("up", "down", "mute", "unmute")',
        'parameters': {
          'type': 'object',
          'properties': {
            'level': {
              'type': 'integer',
              'description': 'Target volume percentage from 0 to 100',
            },
            'action': {
              'type': 'string',
              'description':
                  'Relative volume action: "up", "down", "mute", or "unmute"',
            },
            'stream': {
              'type': 'string',
              'description':
                  'Audio stream: "media" (default), "ring", "alarm", "notification", or "call"',
            },
          },
        },
      },
      {
        'name': 'control_media',
        'description':
            'Controls active music or video playback across the OS without switching apps',
        'parameters': {
          'type': 'object',
          'properties': {
            'command': {
              'type': 'string',
              'description':
                  'Playback command: "play", "pause", "play_pause", "toggle", '
                      '"next", "previous", "stop", or "info" (returns the '
                      'now-playing title, artist, and playback state via the '
                      'active media session)',
            },
          },
          'required': ['command'],
        },
      },
      {
        'name': 'set_brightness',
        'description':
            'Adjusts display screen brightness (1-100) or toggles automatic adaptive brightness',
        'parameters': {
          'type': 'object',
          'properties': {
            'level': {
              'type': 'integer',
              'description': 'Target display brightness percentage (1-100)',
            },
            'auto': {
              'type': 'boolean',
              'description':
                  'Enable or disable automatic adaptive screen brightness',
            },
          },
        },
      },
      {
        'name': 'open_url',
        'description':
            'Opens a web URL, deep link, mailto:, or geo: URI in the default browser or handler app',
        'parameters': {
          'type': 'object',
          'properties': {
            'url': {
              'type': 'string',
              'description':
                  'URL or URI to open (e.g. "https://flutter.dev", "mailto:team@example.com")',
            },
          },
          'required': ['url'],
        },
      },
      {
        'name': 'open_system_settings',
        'description':
            'Opens a specific system settings panel (Wi-Fi, Bluetooth, Sound, Display, Battery, Storage, DND, etc.)',
        'parameters': {
          'type': 'object',
          'properties': {
            'panel': {
              'type': 'string',
              'description':
                  'Settings panel: "wifi", "internet", "bluetooth", "airplane", "location", "sound", "display", "battery", "storage", "security", "dnd", "apps", or "accessibility"',
            },
          },
        },
      },
      {
        'name': 'get_network_info',
        'description':
            'Retrieves current network connectivity, carrier or interface addresses, and hostname',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'lock_device',
        'description':
            'Immediately locks the phone or desktop workstation screen',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'get_device_admin_status',
        'description':
            'Queries Device Admin privilege status, OS screen lock security, '
                'biometric readiness, storage encryption, and intrusion-freeze '
                'posture',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'unlock_device',
        'description':
            'Wakes the screen and triggers secure OS Keyguard unlock '
                '(hands-free with Face Unlock / Extend Unlock / Trusted Watch, '
                'or native Biometric prompt — never stores PINs and refuses '
                'unsecured lockscreens)',
        'parameters': {
          'type': 'object',
          'properties': {
            'reason': {
              'type': 'string',
              'description':
                  'Brief reason why unlock is needed (e.g. "Open Messages")',
            },
          },
        },
      },
      if (!isAndroid) ...[
        {
          'name': 'run_shell_command',
          'description':
              'Executes a desktop terminal command (PowerShell on Windows, Bash on Linux)',
          'parameters': {
            'type': 'object',
            'properties': {
              'command': {
                'type': 'string',
                'description': 'The command to execute',
              },
            },
            'required': ['command'],
          },
        },
        {
          'name': 'cua_list_windows',
          'description':
              'Lists all open desktop windows across Linux/Windows with their pid, window_id, title, app_name, and bounds via CUA Driver without disturbing user focus.',
          'parameters': {
            'type': 'object',
            'properties': {
              'filter': {
                'type': 'string',
                'description':
                    'Optional case-insensitive filter matching app_name or window title',
              },
            },
          },
        },
        {
          'name': 'cua_get_window_state',
          'description':
              'Snapshots a specific desktop window via CUA Driver, returning its native accessibility tree (Windows UIA / Linux AT-SPI) with element_token handles and an optional visual screenshot without stealing focus.',
          'parameters': {
            'type': 'object',
            'properties': {
              'pid': {
                'type': 'integer',
                'description':
                    'Target process ID obtained from cua_list_windows',
              },
              'window_id': {
                'type': 'string',
                'description': 'Optional target window identifier',
              },
              'include_screenshot': {
                'type': 'boolean',
                'description':
                    'Whether to capture a visual screenshot alongside the accessibility tree (default: false to save tokens)',
              },
            },
            'required': ['pid'],
          },
        },
        {
          'name': 'cua_act',
          'description':
              'Executes background computer-use actions on Linux/Windows via CUA Driver without hijacking the user hardware mouse or window focus. Prefer element_token from cua_get_window_state over raw (x, y) coordinates.',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'description':
                    'Action to perform: "click", "double_click", "right_click", "type_text", "set_value", "press_key", "hotkey", "scroll", "drag", "move", or "kill_app"',
              },
              'element_token': {
                'type': 'string',
                'description':
                    'Accessibility node handle from cua_get_window_state (recommended; works on background/occluded windows)',
              },
              'pid': {
                'type': 'integer',
                'description': 'Optional target window process ID',
              },
              'window_id': {
                'type': 'string',
                'description': 'Optional target window ID',
              },
              'text': {
                'type': 'string',
                'description':
                    'Text to type (for type_text) or visible element label fallback (for click)',
              },
              'value': {
                'type': 'string',
                'description':
                    'Value to assign directly via accessibility hooks (for set_value)',
              },
              'key': {
                'type': 'string',
                'description':
                    'Key name for press_key (e.g. "Return", "Tab", "Escape")',
              },
              'keys': {
                'type': 'string',
                'description':
                    'Modifier combination for hotkey (e.g. "ctrl+c", "alt+tab", "ctrl+shift+p")',
              },
              'modifier': {
                'type': 'string',
                'description':
                    'Optional modifier for click/press_key ("ctrl", "shift", "alt", "cmd")',
              },
              'x': {
                'type': 'integer',
                'description':
                    'Window/screen X coordinate fallback for custom canvases',
              },
              'y': {
                'type': 'integer',
                'description':
                    'Window/screen Y coordinate fallback for custom canvases',
              },
              'end_x': {
                'type': 'integer',
                'description': 'Destination X coordinate for drag',
              },
              'end_y': {
                'type': 'integer',
                'description': 'Destination Y coordinate for drag',
              },
              'delta_x': {
                'type': 'integer',
                'description': 'Horizontal scroll delta',
              },
              'delta_y': {
                'type': 'integer',
                'description': 'Vertical scroll delta',
              },
            },
            'required': ['action'],
          },
        },
        {
          'name': 'operate_device',
          'description':
              'Operates a desktop application using CUA Driver accessibility trees and screenshots to synthesize, execute, and cache reusable workflows.',
          'parameters': {
            'type': 'object',
            'properties': {
              'app_name': {
                'type': 'string',
                'description':
                    'Target desktop application name or command (e.g. "firefox", "code", "notepad")',
              },
              'goal': {
                'type': 'string',
                'description': 'Specific user goal to accomplish in the app',
              },
              'parameters': {
                'type': 'object',
                'description': 'Optional dynamic key-value parameters',
              },
            },
            'required': ['app_name', 'goal'],
          },
        },
        {
          'name': 'capture_screen',
          'description':
              'Captures a real-time visual frame of the desktop or target window via CUA Driver under privacy shield policy',
          'parameters': {
            'type': 'object',
            'properties': {
              'pid': {
                'type': 'integer',
                'description':
                    'Optional window PID to capture instead of full display',
              },
            },
          },
        },
        {
          'name': 'open_path',
          'description':
              'Opens a local folder or file in the native desktop file manager or default application',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description':
                    'Local file or directory path (supports "~/Downloads", "~/Documents", etc.)',
              },
            },
            'required': ['path'],
          },
        },
        {
          'name': 'list_running_apps',
          'description':
              'Lists currently running desktop applications and process identifiers',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
        {
          'name': 'close_app',
          'description':
              'Closes a running desktop application by name or process ID',
          'parameters': {
            'type': 'object',
            'properties': {
              'identifier': {
                'type': 'string',
                'description': 'Application name or numeric PID to close',
              },
            },
            'required': ['identifier'],
          },
        },
        {
          'name': 'get_screen_size',
          'description':
              'Returns the primary desktop screen width and height in pixels',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
      ] else ...[
        {
          'name': 'call_contact',
          'description':
              'Makes a phone call by operating the device default phone/dialer app directly via UI automation: opens dialer, searches/fills contact or phone number, clicks Call, and chooses the requested SIM card if prompted.',
          'parameters': {
            'type': 'object',
            'properties': {
              'contact_name': {
                'type': 'string',
                'description':
                    'Name of the contact to call (e.g. "Dad", "Alice", "Doctor")',
              },
              'phone_number': {
                'type': 'string',
                'description':
                    'Phone number to call if known (e.g. "+1234567890", "0712345678")',
              },
              'sim_slot': {
                'type': 'number',
                'description':
                    'SIM card slot to use on dual-SIM phones (1 or 2, default: 1)',
              },
              'sim_name': {
                'type': 'string',
                'description':
                    'Optional name or carrier of the SIM card (e.g. "SIM 1", "SIM 2", "Safaricom", "Airtel")',
              },
            },
          },
        },
        {
          'name': 'operate_dialer',
          'description':
              'Operates the phone/dialer application on the device. Takes a screenshot and hierarchy to determine layout, defines actions to make a call or search a contact, and saves the actions as a workflow referenced on subsequent calls.',
          'parameters': {
            'type': 'object',
            'properties': {
              'contact_name': {
                'type': 'string',
                'description': 'Name of the contact to call',
              },
              'phone_number': {
                'type': 'string',
                'description': 'Phone number to dial',
              },
              'sim_slot': {
                'type': 'number',
                'description': 'SIM card slot (1 or 2, default 1)',
              },
              'sim_name': {
                'type': 'string',
                'description': 'Optional SIM carrier name',
              },
              'goal': {
                'type': 'string',
                'description':
                    'Optional explicit goal (e.g. "call contact", "dial number")',
              },
            },
          },
        },
        {
          'name': 'operate_device',
          'description':
              'Operates any device application (including Phone/Dialer, WhatsApp, Clock, Settings) by taking a screenshot to determine layout, defining actions to take to operate the app, and saving the actions as a workflow referenced on subsequent operations of the same app.',
          'parameters': {
            'type': 'object',
            'properties': {
              'app_name': {
                'type': 'string',
                'description':
                    'Name of the target app (e.g. "Phone", "WhatsApp", "Clock", "Settings", "Spotify")',
              },
              'goal': {
                'type': 'string',
                'description':
                    'The specific user goal to achieve (e.g. "call Dad using SIM 1", "set alarm for 7 AM", "send message to Alice")',
              },
              'parameters': {
                'type': 'object',
                'description':
                    'Optional key-value parameters needed for the action (e.g. {"contact_name": "Dad", "sim_slot": 1})',
              },
            },
            'required': ['app_name', 'goal'],
          },
        },
        {
          'name': 'get_contacts',
          'description':
              'Searches and retrieves device contacts (names and phone numbers) to send SMS or make calls.',
          'parameters': {
            'type': 'object',
            'properties': {
              'query': {
                'type': 'string',
                'description': 'Name or number to filter by (optional)',
              },
            },
          },
        },
        {
          'name': 'toggle_flashlight',
          'description':
              'Turns the phone rear camera LED flashlight (torch) on or off.',
          'parameters': {
            'type': 'object',
            'properties': {
              'enabled': {
                'type': 'boolean',
                'description':
                    'True to turn the flashlight on, false to turn it off',
              },
            },
            'required': ['enabled'],
          },
        },
        {
          'name': 'set_ringer_mode',
          'description':
              'Sets the phone ringer / Do Not Disturb mode ("normal", "vibrate", or "silent").',
          'parameters': {
            'type': 'object',
            'properties': {
              'mode': {
                'type': 'string',
                'description':
                    'Target ringer mode: "normal", "vibrate", or "silent"',
              },
            },
            'required': ['mode'],
          },
        },
        {
          'name': 'set_alarm',
          'description':
              'Schedules a clock alarm on the device for a specific 24-hour time.',
          'parameters': {
            'type': 'object',
            'properties': {
              'hour': {
                'type': 'integer',
                'description': 'Hour in 24-hour format (0-23)',
              },
              'minutes': {
                'type': 'integer',
                'description': 'Minutes (0-59)',
              },
              'message': {
                'type': 'string',
                'description': 'Optional alarm label',
              },
              'skip_ui': {
                'type': 'boolean',
                'description':
                    'Set alarm silently without opening the Clock UI (default true)',
              },
            },
            'required': ['hour', 'minutes'],
          },
        },
        {
          'name': 'set_timer',
          'description':
              'Starts a countdown timer on the device for a given duration in seconds.',
          'parameters': {
            'type': 'object',
            'properties': {
              'duration_seconds': {
                'type': 'integer',
                'description':
                    'Countdown duration in seconds (e.g. 300 for 5 minutes)',
              },
              'message': {
                'type': 'string',
                'description': 'Optional timer label (e.g. "Pasta", "Tea")',
              },
              'skip_ui': {
                'type': 'boolean',
                'description':
                    'Start timer directly without confirmation prompt (default true)',
              },
            },
            'required': ['duration_seconds'],
          },
        },
        {
          'name': 'create_calendar_event',
          'description':
              'Creates a new calendar event on the device with title, time, and optional location.',
          'parameters': {
            'type': 'object',
            'properties': {
              'title': {
                'type': 'string',
                'description': 'Event title',
              },
              'description': {
                'type': 'string',
                'description': 'Optional event notes or agenda',
              },
              'location': {
                'type': 'string',
                'description': 'Optional physical location or meeting link',
              },
              'start_time_iso': {
                'type': 'string',
                'description':
                    'ISO-8601 start timestamp (e.g. "2026-11-15T14:00:00")',
              },
              'duration_minutes': {
                'type': 'integer',
                'description': 'Event duration in minutes (default 60)',
              },
              'all_day': {
                'type': 'boolean',
                'description': 'Whether this is an all-day event',
              },
            },
            'required': ['title'],
          },
        },
        {
          'name': 'share_content',
          'description':
              'Opens the native Android Share sheet to share text or a link with any app.',
          'parameters': {
            'type': 'object',
            'properties': {
              'text': {
                'type': 'string',
                'description': 'Text or URL to share',
              },
              'subject': {
                'type': 'string',
                'description': 'Optional share title/subject',
              },
            },
            'required': ['text'],
          },
        },
        {
          'name': 'get_sms_messages',
          'description':
              'Reads recent SMS inbox messages on the device with sender and timestamp.',
          'parameters': {
            'type': 'object',
            'properties': {
              'limit': {
                'type': 'integer',
                'description': 'Maximum SMS messages to retrieve (default 20)',
              },
            },
          },
        },
        {
          'name': 'request_device_admin',
          'description':
              'Prompts the user to grant least-privilege Device Administrator '
                  '(screen lock, failed-passcode intrusion freeze, and '
                  'encryption check — never wipe-data or reset-password).',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
        {
          'name': 'revoke_device_admin',
          'description':
              'Deactivates ZenAI Device Administrator privileges on Android '
                  'after verifying the owner via Biometric / Device Credential.',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
        {
          'name': 'set_default_assistant',
          'description':
              'Opens Android system settings to set this app as the default device digital assistant.',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
        {
          'name': 'list_notifications',
          'description':
              'Retrieves active and recent device notifications from apps (WhatsApp, Telegram, Slack, Gmail, Messages, Calendar, etc.).',
          'parameters': {
            'type': 'object',
            'properties': {
              'unread_only': {
                'type': 'boolean',
                'description':
                    'If true, returns only unread/active notifications (default false)',
              },
              'app': {
                'type': 'string',
                'description':
                    'Filter by application name or package (e.g. "whatsapp", "slack", "gmail")',
              },
              'limit': {
                'type': 'number',
                'description': 'Maximum notifications to return (default 10)',
              },
            },
          },
        },
        {
          'name': 'triage_notifications',
          'description':
              'Performs an intelligent triage of incoming device notifications, grouping them into Urgent Messages, Informational Updates, and Low-Priority alerts with an executive narrative summary.',
          'parameters': {
            'type': 'object',
            'properties': {
              'limit': {
                'type': 'number',
                'description': 'Max notifications to evaluate (default 25)',
              },
            },
          },
        },
        {
          'name': 'reply_to_notification',
          'description':
              'Directly sends an inline message reply to an active notification (e.g. WhatsApp, Slack, Telegram, Signal, SMS) without opening the app.',
          'parameters': {
            'type': 'object',
            'properties': {
              'notification_key': {
                'type': 'string',
                'description':
                    'The unique key of the target notification (from list_notifications or triage_notifications)',
              },
              'reply_text': {
                'type': 'string',
                'description': 'The text reply to send',
              },
            },
            'required': ['notification_key', 'reply_text'],
          },
        },
        {
          'name': 'dismiss_notification',
          'description':
              'Dismisses (clears) an active notification by its key without opening the app. '
                  'Use after triage when a notification no longer needs attention.',
          'parameters': {
            'type': 'object',
            'properties': {
              'notification_key': {
                'type': 'string',
                'description':
                    'The unique key of the target notification (from list_notifications or triage_notifications)',
              },
            },
            'required': ['notification_key'],
          },
        },
        {
          'name': 'send_sms',
          'description':
              'Sends an SMS text message directly to a phone number or recipient.',
          'parameters': {
            'type': 'object',
            'properties': {
              'phone_number': {
                'type': 'string',
                'description': 'Recipient phone number',
              },
              'message': {
                'type': 'string',
                'description': 'Text message body to send',
              },
            },
            'required': ['phone_number', 'message'],
          },
        },
        {
          'name': 'read_notifications_summary',
          'description':
              'Generates a conversational executive audio briefing of unread and missed messages.',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
        {
          'name': 'click_element',
          'description':
              'Clicks a visible UI element on mobile by its visible label',
          'parameters': {
            'type': 'object',
            'properties': {
              'text': {
                'type': 'string',
                'description':
                    'The exact visible text of the button or item to click',
              },
            },
            'required': ['text'],
          },
        },
        {
          'name': 'touch_gesture',
          'description': 'Performs a tap or swipe gesture on the mobile screen',
          'parameters': {
            'type': 'object',
            'properties': {
              'type': {
                'type': 'string',
                'description': 'Gesture type: "tap" or "swipe"',
              },
              'x': {'type': 'number', 'description': 'X coordinate for tap'},
              'y': {'type': 'number', 'description': 'Y coordinate for tap'},
              'startX': {
                'type': 'number',
                'description': 'Start X coordinate for swipe'
              },
              'startY': {
                'type': 'number',
                'description': 'Start Y coordinate for swipe'
              },
              'endX': {
                'type': 'number',
                'description': 'End X coordinate for swipe'
              },
              'endY': {
                'type': 'number',
                'description': 'End Y coordinate for swipe'
              },
            },
            'required': ['type'],
          },
        },
        {
          'name': 'navigate',
          'description':
              'Performs Android system navigation (back, home, recents, notifications)',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'description':
                    'Action: "back", "home", "recents", "notifications"',
              },
            },
            'required': ['action'],
          },
        },
        {
          'name': 'input_text',
          'description':
              'Types or inputs text into the currently focused or targeted editable field',
          'parameters': {
            'type': 'object',
            'properties': {
              'text': {
                'type': 'string',
                'description': 'The text string to type'
              },
              'view_id': {
                'type': 'string',
                'description': 'Optional resource ID of the target input'
              },
            },
            'required': ['text'],
          },
        },
        {
          'name': 'scroll_screen',
          'description':
              'Scrolls the active window forward (down) or backward (up)',
          'parameters': {
            'type': 'object',
            'properties': {
              'direction': {
                'type': 'string',
                'description': '"down" or "up" (default "down")'
              },
            },
          },
        },
        {
          'name': 'capture_screen',
          'description':
              'Captures a real-time visual frame of the screen for multimodal reasoning',
          'parameters': {
            'type': 'object',
            'properties': {},
          },
        },
      ],
      {
        'name': 'web_search',
        'description':
            'Searches the web or synthesizes real-time knowledge to answer factual and current questions',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': 'Search query or factual question to look up',
            },
          },
          'required': ['query'],
        },
      },
      {
        'name': 'pc_status',
        'description':
            'Checks the connection status and health of the linked PC Assistant desktop server',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'sync_memories',
        'description':
            'Synchronizes memories between this device and the linked PC Assistant server',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'sync_workflows',
        'description':
            'Synchronizes workflows between this device and the linked PC Assistant server',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'computer_use',
        'description':
            'Executes direct computer use and GUI actions on desktop/mobile interface (clicks, keystrokes, gestures, coordinate actions, command execution) powered by the cloud inference provider',
        'parameters': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'description':
                  'Action to execute: "click", "mouse_move", "type", "scroll", "screenshot", "shell"',
            },
            'coordinate': {
              'type': 'array',
              'items': {'type': 'number'},
              'description': '[x, y] coordinates for click or tap',
            },
            'text': {
              'type': 'string',
              'description': 'Text string to type into the focused element',
            },
            'command': {
              'type': 'string',
              'description': 'Terminal or shell command to execute',
            },
            'direction': {
              'type': 'string',
              'description': 'Scroll direction: "down" or "up"',
            },
            'element_token': {
              'type': 'string',
              'description':
                  'Optional CUA Driver accessibility element_token for background desktop interaction',
            },
            'pid': {
              'type': 'integer',
              'description':
                  'Optional target desktop window PID for CUA Driver background routing',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'delegate_to_pc',
        'description':
            'Delegates execution of a desktop tool to the linked PC Assistant server (e.g. computer_use, terminal, media)',
        'parameters': {
          'type': 'object',
          'properties': {
            'tool': {
              'type': 'string',
              'description': 'Tool name to execute on the PC server',
            },
            'args': {
              'type': 'object',
              'properties': {},
              'description': 'Arguments for the tool',
            },
          },
          'required': ['tool'],
        },
      },
      {
        'name': 'spawn_agent',
        'description': 'Spawns a specialized role-scoped sub-agent backed by its own '
            'cloud Agent instance. Each sub-agent runs the full Dartantic '
            'agentic loop autonomously with ONLY its declared allowed_tools '
            'registered — inference and tool execution are completely isolated '
            'from other agents. Use this to delegate domain-specific work: '
            'e.g. spawn a "Calendar Assistant" with calendar tools and a '
            '"Mail Assistant" with messaging tools, both running in parallel.',
        'parameters': {
          'type': 'object',
          'properties': {
            'role': {
              'type': 'string',
              'description':
                  'Role title for the sub-agent (e.g. "Calendar Assistant", '
                      '"Mail Assistant", "Research Agent", "Device Automator")',
            },
            'instructions': {
              'type': 'string',
              'description':
                  'Clear, actionable goal and instructions for the sub-agent',
            },
            'allowed_tools': {
              'type': 'array',
              'items': {'type': 'string'},
              'description':
                  'Explicit allowlist of tool names the sub-agent can use '
                      '(deny-by-default). These are the only tools registered in '
                      'the sub-agent\'s cloud Agent instance.',
            },
            'mcp_servers': {
              'type': 'array',
              'items': {'type': 'string'},
              'description':
                  'Names of registered MCP servers whose tools the sub-agent '
                      'may access (must first be registered via '
                      'register_mcp_server). MCP tool names must also appear in '
                      'allowed_tools to be granted.',
            },
            'max_steps': {
              'type': 'integer',
              'description':
                  'Maximum agentic loop steps before concluding (default 10). '
                      'Short tasks auto-route to the fast cloud tier; deeper tasks use '
                      'the primary model.',
            },
            'timeout_ms': {
              'type': 'integer',
              'description': 'Timeout in milliseconds (default 60000)',
            },
          },
          'required': ['role', 'instructions', 'allowed_tools'],
        },
      },
      {
        'name': 'list_agents',
        'description':
            'Lists all active or recent sub-agents with their status and step progress',
        'parameters': {
          'type': 'object',
          'properties': {
            'status': {
              'type': 'string',
              'description':
                  'Optional filter: "running", "completed", "failed", "cancelled"',
            },
          },
        },
      },
      {
        'name': 'agent_status',
        'description':
            'Retrieves detailed execution status, history, and results for a specific sub-agent',
        'parameters': {
          'type': 'object',
          'properties': {
            'agent_id': {
              'type': 'string',
              'description': 'Unique sub-agent ID',
            },
          },
          'required': ['agent_id'],
        },
      },
      {
        'name': 'cancel_agent',
        'description': 'Cancels an active sub-agent by ID',
        'parameters': {
          'type': 'object',
          'properties': {
            'agent_id': {
              'type': 'string',
              'description': 'Unique sub-agent ID to terminate',
            },
          },
          'required': ['agent_id'],
        },
      },
      {
        'name': 'send_to_agent',
        'description':
            'Sends a follow-up message or instruction to an active sub-agent',
        'parameters': {
          'type': 'object',
          'properties': {
            'agent_id': {
              'type': 'string',
              'description': 'Target sub-agent ID',
            },
            'message': {
              'type': 'string',
              'description': 'Message or additional instruction content',
            },
          },
          'required': ['agent_id', 'message'],
        },
      },

      // ── MCP (Model Context Protocol) server management ───────────────

      {
        'name': 'register_mcp_server',
        'description':
            'Registers a named MCP (Model Context Protocol) server so its '
                'tools can be granted to sub-agents via spawn_agent. Supports '
                'both remote HTTP servers (SSE transport) and local stdio '
                'servers (subprocess transport). Once registered, pass the '
                'server name in the mcp_servers field of spawn_agent.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description':
                  'Unique name for this MCP server (used in mcp_servers '
                      'field of spawn_agent)',
            },
            'url': {
              'type': 'string',
              'description': 'HTTP URL for a remote MCP server (e.g. '
                  '"http://localhost:3000/sse"). Required for remote servers.',
            },
            'command': {
              'type': 'string',
              'description':
                  'Executable command for a local stdio MCP server (e.g. '
                      '"npx", "python"). Required for local servers.',
            },
            'args': {
              'type': 'array',
              'items': {'type': 'string'},
              'description': 'Arguments for the local server command',
            },
            'env': {
              'type': 'object',
              'description':
                  'Environment variables for the local server process',
              'properties': {},
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'unregister_mcp_server',
        'description':
            'Removes and disconnects a previously registered MCP server by '
                'name. Sub-agents spawned after this call will no longer have '
                'access to that server\'s tools.',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'Name of the MCP server to remove',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'list_mcp_servers',
        'description': 'Lists all currently registered MCP servers by name.',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'capture_screen_som',
        'description':
            'Captures the active Android screen fused with interactive window '
                'bounds and renders numbered Set-of-Mark (#1..#N) overlays on '
                'unlabeled canvas, Flutter, WebView, or icon controls.',
        'parameters': {
          'type': 'object',
          'properties': {
            'annotate_all_interactive': {
              'type': 'boolean',
              'description':
                  'If true, numbers all interactive elements instead of only '
                      'unlabeled controls (default false).',
            },
          },
        },
      },
      {
        'name': 'tap_som_mark',
        'description':
            'Taps a numbered Set-of-Mark badge (#mark_id) from the latest '
                'capture_screen_som snapshot, waits for UI settling, and '
                'verifies post-action screen state.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mark_id': {
              'type': 'integer',
              'description': 'Numeric Set-of-Mark badge ID (e.g. 1 for #1)',
            },
          },
          'required': ['mark_id'],
        },
      },
      {
        'name': 'launch_shortcut',
        'description':
            'Tier-1 (<50ms) fast-path execution of an Android LauncherApps '
                'pinned, dynamic, or manifest shortcut without UI navigation.',
        'parameters': {
          'type': 'object',
          'properties': {
            'package_name': {
              'type': 'string',
              'description': 'Target Android package name',
            },
            'shortcut_id': {
              'type': 'string',
              'description':
                  'Shortcut ID (omit to list available shortcuts for the app)',
            },
          },
          'required': ['package_name'],
        },
      },
      {
        'name': 'shizuku_execute',
        'description':
            'Tier-2 root-free privileged execution via Shizuku UserService '
                'for system toggles (wifi, mobile_data, bluetooth, nfc, '
                'airplane_mode, statusbar) or policy-checked ADB commands.',
        'parameters': {
          'type': 'object',
          'properties': {
            'setting': {
              'type': 'string',
              'description':
                  'Optional system toggle: "wifi", "mobile_data", "bluetooth", '
                      '"nfc", "airplane_mode", "statusbar", "quick_settings"',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'True to enable, false to disable setting',
            },
            'command': {
              'type': 'string',
              'description':
                  'Optional policy-checked ADB shell command when Shizuku is '
                      'authorized',
            },
          },
        },
      },
      {
        'name': 'execute_action_waterfall',
        'description':
            'Executes an Android action via the 3-Tier Waterfall: (1) Typed '
                'Intent / LauncherApps shortcut (<50ms), (2) Shizuku ADB '
                'UserService toggle/shell, and (3) Accessibility semantic '
                'click or Set-of-Mark coordinate tap.',
        'parameters': {
          'type': 'object',
          'properties': {
            'intent_action': {
              'type': 'string',
              'description':
                  'Optional Tier-1 intent action (e.g. "settings", "browse", '
                      '"share", "dial")',
            },
            'intent_uri': {
              'type': 'string',
              'description': 'Optional URI for Tier-1 intent',
            },
            'package_name': {
              'type': 'string',
              'description': 'Optional target package name',
            },
            'shortcut_id': {
              'type': 'string',
              'description': 'Optional Tier-1 LauncherApps shortcut ID',
            },
            'shizuku_setting': {
              'type': 'string',
              'description': 'Optional Tier-2 Shizuku system toggle name',
            },
            'shizuku_enabled': {
              'type': 'boolean',
              'description': 'Desired state for Tier-2 Shizuku toggle',
            },
            'ui_text': {
              'type': 'string',
              'description': 'Optional Tier-3 semantic UI label to click',
            },
            'som_mark_id': {
              'type': 'integer',
              'description': 'Optional Tier-3 Set-of-Mark ID to tap',
            },
          },
        },
      },

      // ── Device Context Engine tools ──────────────────────────────────

      {
        'name': 'get_device_context',
        'description':
            'Returns the current live device state including foreground app, '
                'battery level, network type, and screen state with freshness '
                'metadata. Use this to understand what the device is doing right '
                'now before taking action.',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'list_capabilities',
        'description':
            'Returns all operations the assistant can perform on this device, '
                'including their executor type, security classification, and '
                'availability. Optionally filter by query string.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description':
                  'Optional search term to filter capabilities by ID or '
                      'description',
            },
            'available_only': {
              'type': 'boolean',
              'description':
                  'If true, return only currently available capabilities',
            },
          },
        },
      },
      {
        'name': 'query_inventory',
        'description':
            'Searches the installed application inventory by name or package. '
                'Returns matching apps with labels, versions, and confidence '
                'scores. Use this to find apps before launching them.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description':
                  'Search term to match against app labels and package names. '
                      'Omit to return all installed apps.',
            },
          },
        },
      },
      {
        'name': 'list_agent_runs',
        'description':
            'Lists recorded agent inference runs (trajectories) newest-first. '
                'Each run captures the prompt, streamed thoughts, tool calls, '
                'and final result for debugging and evaluation.',
        'parameters': {
          'type': 'object',
          'properties': {
            'agent_id': {
              'type': 'string',
              'description': 'Optional filter by agent id',
            },
            'status': {
              'type': 'string',
              'description':
                  'Optional filter: running, completed, failed, cancelled',
            },
            'limit': {
              'type': 'integer',
              'description': 'Max runs to return (default 50)',
            },
          },
        },
      },
      {
        'name': 'get_agent_run',
        'description':
            'Retrieves a full agent run trajectory including its ordered '
                'event log (thoughts, text, tool calls, errors, final result).',
        'parameters': {
          'type': 'object',
          'properties': {
            'run_id': {
              'type': 'string',
              'description': 'Run id from list_agent_runs',
            },
          },
          'required': ['run_id'],
        },
      },
      {
        'name': 'search_agent_runs',
        'description':
            'Searches recorded agent runs by substring across prompts, '
                'agent ids, and (optionally) event payloads — use this to '
                'find past runs about a topic, then fetch details with '
                'get_agent_run.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': 'Case-insensitive substring to search for',
            },
            'include_events': {
              'type': 'boolean',
              'description':
                  'Also match event payloads (thoughts, tool calls), '
                      'not just prompts (default true)',
            },
            'limit': {
              'type': 'integer',
              'description': 'Max runs to return (default 20)',
            },
          },
          'required': ['query'],
        },
      },
      {
        'name': 'get_agent_guardrails',
        'description':
            'Returns the active agent policy configuration: per-tool rate '
                'limits, high-risk tool list, and catastrophic command '
                'pattern count enforced before tool execution.',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'create_mission',
        'description':
            'Creates a long-running mission: a goal decomposed into ordered '
                'tool steps that execute resumably via advance_mission. '
                'Unlike execute_plan, missions persist progress and survive '
                'interruptions — call advance_mission repeatedly until '
                'status is completed.',
        'parameters': {
          'type': 'object',
          'properties': {
            'goal': {
              'type': 'string',
              'description': 'The objective this mission works toward',
            },
            'steps': {
              'type': 'array',
              'items': {'type': 'object'},
              'description':
                  'Ordered steps: [{"tool": "<tool_name>", "args": {}, '
                      '"description": "<why>"}]',
            },
            'mission_id': {
              'type': 'string',
              'description': 'Optional custom mission id',
            },
          },
          'required': ['goal', 'steps'],
        },
      },
      {
        'name': 'list_missions',
        'description':
            'Lists missions with progress (completed/total steps), '
                'optionally filtered by status.',
        'parameters': {
          'type': 'object',
          'properties': {
            'status': {
              'type': 'string',
              'description':
                  'Optional filter: active, paused, completed, failed, cancelled',
            },
            'limit': {
              'type': 'integer',
              'description': 'Max missions to return (default 100)',
            },
          },
        },
      },
      {
        'name': 'get_mission',
        'description':
            'Retrieves a mission with its steps, cursor, status, last error, '
                'and progress percentage.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {
              'type': 'string',
              'description': 'Mission id',
            },
          },
          'required': ['mission_id'],
        },
      },
      {
        'name': 'advance_mission',
        'description':
            'Executes up to max_steps pending steps of a mission, resuming '
                'from the persisted cursor. A failed step stalls the mission '
                'without aborting it; resume with resume_mission after fixing '
                'the cause. Returns per-step results and updated progress.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {
              'type': 'string',
              'description': 'Mission id to advance',
            },
            'max_steps': {
              'type': 'integer',
              'description':
                  'Max steps to execute this call (default 10, max 100)',
            },
          },
          'required': ['mission_id'],
        },
      },
      {
        'name': 'pause_mission',
        'description': 'Pauses an active mission so it stops advancing.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {'type': 'string', 'description': 'Mission id'},
          },
          'required': ['mission_id'],
        },
      },
      {
        'name': 'resume_mission',
        'description':
            'Resumes a paused or failed mission, clearing the failure counter '
                'so the stalled step is retried on the next advance.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {'type': 'string', 'description': 'Mission id'},
          },
          'required': ['mission_id'],
        },
      },
      {
        'name': 'cancel_mission',
        'description':
            'Cancels a mission (active, paused, or failed). The record is '
                'kept for audit; use delete_mission to remove it.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {'type': 'string', 'description': 'Mission id'},
          },
          'required': ['mission_id'],
        },
      },
      {
        'name': 'delete_mission',
        'description': 'Permanently deletes a mission record.',
        'parameters': {
          'type': 'object',
          'properties': {
            'mission_id': {'type': 'string', 'description': 'Mission id'},
          },
          'required': ['mission_id'],
        },
      },
    ];
  }
}
