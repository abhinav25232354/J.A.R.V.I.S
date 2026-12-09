import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'src/edge_voice_stub.dart'
    if (dart.library.io) 'src/edge_voice_native.dart' as edge_voice;

void main() => runApp(const JarvisApp());

enum ReplyMode { voice, text, both }

enum AiProvider { openAI, gemini, claude, custom }

const _jarvisSystemPrompt =
    'You are Jarvis, an AI assistant in a program developed by Abhinav.';

extension ProviderName on AiProvider {
  String get label => switch (this) {
        AiProvider.openAI => 'OpenAI',
        AiProvider.gemini => 'Gemini',
        AiProvider.claude => 'Claude',
        AiProvider.custom => 'Custom API',
      };
}

class JarvisApp extends StatefulWidget {
  const JarvisApp({super.key});
  @override
  State<JarvisApp> createState() => _JarvisAppState();
}

class _JarvisAppState extends State<JarvisApp> {
  bool _dark = true;

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        themeMode: _dark ? ThemeMode.dark : ThemeMode.light,
        theme: ThemeData(
            fontFamily: 'monospace',
            colorScheme: const ColorScheme.light(
              primary: Color(0xff52686b),
              secondary: Color(0xff82989a),
              surface: Color(0xfff7f8f7),
            ),
            useMaterial3: true),
        darkTheme: ThemeData(
            fontFamily: 'monospace',
            colorScheme: const ColorScheme.dark(
              primary: Color(0xffa8c5c7),
              secondary: Color(0xff6f9194),
              surface: Color(0xff101314),
            ),
            useMaterial3: true),
        home: HomePage(
            dark: _dark, onTheme: (value) => setState(() => _dark = value)),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.dark, required this.onTheme});
  final bool dark;
  final ValueChanged<bool> onTheme;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with SingleTickerProviderStateMixin {
  final _storage = FlutterSecureStorage();
  final _prompt = TextEditingController();
  final _speech = stt.SpeechToText();
  final _player = AudioPlayer();
  final _webTts = FlutterTts();
  late final _spin =
      AnimationController(vsync: this, duration: const Duration(seconds: 12))
        ..repeat();

  ReplyMode _mode = ReplyMode.both;
  AiProvider _provider = AiProvider.openAI;
  String _customEndpoint = '', _customModel = '';
  Map<String, String>? _selectedVoice;
  String _reply = '', _status = 'READY', _errorCode = '';
  bool _busy = false, _listening = false, _showPrompt = false;
  int _answerId = 0;
  http.Client? _requestClient;
  Timer? _statusTimer, _voicePauseTimer;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final providerName = await _storage.read(key: 'selected_provider');
    final matches = AiProvider.values.where((p) => p.name == providerName);
    final provider = matches.isEmpty ? null : matches.first;
    final endpoint = await _storage.read(key: 'custom_endpoint') ?? '';
    final model = await _storage.read(key: 'custom_model') ?? '';
    final savedVoice = await _storage.read(key: 'tts_voice');
    Map<String, String>? selectedVoice;
    if (savedVoice != null) {
      try {
        selectedVoice = Map<String, String>.from(jsonDecode(savedVoice));
      } catch (_) {
        await _storage.delete(key: 'tts_voice');
      }
    }
    if (mounted)
      setState(() {
        if (provider != null) _provider = provider;
        _customEndpoint = endpoint;
        _customModel = model;
        _selectedVoice = selectedVoice;
      });
  }

  Map<String, String>? _normalizeVoice(dynamic voice) {
    if (voice is! Map) return null;
    final normalized = <String, String>{};
    for (final key in ['name', 'locale', 'identifier', 'quality']) {
      final value = voice[key]?.toString();
      if (value != null && value.isNotEmpty) normalized[key] = value;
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

  Future<void> _voiceDialog() async {
    List<Map<String, String>> voices = [];
    String? loadError;
    try {
      final available = await _webTts.getVoices;
      if (available is List) {
        final unique = <String, Map<String, String>>{};
        for (final voice in available) {
          final normalized = _normalizeVoice(voice);
          if (normalized != null) unique[_voiceKey(normalized)] = normalized;
        }
        voices = unique.values.toList()
          ..sort((a, b) => _voiceLabel(a).compareTo(_voiceLabel(b)));
      }
    } catch (_) {
      loadError = 'Could not read the voices available on this device.';
    }
    if (!mounted) return;

    final currentVoice = _selectedVoice;
    var selectedKey =
        currentVoice == null ? '__system_default__' : _voiceKey(currentVoice);
    if (selectedKey != '__system_default__' &&
        !voices.any((voice) => _voiceKey(voice) == selectedKey)) {
      selectedKey = '__system_default__';
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: const Text('Speech voice'),
          content: loadError != null
              ? Text(loadError)
              : voices.isEmpty
                  ? const Text('No installed voices were found on this device.')
                  : DropdownButtonFormField<String>(
                      initialValue: selectedKey,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'VOICE',
                        isDense: true,
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: '__system_default__',
                          child: Text('System default'),
                        ),
                        ...voices.map((voice) => DropdownMenuItem(
                              value: _voiceKey(voice),
                              child: Text(
                                _voiceLabel(voice),
                                overflow: TextOverflow.ellipsis,
                              ),
                            )),
                      ],
                      onChanged: (value) {
                        if (value != null) refresh(() => selectedKey = value);
                      },
                    ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('CANCEL'),
            ),
            if (loadError == null && voices.isNotEmpty)
              FilledButton(
                onPressed: () async {
                  final voice = selectedKey == '__system_default__'
                      ? null
                      : voices
                          .firstWhere((item) => _voiceKey(item) == selectedKey);
                  try {
                    if (voice == null) {
                      await _storage.delete(key: 'tts_voice');
                    } else {
                      await _webTts.setVoice(voice);
                      await _storage.write(
                          key: 'tts_voice', value: jsonEncode(voice));
                    }
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                    if (mounted) setState(() => _selectedVoice = voice);
                  } catch (_) {
                    if (dialogContext.mounted) {
                      ScaffoldMessenger.of(dialogContext).showSnackBar(
                        const SnackBar(
                            content: Text('Could not apply that voice.')),
                      );
                    }
                  }
                },
                child: const Text('SAVE'),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _apiKeyDialog() async {
    var selected = _provider;
    final keyField = TextEditingController(
      text: await _storage.read(key: 'api_key_${selected.name}') ?? '',
    );
    final endpointField = TextEditingController(text: _customEndpoint);
    final modelField = TextEditingController(text: _customModel);
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 410),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('CONNECTION',
                        style: TextStyle(fontSize: 10, letterSpacing: 1.5)),
                    const SizedBox(height: 16),
                    InputDecorator(
                      decoration: const InputDecoration(
                          labelText: 'PROVIDER', isDense: true),
                      child: DropdownButtonHideUnderline(
                          child: DropdownButton<AiProvider>(
                        value: selected,
                        isExpanded: true,
                        items: AiProvider.values
                            .map((provider) => DropdownMenuItem(
                                value: provider, child: Text(provider.label)))
                            .toList(),
                        onChanged: (provider) async {
                          if (provider == null) return;
                          await _storage.write(
                              key: 'api_key_${selected.name}',
                              value: keyField.text.trim());
                          selected = provider;
                          keyField.text = await _storage.read(
                                  key: 'api_key_${selected.name}') ??
                              '';
                          refresh(() {});
                        },
                      )),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: keyField,
                      obscureText: true,
                      autocorrect: false,
                      decoration: const InputDecoration(
                          labelText: 'API key',
                          hintText: 'Paste your key',
                          prefixIcon: Icon(Icons.key_rounded)),
                    ),
                    if (selected == AiProvider.custom) ...[
                      const SizedBox(height: 10),
                      TextField(
                          controller: endpointField,
                          keyboardType: TextInputType.url,
                          decoration: const InputDecoration(
                              labelText: 'Chat completions URL',
                              hintText: 'https://.../v1/chat/completions')),
                      const SizedBox(height: 10),
                      TextField(
                          controller: modelField,
                          decoration:
                              const InputDecoration(labelText: 'Model ID')),
                    ],
                    const SizedBox(height: 18),
                    Row(children: [
                      const Spacer(),
                      TextButton(
                          onPressed: () => Navigator.pop(dialogContext),
                          child: const Text('CANCEL')),
                      const SizedBox(width: 8),
                      FilledButton(
                          onPressed: () async {
                            await _storage.write(
                                key: 'api_key_${selected.name}',
                                value: keyField.text.trim());
                            await _storage.write(
                                key: 'selected_provider', value: selected.name);
                            await _storage.write(
                                key: 'custom_endpoint',
                                value: endpointField.text.trim());
                            await _storage.write(
                                key: 'custom_model',
                                value: modelField.text.trim());
                            if (dialogContext.mounted)
                              Navigator.pop(dialogContext);
                            if (mounted)
                              setState(() {
                                _provider = selected;
                                _customEndpoint = endpointField.text.trim();
                                _customModel = modelField.text.trim();
                                _status = 'SAVED SECURELY';
                              });
                          },
                          child: const Text('SAVE KEY')),
                    ]),
                  ]),
            ),
          ),
        ),
      ),
    );
    keyField.dispose();
    endpointField.dispose();
    modelField.dispose();
  }

  Future<void> _aboutDialog() async {
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Image.asset(
                  widget.dark
                      ? 'assets/jarvis-wordmark-dark.png'
                      : 'assets/jarvis-wordmark.png',
                  width: 170,
                  height: 82,
                  fit: BoxFit.contain),
              const Text('Created by Abhinav', style: TextStyle(fontSize: 11)),
              const SizedBox(height: 16),
              const Text(
                'Add an API key in Settings, choose Voice, Text, or Both, then type a prompt or tap the microphone. Tap Stop or say “stop” to interrupt.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, height: 1.6),
              ),
              const SizedBox(height: 12),
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('DONE')),
            ]),
          ),
        ),
      ),
    );
  }

  Future<void> _errorCodesDialog() async {
    const codes = <(String, String)>[
      ('E-TIMEOUT', 'The request took too long to complete.'),
      ('E-CONFIG', 'The custom API URL or model settings are invalid.'),
      ('E-AUTH', 'The API key was rejected or lacks permission.'),
      ('E-RATE', 'The provider rate limit or usage quota was reached.'),
      ('E-REQUEST', 'The provider rejected the request format or parameters.'),
      ('E-SERVICE', 'The provider service encountered an error.'),
      ('E-NETWORK', 'The app could not reach the API endpoint.'),
      (
        'E-UNKNOWN',
        'An unexpected error occurred; check app logs for details.'
      ),
    ];
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Error codes'),
        content: SingleChildScrollView(
          child: Table(
            columnWidths: const {
              0: IntrinsicColumnWidth(),
              1: FlexColumnWidth()
            },
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: [
              for (final (code, meaning) in codes)
                TableRow(children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 16, bottom: 12),
                    child: Text(code,
                        style: const TextStyle(
                            fontSize: 10, fontWeight: FontWeight.bold)),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(meaning, style: const TextStyle(fontSize: 12)),
                  ),
                ]),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('DONE')),
        ],
      ),
    );
  }

  Future<String> _askProvider(String question, String key, AiProvider provider,
      http.Client client) async {
    late Uri uri;
    late Map<String, String> headers;
    late Map<String, Object?> body;
    switch (provider) {
      case AiProvider.openAI:
        uri = Uri.parse('https://api.openai.com/v1/chat/completions');
        headers = {
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json'
        };
        body = {
          'model': 'gpt-4o-mini',
          'max_tokens': 1200,
          'messages': [
            {'role': 'system', 'content': _jarvisSystemPrompt},
            {'role': 'user', 'content': question}
          ]
        };
        break;
      case AiProvider.gemini:
        uri = Uri.parse(
            'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash:generateContent');
        headers = {'x-goog-api-key': key, 'Content-Type': 'application/json'};
        body = {
          'generationConfig': {'maxOutputTokens': 1200},
          'systemInstruction': {
            'parts': [
              {'text': _jarvisSystemPrompt}
            ]
          },
          'contents': [
            {
              'parts': [
                {'text': question}
              ]
            }
          ]
        };
        break;
      case AiProvider.claude:
        uri = Uri.parse('https://api.anthropic.com/v1/messages');
        headers = {
          'x-api-key': key,
          'anthropic-version': '2023-06-01',
          'Content-Type': 'application/json'
        };
        body = {
          'model': 'claude-sonnet-4-6',
          'max_tokens': 1200,
          'system': _jarvisSystemPrompt,
          'messages': [
            {'role': 'user', 'content': question}
          ]
        };
        break;
      case AiProvider.custom:
        uri = Uri.tryParse(_customEndpoint) ?? Uri();
        if (!uri.hasScheme || uri.host.isEmpty || _customModel.isEmpty) {
          throw const FormatException(
              'Set a valid custom API URL and model in the API settings.');
        }
        headers = {
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json'
        };
        body = {
          'model': _customModel,
          'max_tokens': 1200,
          'messages': [
            {'role': 'system', 'content': _jarvisSystemPrompt},
            {'role': 'user', 'content': question}
          ]
        };
        break;
    }

    final response = await client
        .post(uri, headers: headers, body: jsonEncode(body))
        .timeout(const Duration(seconds: 90));
    final data = jsonDecode(response.body);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message =
          data is Map ? (data['error']?['message'] ?? data['message']) : null;
      throw Exception(
          message?.toString() ?? 'API error ${response.statusCode}');
    }
    switch (provider) {
      case AiProvider.openAI:
      case AiProvider.custom:
        return (data['choices'][0]['message']['content'] as String).trim();
      case AiProvider.gemini:
        return (data['candidates'][0]['content']['parts'] as List)
            .map((part) => part['text'] ?? '')
            .join()
            .trim();
      case AiProvider.claude:
        return (data['content'] as List)
            .where((part) => part['type'] == 'text')
            .map((part) => part['text'] ?? '')
            .join()
            .trim();
    }
  }

  Future<void> _send([String? voicePrompt]) async {
    final question = (voicePrompt ?? _prompt.text).trim();
    if (question.isEmpty || _busy) return;
    final key = await _storage.read(key: 'api_key_${_provider.name}');
    if (key == null || key.isEmpty) {
      await _apiKeyDialog();
      return;
    }
    _prompt.clear();
    final provider = _provider;
    final client = http.Client();
    final answerId = ++_answerId;
    _requestClient = client;
    setState(() {
      _busy = true;
      _reply = '';
      _errorCode = '';
      _status = 'THINKING';
    });
    try {
      final answer = await _askProvider(question, key, provider, client);
      if (answerId != _answerId) return;
      if (!mounted) return;
      setState(() {
        _reply = answer;
        _errorCode = '';
        _status = 'ONLINE';
      });
      if (_mode != ReplyMode.text) await _speak(answer, answerId);
    } catch (error) {
      if (answerId == _answerId && mounted) {
        setState(() {
          _reply = 'A little hiccup occurred.\nPlease try again.';
          _errorCode = _diagnosticCode(error);
          _status = 'CONNECTION ISSUE';
        });
      }
    } finally {
      client.close();
      if (identical(_requestClient, client)) _requestClient = null;
      if (answerId == _answerId && mounted) setState(() => _busy = false);
    }
  }

  String _diagnosticCode(Object error) {
    final details = error.toString().toLowerCase();
    if (error is TimeoutException || details.contains('timed out')) {
      return 'E-TIMEOUT';
    }
    if (error is FormatException) return 'E-CONFIG';
    if (details.contains('api error 401') ||
        details.contains('api error 403')) {
      return 'E-AUTH';
    }
    if (details.contains('api error 429')) return 'E-RATE';
    if (details.contains('api error 400')) return 'E-REQUEST';
    if (details.contains('api error 5')) return 'E-SERVICE';
    if (details.contains('socketexception') ||
        details.contains('failed host lookup') ||
        details.contains('network is unreachable')) {
      return 'E-NETWORK';
    }
    if (error is http.ClientException) return 'E-NETWORK';
    return 'E-UNKNOWN';
  }

  Future<void> _speak(String text, int answerId) async {
    try {
      if (kIsWeb ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS) {
        final voice = _selectedVoice;
        await _webTts.setLanguage(voice?['locale'] ?? 'en-US');
        if (voice != null) {
          await _webTts.setVoice(voice);
        }
        if (answerId == _answerId) await _webTts.speak(text);
      } else {
        final bytes = await edge_voice.synthesize(text);
        if (answerId == _answerId) await _player.play(BytesSource(bytes));
      }
    } catch (_) {
      if (answerId == _answerId && mounted)
        setState(() => _status = 'VOICE UNAVAILABLE');
    }
  }

  Future<void> _interruptAnswer() async {
    ++_answerId;
    _statusTimer?.cancel();
    _requestClient?.close();
    _requestClient = null;
    await _player.stop();
    await _webTts.stop();
    if (mounted)
      setState(() {
        _busy = false;
        _status = 'INTERRUPTED';
      });
    _statusTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _status == 'INTERRUPTED') {
        setState(() => _status = _listening ? 'LISTENING' : 'READY');
      }
    });
  }

  bool _isStopCommand(String phrase) {
    final normalized = phrase
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z ]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return RegExp(
            r'^(jarvis\s+)?(stop|stop speaking|interrupt|cancel|be quiet|quiet)$')
        .hasMatch(normalized);
  }

  void _sendRecognizedWords(String words) {
    if (_busy) {
      _interruptAnswer().then((_) => _send(words));
    } else {
      _send(words);
    }
  }

  Future<void> _toggleMic() async {
    if (_listening) {
      _voicePauseTimer?.cancel();
      final words = _prompt.text.trim();
      if (mounted) {
        setState(() {
          _listening = false;
          _status = 'READY';
        });
      }
      await _speech.stop();
      if (words.isNotEmpty) _sendRecognizedWords(words);
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final available = await _speech.initialize(
      onStatus: (status) {
        if (status == 'done' && mounted && _listening) {
          _voicePauseTimer?.cancel();
          final words = _prompt.text.trim();
          setState(() {
            _listening = false;
            if (_status == 'LISTENING') _status = 'READY';
          });
          if (words.isNotEmpty) _sendRecognizedWords(words);
        }
      },
      onError: (_) {
        _voicePauseTimer?.cancel();
        if (mounted)
          setState(() {
            _listening = false;
            _status = 'MICROPHONE UNAVAILABLE';
          });
      },
    );
    if (!available) {
      setState(() => _status = 'MICROPHONE UNAVAILABLE');
      return;
    }
    setState(() {
      _listening = true;
      _showPrompt = true;
      _status = 'LISTENING';
    });
    await _speech.listen(
        onResult: (result) {
          if (!_listening) return;
          final words = result.recognizedWords;
          if (words.trim().isEmpty) return;
          if (mounted) setState(() => _prompt.text = words);
          if (_isStopCommand(words)) {
            _voicePauseTimer?.cancel();
            if (mounted) setState(() => _listening = false);
            _speech.stop();
            _interruptAnswer();
            return;
          }
          if (!result.finalResult) {
            _voicePauseTimer?.cancel();
            _voicePauseTimer = Timer(const Duration(seconds: 2), () {
              if (!mounted || !_listening) return;
              final phrase = _prompt.text.trim();
              setState(() {
                _listening = false;
                _status = 'READY';
              });
              _speech.stop();
              if (phrase.isNotEmpty) _sendRecognizedWords(phrase);
            });
            return;
          }
          _voicePauseTimer?.cancel();
          if (mounted) setState(() => _listening = false);
          _sendRecognizedWords(words);
        },
        localeId: 'en_US',
        listenOptions: stt.SpeechListenOptions(
          partialResults: true,
          cancelOnError: false,
          listenMode: stt.ListenMode.dictation,
          pauseFor: const Duration(seconds: 8),
          listenFor: const Duration(minutes: 2),
        ));
  }

  @override
  void dispose() {
    _spin.dispose();
    _statusTimer?.cancel();
    _voicePauseTimer?.cancel();
    _prompt.dispose();
    _player.dispose();
    _speech.cancel();
    _requestClient?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
        body: SafeArea(child: LayoutBuilder(builder: (context, viewport) {
      final horizontal = viewport.maxWidth > 700 ? 32.0 : 18.0;
      final reactorSize = math
          .min(
              310.0,
              math.min(
                  viewport.maxWidth - horizontal * 2, viewport.maxHeight * .54))
          .toDouble();
      return Center(
          child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: EdgeInsets.fromLTRB(horizontal, 8, horizontal, 12),
          child: Column(children: [
            Row(children: [
              Image.asset(
                  widget.dark
                      ? 'assets/jarvis-wordmark-dark.png'
                      : 'assets/jarvis-wordmark.png',
                  width: 108,
                  height: 44,
                  fit: BoxFit.contain),
              const Spacer(),
              PopupMenuButton<ReplyMode>(
                tooltip: 'Reply style',
                initialValue: _mode,
                onSelected: (value) => setState(() => _mode = value),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: ReplyMode.voice, child: Text('VOICE')),
                  PopupMenuItem(value: ReplyMode.text, child: Text('TEXT')),
                  PopupMenuItem(value: ReplyMode.both, child: Text('BOTH')),
                ],
                child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(Icons.graphic_eq_rounded,
                        size: 19, color: colors.onSurfaceVariant)),
              ),
              PopupMenuButton<String>(
                tooltip: 'Settings and about',
                onSelected: (selection) {
                  if (selection == 'connection') _apiKeyDialog();
                  if (selection == 'voice') _voiceDialog();
                  if (selection == 'errors') _errorCodesDialog();
                  if (selection == 'about') _aboutDialog();
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                      value: 'connection', child: Text('API settings')),
                  if (kIsWeb ||
                      defaultTargetPlatform == TargetPlatform.iOS ||
                      defaultTargetPlatform == TargetPlatform.macOS)
                    const PopupMenuItem(
                        value: 'voice', child: Text('Speech voice')),
                  const PopupMenuItem(
                      value: 'errors', child: Text('Error codes')),
                  const PopupMenuItem(value: 'about', child: Text('About')),
                ],
                child: const Padding(
                  padding: EdgeInsets.all(10),
                  child: Icon(Icons.more_horiz, size: 20),
                ),
              ),
              IconButton(
                  tooltip: widget.dark ? 'Light mode' : 'Dark mode',
                  onPressed: () => widget.onTheme(!widget.dark),
                  icon: Icon(
                      widget.dark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      size: 19)),
            ]),
            Expanded(
                child: Center(
                    child: SizedBox(
                        width: reactorSize,
                        height: reactorSize,
                        child: Stack(alignment: Alignment.center, children: [
                          Positioned.fill(
                              child: AnimatedBuilder(
                                  animation: _spin,
                                  builder: (_, __) => CustomPaint(
                                        painter: ReactorPainter(
                                            angle: _spin.value * math.pi * 2,
                                            color: colors.primary,
                                            secondary: colors.secondary),
                                      ))),
                        ])))),
            Align(
                alignment: Alignment.centerLeft,
                child: Text(_status,
                    style: TextStyle(
                        letterSpacing: 1.4,
                        fontSize: 9,
                        color: colors.onSurfaceVariant))),
            if (_busy || (_reply.isNotEmpty && _mode != ReplyMode.voice))
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: SizedBox(
                  width: double.infinity,
                  height: math.min(220.0, viewport.maxHeight * .3),
                  child: ShaderMask(
                    blendMode: BlendMode.dstIn,
                    shaderCallback: (bounds) => const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Colors.white],
                      stops: [0, 1],
                    ).createShader(bounds),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: _busy
                            ? SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.5,
                                  color: colors.onSurfaceVariant,
                                ),
                              )
                            : SingleChildScrollView(
                                reverse: true,
                                child: SizedBox(
                                  width: double.infinity,
                                  child: _errorCode.isEmpty
                                      ? Text(
                                          _reply,
                                          textAlign: TextAlign.left,
                                          style: TextStyle(
                                            fontSize: 14,
                                            height: 1.45,
                                            color: colors.onSurface,
                                          ),
                                        )
                                      : Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              _reply,
                                              textAlign: TextAlign.left,
                                              style: TextStyle(
                                                fontSize: 14,
                                                height: 1.45,
                                                color: colors.onSurface,
                                              ),
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              _errorCode,
                                              style: TextStyle(
                                                fontSize: 8,
                                                letterSpacing: 1,
                                                color: colors.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                ),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            if (_showPrompt)
              Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(children: [
                    Expanded(
                        child: TextField(
                      controller: _prompt,
                      autofocus: false,
                      maxLines: 1,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      onTapOutside: (_) =>
                          FocusManager.instance.primaryFocus?.unfocus(),
                      decoration: InputDecoration(
                          hintText: 'Message...',
                          filled: true,
                          isDense: true,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                              borderSide: BorderSide.none),
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 12)),
                    )),
                    IconButton(
                        onPressed: _busy ? null : () => _send(),
                        tooltip: 'Send',
                        icon: Icon(_busy
                            ? Icons.hourglass_top
                            : Icons.arrow_upward_rounded)),
                  ])),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              IconButton(
                  tooltip: _showPrompt ? 'Hide prompt' : 'Show prompt',
                  onPressed: () => setState(() => _showPrompt = !_showPrompt),
                  icon: Icon(
                      _showPrompt
                          ? Icons.keyboard_hide_outlined
                          : Icons.edit_outlined,
                      size: 19)),
              IconButton(
                  tooltip: 'Interrupt answer',
                  onPressed: _interruptAnswer,
                  icon: const Icon(Icons.stop_rounded, size: 19)),
              const SizedBox(width: 6),
              IconButton.filledTonal(
                  tooltip: _listening ? 'Stop listening' : 'Voice command',
                  onPressed: _toggleMic,
                  icon: Icon(_listening ? Icons.mic : Icons.mic_none_rounded,
                      size: 19)),
            ]),
          ]),
        ),
      ));
    })));
  }
}

class ReactorPainter extends CustomPainter {
  ReactorPainter(
      {required this.angle, required this.color, required this.secondary});
  final double angle;
  final Color color, secondary;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide * .43;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = color.withValues(alpha: .42);
    canvas.drawCircle(center, radius, ring);
    canvas.drawCircle(
        center, radius * .52, ring..color = secondary.withValues(alpha: .28));
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(angle);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawArc(Rect.fromCircle(center: Offset.zero, radius: radius * .78),
        0, math.pi * .68, false, arc);
    canvas.restore();
    canvas.drawCircle(center, radius * .075, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant ReactorPainter old) =>
      old.angle != angle || old.color != color || old.secondary != secondary;
}
