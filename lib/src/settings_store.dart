import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

enum ReplyMode { voice, text, both }

enum SpeechEngine { normal, device, elevenLabs }

enum UiSound { wake, sent, received }

enum AiProvider { custom, openAI, gemini, claude }

const String defaultJarvisSystemPrompt =
    'You are Jarvis, an AI assistant developed by Abhinav. Keep every answer clear, direct, and under 25 words.';

const String defaultCustomEndpoint = 'http://localhost:11434/api/chat';
const String defaultCustomModel = 'llama3.2:1b';

extension ProviderName on AiProvider {
  String get label => switch (this) {
        AiProvider.custom => 'Custom API / Ollama',
        AiProvider.openAI => 'OpenAI',
        AiProvider.gemini => 'Gemini',
        AiProvider.claude => 'Claude',
      };
}

extension SpeechEngineName on SpeechEngine {
  String get label => switch (this) {
        SpeechEngine.normal => 'Edge TTS (Natural · Auto Fallback)',
        SpeechEngine.device => 'Device TTS (Instant · Offline)',
        SpeechEngine.elevenLabs => 'ElevenLabs (Auto Fallback)',
      };
}

class JarvisSettings {
  const JarvisSettings({
    this.darkMode = true,
    this.replyMode = ReplyMode.both,
    this.provider = AiProvider.custom,
    this.customEndpoint = defaultCustomEndpoint,
    this.customModel = defaultCustomModel,
    this.systemPrompt = defaultJarvisSystemPrompt,
    this.maxTokens = 220,
    this.streamResponses = true,
    this.speakWhileStreaming = true,
    this.fastOllamaMode = true,
    this.voiceMuted = false,
    this.speechEngine = SpeechEngine.normal,
    this.speechSpeed = 1.15,
    this.selectedVoice,
    this.wakeWordEnabled = false,
    this.uiSoundsEnabled = true,
  });

  final bool darkMode;
  final ReplyMode replyMode;
  final AiProvider provider;
  final String customEndpoint;
  final String customModel;
  final String systemPrompt;
  final int maxTokens;
  final bool streamResponses;
  final bool speakWhileStreaming;
  final bool fastOllamaMode;
  final bool voiceMuted;
  final SpeechEngine speechEngine;
  final double speechSpeed;
  final Map<String, String>? selectedVoice;
  final bool wakeWordEnabled;
  final bool uiSoundsEnabled;

  JarvisSettings copyWith({
    bool? darkMode,
    ReplyMode? replyMode,
    AiProvider? provider,
    String? customEndpoint,
    String? customModel,
    String? systemPrompt,
    int? maxTokens,
    bool? streamResponses,
    bool? speakWhileStreaming,
    bool? fastOllamaMode,
    bool? voiceMuted,
    SpeechEngine? speechEngine,
    double? speechSpeed,
    Map<String, String>? selectedVoice,
    bool clearSelectedVoice = false,
    bool? wakeWordEnabled,
    bool? uiSoundsEnabled,
  }) {
    return JarvisSettings(
      darkMode: darkMode ?? this.darkMode,
      replyMode: replyMode ?? this.replyMode,
      provider: provider ?? this.provider,
      customEndpoint: customEndpoint ?? this.customEndpoint,
      customModel: customModel ?? this.customModel,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      maxTokens: maxTokens ?? this.maxTokens,
      streamResponses: streamResponses ?? this.streamResponses,
      speakWhileStreaming: speakWhileStreaming ?? this.speakWhileStreaming,
      fastOllamaMode: fastOllamaMode ?? this.fastOllamaMode,
      voiceMuted: voiceMuted ?? this.voiceMuted,
      speechEngine: speechEngine ?? this.speechEngine,
      speechSpeed: speechSpeed ?? this.speechSpeed,
      selectedVoice:
          clearSelectedVoice ? null : (selectedVoice ?? this.selectedVoice),
      wakeWordEnabled: wakeWordEnabled ?? this.wakeWordEnabled,
      uiSoundsEnabled: uiSoundsEnabled ?? this.uiSoundsEnabled,
    );
  }

  static double quantizeSpeed(double speed) =>
      (0.80 + ((speed - 0.80) / 0.05).round() * 0.05)
          .clamp(0.80, 1.80)
          .toDouble();
}

/// Fault-tolerant persistent settings wrapper backed by [FlutterSecureStorage]
/// with an in-memory fallback so reads/writes never throw.
class SettingsStore {
  SettingsStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  final Map<String, String> _memory = {};

  Future<String?> read(String key) async {
    try {
      final value = await _storage.read(key: key);
      if (value != null) {
        _memory[key] = value;
      }
      return value ?? _memory[key];
    } catch (_) {
      return _memory[key];
    }
  }

  Future<void> write(String key, String value) async {
    _memory[key] = value;
    try {
      await _storage.write(key: key, value: value);
    } catch (_) {
      // Keep in-memory fallback if platform keystore is unavailable.
    }
  }

