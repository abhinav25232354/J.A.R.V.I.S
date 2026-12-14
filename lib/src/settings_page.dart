import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';

import 'ai_client.dart';
import 'settings_store.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.initialSettings,
    required this.store,
    required this.aiClient,
    required this.tts,
  });

  final JarvisSettings initialSettings;
  final SettingsStore store;
  final AiClient aiClient;
  final FlutterTts tts;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late JarvisSettings _draft;
  late final TextEditingController _endpointCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _elevenKeyCtrl;
  late final TextEditingController _systemPromptCtrl;

  final Map<AiProvider, String> _providerKeys = {};
  List<String> _discoveredModels = [];
  List<Map<String, String>> _deviceVoices = [];
  bool _loadingVoices = true;
  bool _fetchingModels = false;
  bool _testingConnection = false;
  bool _obscureApiKey = true;
  bool _obscureElevenKey = true;
  bool _saving = false;
  ConnectionTestResult? _testResult;

  @override
  void initState() {
    super.initState();
    _draft = widget.initialSettings;
    _endpointCtrl = TextEditingController(text: _draft.customEndpoint);
    _modelCtrl = TextEditingController(text: _draft.customModel);
    _apiKeyCtrl = TextEditingController();
    _elevenKeyCtrl = TextEditingController();
    _systemPromptCtrl = TextEditingController(text: _draft.systemPrompt);
    _loadKeysAndVoices();
  }

  Future<void> _loadKeysAndVoices() async {
    for (final provider in AiProvider.values) {
      _providerKeys[provider] = await widget.store.readApiKey(provider);
    }
    final elevenKey = await widget.store.readElevenLabsKey();
    if (!mounted) return;
    _apiKeyCtrl.text = _providerKeys[_draft.provider] ?? '';
    _elevenKeyCtrl.text = elevenKey;

    await _loadDeviceVoices();
    if (_draft.provider == AiProvider.custom) {
      _refreshCustomModels(silent: true);
    }
  }

  Future<void> _loadDeviceVoices() async {
    final voices = <Map<String, String>>[];
    try {
      final available = await widget.tts.getVoices;
      if (available is List) {
        final unique = <String, Map<String, String>>{};
        for (final voice in available) {
          final normalized = _normalizeVoice(voice);
          if (normalized != null) {
            unique[_voiceKey(normalized)] = normalized;
          }
        }
        voices.addAll(unique.values);
        voices.sort((a, b) => _voiceLabel(a).compareTo(_voiceLabel(b)));
      }
    } catch (_) {
      // Device voice listing is optional; keep default fallback.
    }
    if (!mounted) return;
    setState(() {
      _deviceVoices = voices;
      _loadingVoices = false;
    });
  }

  Future<void> _refreshCustomModels({bool silent = false}) async {
    if (_fetchingModels) return;
    setState(() => _fetchingModels = true);
    final models = await widget.aiClient.fetchCustomModels(
      _endpointCtrl.text,
      apiKey: _apiKeyCtrl.text,
    );
    if (!mounted) return;
    setState(() {
      _discoveredModels = models;
      _fetchingModels = false;
      if (!silent && models.isNotEmpty && _modelCtrl.text.trim().isEmpty) {
        _modelCtrl.text = models.first;
      }
    });
  }

  Future<void> _runConnectionTest() async {
    if (_testingConnection) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testingConnection = true;
      _testResult = null;
    });
    final candidate = _buildUpdatedSettings();
    final result = await widget.aiClient.testConnection(
      candidate,
      _apiKeyCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _testingConnection = false;
      _testResult = result;
      if (result.models.isNotEmpty) {
        _discoveredModels = result.models;
      }
    });
  }

  JarvisSettings _buildUpdatedSettings() {
    final endpoint = _endpointCtrl.text.trim().isEmpty
        ? defaultCustomEndpoint
        : _endpointCtrl.text.trim();
    final model = _modelCtrl.text.trim().isEmpty
        ? defaultCustomModel
        : _modelCtrl.text.trim();
    final prompt = _systemPromptCtrl.text.trim().isEmpty
        ? defaultJarvisSystemPrompt
        : _systemPromptCtrl.text.trim();

    return _draft.copyWith(
      customEndpoint: endpoint,
      customModel: model,
      systemPrompt: prompt,
    );
  }

  Future<void> _saveAndClose() async {
    if (_saving) return;
    setState(() => _saving = true);

    _providerKeys[_draft.provider] = _apiKeyCtrl.text.trim();
    for (final entry in _providerKeys.entries) {
      await widget.store.writeApiKey(entry.key, entry.value);
    }
    await widget.store.writeElevenLabsKey(_elevenKeyCtrl.text.trim());

    final updated = _buildUpdatedSettings();
    await widget.store.saveSettings(updated);

    if (updated.selectedVoice != null) {
      try {
        await widget.tts.setVoice(updated.selectedVoice!);
      } catch (_) {
        // Ignore platform voice apply issues.
      }
    }

    if (!mounted) return;
    Navigator.of(context).pop(updated);
  }

  Map<String, String>? _normalizeVoice(dynamic voice) {
    if (voice is! Map) return null;
    final normalized = <String, String>{};
    for (final key in ['name', 'locale', 'identifier', 'quality']) {
      final value = voice[key]?.toString();
      if (value != null && value.isNotEmpty) {
        normalized[key] = value;
      }
    }
    return normalized.isEmpty ? null : normalized;
  }

  String _voiceKey(Map<String, String> voice) =>
      voice['identifier'] ?? '${voice['name']}|${voice['locale']}';

  String _voiceLabel(Map<String, String> voice) {
    final name = voice['name'] ?? voice['identifier'] ?? 'Unnamed voice';
    final locale = voice['locale'];
    final quality = voice['quality'];
    return [name, locale, quality].whereType<String>().join(' · ');
  }

  void _onProviderChanged(AiProvider? next) {
    if (next == null || next == _draft.provider) return;
    _providerKeys[_draft.provider] = _apiKeyCtrl.text.trim();
    setState(() {
      _draft = _draft.copyWith(provider: next);
      _apiKeyCtrl.text = _providerKeys[next] ?? '';
      _testResult = null;
    });
    if (next == AiProvider.custom) {
      _refreshCustomModels(silent: true);
    }
  }

  @override
  void dispose() {
    _endpointCtrl.dispose();
    _modelCtrl.dispose();
    _apiKeyCtrl.dispose();
    _elevenKeyCtrl.dispose();
    _systemPromptCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final currentVoiceKey = _draft.selectedVoice == null
        ? '__system_default__'
        : _voiceKey(_draft.selectedVoice!);
    final effectiveVoiceKey = _deviceVoices.any(
      (v) => _voiceKey(v) == currentVoiceKey,
    )
        ? currentVoiceKey
        : '__system_default__';

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'SETTINGS',
          style: TextStyle(fontSize: 13, letterSpacing: 1.8),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              onPressed: _saving ? null : _saveAndClose,
              child: Text(_saving ? 'SAVING...' : 'SAVE'),
            ),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 36),
            children: [
              _SectionHeader(
                title: 'AI CONNECTION & OLLAMA',
                color: colors.primary,
              ),
              _SettingsCard(
                children: [
                  DropdownButtonFormField<AiProvider>(
                    initialValue: _draft.provider,
                    decoration: const InputDecoration(
                      labelText: 'Provider',
                      isDense: true,
                    ),
                    items: AiProvider.values
                        .map(
                          (provider) => DropdownMenuItem(
                            value: provider,
                            child: Text(provider.label),
                          ),
                        )
                        .toList(),
                    onChanged: _onProviderChanged,
                  ),
                  if (_draft.provider == AiProvider.custom) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _endpointCtrl,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Custom API / Ollama URL',
                        hintText: 'http://localhost:11434/api/chat',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        ActionChip(
                          label: const Text(
                            'Ollama /api/chat',
                            style: TextStyle(fontSize: 11),
                          ),
                          onPressed: () {
                            _endpointCtrl.text =
                                'http://localhost:11434/api/chat';
                            _refreshCustomModels(silent: true);
                          },
                        ),
                        ActionChip(
                          label: const Text(
                            'OpenAI /v1/chat/completions',
                            style: TextStyle(fontSize: 11),
                          ),
                          onPressed: () {
                            _endpointCtrl.text =
                                'http://localhost:11434/v1/chat/completions';
                            _refreshCustomModels(silent: true);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _modelCtrl,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: 'Model ID',
                              hintText: 'llama3.2:1b',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.outlined(
                          tooltip: 'Detect models from server',
                          onPressed: _fetchingModels
                              ? null
                              : () => _refreshCustomModels(),
                          icon: _fetchingModels
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded, size: 19),
                        ),
                      ],
                    ),
                    if (_discoveredModels.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: _discoveredModels.map((model) {
                          final selected = _modelCtrl.text.trim() == model;
                          return ChoiceChip(
                            label: Text(
                              model,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected: selected,
                            onSelected: (_) {
                              setState(() => _modelCtrl.text = model);
                            },
                          );
                        }).toList(),
                      ),
                    ],
                  ],
                  const SizedBox(height: 14),
                  TextField(
                    controller: _apiKeyCtrl,
                    obscureText: _obscureApiKey,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: _draft.provider == AiProvider.custom
                          ? 'API key (optional for local Ollama)'
                          : '${_draft.provider.label} API key',
                      hintText: _draft.provider == AiProvider.custom
                          ? 'Leave empty if not required'
                          : 'Paste your API key',
                      isDense: true,
                      prefixIcon: const Icon(Icons.key_rounded, size: 19),
                      suffixIcon: IconButton(
                        tooltip: _obscureApiKey ? 'Show key' : 'Hide key',
                        icon: Icon(
                          _obscureApiKey
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 19,
                        ),
                        onPressed: () =>
                            setState(() => _obscureApiKey = !_obscureApiKey),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed:
                            _testingConnection ? null : _runConnectionTest,
                        icon: _testingConnection
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.bolt_rounded, size: 18),
                        label: Text(
                          _testingConnection
                              ? 'Testing...'
                              : 'Test connection',
                        ),
                      ),
                      if (_testResult != null) ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            _testResult!.summary,
                            style: TextStyle(
                              fontSize: 11,
                              color: _testResult!.ok
                                  ? colors.primary
                                  : colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _SectionHeader(
                title: 'SPEED & STREAMING',
                color: colors.primary,
              ),
              _SettingsCard(
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Stream answers live'),
                    subtitle: const Text(
                      'Display tokens immediately as they arrive',
                    ),
                    value: _draft.streamResponses,
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(streamResponses: value),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Speak while streaming'),
                    subtitle: const Text(
                      'Start speaking phrases simultaneously with text output',
                    ),
                    value: _draft.speakWhileStreaming,
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(
                        speakWhileStreaming: value,
                      ),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Fast Ollama mode'),
                    subtitle: const Text(
                      'Keep model warm (30m), compact context, skip thinking',
                    ),
                    value: _draft.fastOllamaMode,
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(fastOllamaMode: value),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Expanded(child: Text('Max response tokens')),
                      Text(
                        '${_draft.maxTokens}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                  Slider(
                    value: _draft.maxTokens.toDouble(),
                    min: 60,
                    max: 1200,
                    divisions: 19,
                    label: '${_draft.maxTokens}',
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(
                        maxTokens: (value / 20).round() * 20,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _systemPromptCtrl,
                    maxLines: 3,
                    minLines: 2,
                    decoration: InputDecoration(
                      labelText: 'System prompt',
                      isDense: true,
                      suffixIcon: IconButton(
                        tooltip: 'Reset to concise default',
                        icon: const Icon(Icons.restore_rounded, size: 19),
                        onPressed: () {
                          _systemPromptCtrl.text = defaultJarvisSystemPrompt;
                        },
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _SectionHeader(
                title: 'VOICE & SPEECH',
                color: colors.primary,
              ),
              _SettingsCard(
                children: [
                  const Text(
                    'Reply style',
                    style: TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  SegmentedButton<ReplyMode>(
                    segments: const [
                      ButtonSegment(
                        value: ReplyMode.voice,
                        label: Text('VOICE'),
                      ),
                      ButtonSegment(
                        value: ReplyMode.text,
                        label: Text('TEXT'),
                      ),
                      ButtonSegment(
                        value: ReplyMode.both,
                        label: Text('BOTH'),
                      ),
                    ],
                    selected: {_draft.replyMode},
                    onSelectionChanged: (selection) {
                      setState(
                        () => _draft = _draft.copyWith(
                          replyMode: selection.first,
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Voice replies'),
                    subtitle: const Text('Play or mute spoken answers'),
                    value: !_draft.voiceMuted,
                    onChanged: (enabled) => setState(
                      () => _draft = _draft.copyWith(voiceMuted: !enabled),
                    ),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<SpeechEngine>(
                    initialValue: _draft.speechEngine,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Speech engine',
                      isDense: true,
                    ),
                    items: SpeechEngine.values
                        .map(
                          (engine) => DropdownMenuItem(
                            value: engine,
                            child: Text(
                              engine.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (value) {
                      if (value != null) {
                        setState(
                          () => _draft = _draft.copyWith(speechEngine: value),
                        );
                      }
                    },
                  ),
                  if (_draft.speechEngine == SpeechEngine.elevenLabs) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: _elevenKeyCtrl,
                      obscureText: _obscureElevenKey,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: 'ElevenLabs API key',
                        isDense: true,
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscureElevenKey
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                            size: 19,
                          ),
                          onPressed: () => setState(
                            () => _obscureElevenKey = !_obscureElevenKey,
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  if (_loadingVoices)
                    const LinearProgressIndicator(minHeight: 2)
                  else
                    DropdownButtonFormField<String>(
                      initialValue: effectiveVoiceKey,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Device / fallback voice',
                        isDense: true,
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: '__system_default__',
                          child: Text('System default'),
                        ),
                        ..._deviceVoices.map(
                          (voice) => DropdownMenuItem(
                            value: _voiceKey(voice),
                            child: Text(
                              _voiceLabel(voice),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                      onChanged: (value) {
                        if (value == null || value == '__system_default__') {
                          setState(
                            () => _draft = _draft.copyWith(
                              clearSelectedVoice: true,
                            ),
                          );
                        } else {
                          final picked = _deviceVoices.firstWhere(
                            (v) => _voiceKey(v) == value,
                          );
                          setState(
                            () => _draft = _draft.copyWith(
                              selectedVoice: picked,
                            ),
                          );
                        }
                      },
                    ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const Expanded(child: Text('Speech speed')),
                      Text(
                        '${_draft.speechSpeed.toStringAsFixed(2)}×',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                  Slider(
                    value: _draft.speechSpeed,
                    min: 0.80,
                    max: 1.80,
                    divisions: 20,
                    label: '${_draft.speechSpeed.toStringAsFixed(2)}×',
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(
                        speechSpeed: JarvisSettings.quantizeSpeed(value),
                      ),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Jarvis wake word'),
                    subtitle: const Text('Listen for "Jarvis" while app is open'),
                    value: _draft.wakeWordEnabled,
                    onChanged: (enabled) => setState(
                      () => _draft = _draft.copyWith(wakeWordEnabled: enabled),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('UI sound effects'),
                    subtitle: const Text('Play subtle chimes on wake & send'),
                    value: _draft.uiSoundsEnabled,
                    onChanged: (enabled) => setState(
                      () => _draft = _draft.copyWith(uiSoundsEnabled: enabled),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _SectionHeader(
                title: 'APPEARANCE & ABOUT',
                color: colors.primary,
              ),
              _SettingsCard(
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Dark mode'),
                    subtitle: const Text('Switch between dark and light theme'),
                    value: _draft.darkMode,
                    onChanged: (value) => setState(
                      () => _draft = _draft.copyWith(darkMode: value),
                    ),
                  ),
                  const Divider(height: 24),
                  Row(
                    children: [
                      Image.asset(
                        _draft.darkMode
                            ? 'assets/jarvis-wordmark-dark.png'
                            : 'assets/jarvis-wordmark.png',
                        width: 110,
                        height: 44,
                        fit: BoxFit.contain,
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Text(
                          'Created by Abhinav\nType a prompt or tap the mic. Say "stop" or tap Stop to interrupt anytime.',
                          style: TextStyle(fontSize: 11, height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _saving ? null : _saveAndClose,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Text(_saving ? 'SAVING SETTINGS...' : 'SAVE SETTINGS'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.color});

  final String title;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 10,
          letterSpacing: 1.6,
          fontWeight: FontWeight.bold,
          color: color,
        ),
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerHighest.withValues(alpha: 0.32),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: colors.outlineVariant.withValues(alpha: 0.4),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}