  Future<void> delete(String key) async {
    _memory.remove(key);
    try {
      await _storage.delete(key: key);
    } catch (_) {
      // Ignore storage deletion errors.
    }
  }

  Future<String> readApiKey(AiProvider provider) async =>
      (await read('api_key_${provider.name}'))?.trim() ?? '';

  Future<void> writeApiKey(AiProvider provider, String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await delete('api_key_${provider.name}');
    } else {
      await write('api_key_${provider.name}', trimmed);
    }
  }

  Future<String> readElevenLabsKey() async =>
      (await read('elevenlabs_api_key'))?.trim() ?? '';

  Future<void> writeElevenLabsKey(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await delete('elevenlabs_api_key');
    } else {
      await write('elevenlabs_api_key', trimmed);
    }
  }

  Future<JarvisSettings> loadSettings() async {
    final darkRaw = await read('dark_mode');
    final replyModeRaw = await read('reply_mode');
    final providerRaw = await read('selected_provider');
    final endpointRaw = await read('custom_endpoint');
    final modelRaw = await read('custom_model');
    final promptRaw = await read('system_prompt');
    final maxTokensRaw = await read('max_tokens');
    final streamRaw = await read('stream_responses');
    final speakStreamRaw = await read('speak_while_streaming');
    final fastOllamaRaw = await read('fast_ollama_mode');
    final voiceMutedRaw = await read('voice_muted');
    final engineRaw = await read('speech_engine');
    final speedRaw = await read('speech_speed');
    final voiceRaw = await read('tts_voice');
    final wakeRaw = await read('wake_word_enabled');
    final uiSoundsRaw = await read('ui_sounds_enabled');

    Map<String, String>? selectedVoice;
    if (voiceRaw != null && voiceRaw.isNotEmpty) {
      try {
        selectedVoice = Map<String, String>.from(jsonDecode(voiceRaw));
      } catch (_) {
        await delete('tts_voice');
      }
    }

    final provider = AiProvider.values.firstWhere(
      (p) => p.name == providerRaw,
      orElse: () => AiProvider.custom,
    );
    final replyMode = ReplyMode.values.firstWhere(
      (m) => m.name == replyModeRaw,
      orElse: () => ReplyMode.both,
    );
    final engine = SpeechEngine.values.firstWhere(
      (e) => e.name == engineRaw,
      orElse: () => SpeechEngine.normal,
    );

    final speed = double.tryParse(speedRaw ?? '') ?? 1.15;
    final maxTokens = (int.tryParse(maxTokensRaw ?? '') ?? 220).clamp(40, 2000);

    return JarvisSettings(
      darkMode: darkRaw == null ? true : darkRaw == 'true',
      replyMode: replyMode,
      provider: provider,
      customEndpoint: (endpointRaw == null || endpointRaw.trim().isEmpty)
          ? defaultCustomEndpoint
          : endpointRaw.trim(),
      customModel: (modelRaw == null || modelRaw.trim().isEmpty)
          ? defaultCustomModel
          : modelRaw.trim(),
      systemPrompt: (promptRaw == null || promptRaw.trim().isEmpty)
          ? defaultJarvisSystemPrompt
          : promptRaw.trim(),
      maxTokens: maxTokens,
      streamResponses: streamRaw == null ? true : streamRaw == 'true',
      speakWhileStreaming:
          speakStreamRaw == null ? true : speakStreamRaw == 'true',
      fastOllamaMode: fastOllamaRaw == null ? true : fastOllamaRaw == 'true',
      voiceMuted: voiceMutedRaw == 'true',
      speechEngine: engine,
      speechSpeed: JarvisSettings.quantizeSpeed(speed),
      selectedVoice: selectedVoice,
      wakeWordEnabled: wakeRaw == 'true',
      uiSoundsEnabled: uiSoundsRaw == null ? true : uiSoundsRaw == 'true',
    );
  }

  Future<void> saveSettings(JarvisSettings settings) async {
    await write('dark_mode', settings.darkMode.toString());
    await write('reply_mode', settings.replyMode.name);
    await write('selected_provider', settings.provider.name);
    await write('custom_endpoint', settings.customEndpoint.trim());
    await write('custom_model', settings.customModel.trim());
    await write('system_prompt', settings.systemPrompt.trim());
    await write('max_tokens', settings.maxTokens.toString());
    await write('stream_responses', settings.streamResponses.toString());
    await write(
        'speak_while_streaming', settings.speakWhileStreaming.toString());
    await write('fast_ollama_mode', settings.fastOllamaMode.toString());
    await write('voice_muted', settings.voiceMuted.toString());
    await write('speech_engine', settings.speechEngine.name);
    await write('speech_speed', settings.speechSpeed.toStringAsFixed(2));
    if (settings.selectedVoice == null) {
      await delete('tts_voice');
    } else {
      await write('tts_voice', jsonEncode(settings.selectedVoice));
    }
    await write('wake_word_enabled', settings.wakeWordEnabled.toString());
    await write('ui_sounds_enabled', settings.uiSoundsEnabled.toString());
  }
}
