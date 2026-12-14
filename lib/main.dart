import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

import 'src/ai_client.dart';
import 'src/settings_page.dart';
import 'src/settings_store.dart';
import 'src/speech_pipeline.dart';

void main() => runApp(const JarvisApp());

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
      useMaterial3: true,
    ),
    darkTheme: ThemeData(
      fontFamily: 'monospace',
      colorScheme: const ColorScheme.dark(
        primary: Color(0xffa8c5c7),
        secondary: Color(0xff6f9194),
        surface: Color(0xff101314),
      ),
      useMaterial3: true,
    ),
    home: HomePage(
      dark: _dark,
      onTheme: (value) => setState(() => _dark = value),
    ),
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
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final SettingsStore _store = SettingsStore();
  final AiClient _aiClient = AiClient();
  final TextEditingController _prompt = TextEditingController();
  final stt.SpeechToText _speech = stt.SpeechToText();
  final AudioPlayer _player = AudioPlayer();
  final AudioPlayer _soundPlayer = AudioPlayer();
  final FlutterTts _deviceTts = FlutterTts();

  late final SpeechPipeline _speechPipeline = SpeechPipeline(
    player: _player,
    deviceTts: _deviceTts,
  );
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
  )..repeat();

  JarvisSettings _settings = const JarvisSettings();
  String _reply = '';
  String _status = 'READY';
  bool _busy = false;
  bool _listening = false;
  bool _wakeListening = false;
  bool _wakeStarting = false;
  bool _showPrompt = false;
  int _answerId = 0;
  Timer? _statusTimer;
  Timer? _voicePauseTimer;
  Timer? _wakeRestartTimer;
  Timer? _requestWatchdog;

  bool get _isAppActive {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initTts();
    _loadSettings();
  }

  Future<void> _initTts() async {
    try {
      await _deviceTts.awaitSpeakCompletion(true);
    } catch (_) {
      // Optional on platforms without awaitSpeakCompletion.
    }
  }

  Future<void> _loadSettings() async {
    final loaded = await _store.loadSettings();
    if (!mounted) return;
    setState(() {
      _settings = loaded;
    });
    if (loaded.darkMode != widget.dark) {
      widget.onTheme(loaded.darkMode);
    }
    if (loaded.selectedVoice != null) {
      try {
        await _deviceTts.setVoice(loaded.selectedVoice!);
      } catch (_) {
        // Ignore platform voice init errors.
      }
    }
    unawaited(_aiClient.warmupOllama(loaded));
    if (loaded.wakeWordEnabled) {
      _startWakeListener();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_settings.wakeWordEnabled) {
        _startWakeListener();
      }
    } else if (_wakeListening) {
      _wakeRestartTimer?.cancel();
      _wakeListening = false;
      _safeStopSpeech();
    }
  }

  Future<void> _safeStopSpeech() async {
    try {
      await _speech.stop();
    } catch (_) {
      // Ignore speech plugin stop errors.
    }
  }

  Uint8List _makeUiSound(UiSound sound) {
    final notes = switch (sound) {
      UiSound.wake => [720.0, 1080.0, 1580.0],
      UiSound.sent => [920.0, 1420.0],
      UiSound.received => [1480.0, 1120.0, 1680.0],
    };
    const sampleRate = 22050;
    const noteSamples = 900;
    const gapSamples = 300;
    final sampleCount =
        notes.length * noteSamples + (notes.length - 1) * gapSamples;
    final bytes = ByteData(44 + sampleCount * 2);
    void writeAscii(int offset, String value) {
      bytes.buffer.asUint8List().setRange(
        offset,
        offset + value.length,
        value.codeUnits,
      );
    }

    writeAscii(0, 'RIFF');
    bytes.setUint32(4, 36 + sampleCount * 2, Endian.little);
    writeAscii(8, 'WAVE');
    writeAscii(12, 'fmt ');
    bytes.setUint32(16, 16, Endian.little);
    bytes.setUint16(20, 1, Endian.little);
    bytes.setUint16(22, 1, Endian.little);
    bytes.setUint32(24, sampleRate, Endian.little);
    bytes.setUint32(28, sampleRate * 2, Endian.little);
    bytes.setUint16(32, 2, Endian.little);
    bytes.setUint16(34, 16, Endian.little);
    writeAscii(36, 'data');
    bytes.setUint32(40, sampleCount * 2, Endian.little);

    var outputSample = 0;
    for (var noteIndex = 0; noteIndex < notes.length; noteIndex++) {
      final frequency = notes[noteIndex];
      for (var i = 0; i < noteSamples; i++) {
        final progress = i / noteSamples;
        final envelope = math.min(
          1.0,
          math.min(i / 100, (noteSamples - i) / 180),
        );
        final chirp = frequency * (1 + .12 * progress);
        final phase = 2 * math.pi * chirp * i / sampleRate;
        final sample =
            (math.sin(phase) * .72 + math.sin(phase * 2) * .18) *
            envelope *
            .42;
        bytes.setInt16(
          44 + outputSample * 2,
          (sample * 32767).round(),
          Endian.little,
        );
        outputSample++;
      }
      if (noteIndex != notes.length - 1) outputSample += gapSamples;
    }
    return bytes.buffer.asUint8List();
  }

  Future<void> _playUiSound(UiSound sound) async {
    if (!_settings.uiSoundsEnabled) return;
    try {
      await _soundPlayer.play(BytesSource(_makeUiSound(sound)), volume: .30);
    } catch (_) {
      // UI tones are optional and never interrupt the assistant.
    }
  }

  Future<void> _openSettingsPage() async {
    final updated = await Navigator.of(context).push<JarvisSettings>(
      MaterialPageRoute(
        builder: (_) => SettingsPage(
          initialSettings: _settings,
          store: _store,
          aiClient: _aiClient,
          tts: _deviceTts,
        ),
      ),
    );
    if (updated == null || !mounted) return;

    final mutedNow = !_settings.voiceMuted && updated.voiceMuted;
    setState(() {
      _settings = updated;
      if (!_busy) _status = 'READY';
    });
    if (updated.darkMode != widget.dark) {
      widget.onTheme(updated.darkMode);
    }
    if (mutedNow || updated.replyMode == ReplyMode.text) {
      await _speechPipeline.stop();
    }
    unawaited(_aiClient.warmupOllama(updated));
    if (updated.wakeWordEnabled) {
      _startWakeListener();
    } else {
      _wakeRestartTimer?.cancel();
      if (_wakeListening) {
        _wakeListening = false;
        await _safeStopSpeech();
      }
    }
  }

  Future<void> _send([String? voicePrompt]) async {
    final question = (voicePrompt ?? _prompt.text).trim();
    if (question.isEmpty || _busy) return;

    if (_wakeListening) {
      _wakeListening = false;
      await _safeStopSpeech();
    }

    _prompt.clear();
    final settingsSnapshot = _settings;
    final apiKey = await _store.readApiKey(settingsSnapshot.provider);
    final elevenKey = await _store.readElevenLabsKey();
    final answerId = ++_answerId;
    final shouldSpeak =
        settingsSnapshot.replyMode != ReplyMode.text &&
        !settingsSnapshot.voiceMuted;

    if (!mounted) return;
    setState(() {
      _busy = true;
      _reply = '';
      _status = 'THINKING';
    });
    unawaited(_playUiSound(UiSound.sent));

    _speechPipeline.beginSession();
    _requestWatchdog?.cancel();
    _requestWatchdog = Timer(const Duration(seconds: 105), () {
      if (answerId == _answerId && mounted) {
        unawaited(_interruptAnswer());
      }
    });
    final chunker = PhraseChunker();
    var receivedFirstToken = false;

    try {
      await for (final chunk
          in _aiClient
              .askStream(
                question: question,
                settings: settingsSnapshot,
                apiKey: apiKey,
                isCancelled: () => answerId != _answerId || !mounted,
              )
              .timeout(const Duration(seconds: 90))) {
        if (answerId != _answerId || !mounted) return;
        if (chunk.isEmpty) continue;

        if (!receivedFirstToken) {
          receivedFirstToken = true;
          if (!shouldSpeak) {
            unawaited(_playUiSound(UiSound.received));
          }
        }

        setState(() {
          _reply += chunk;
          _status = shouldSpeak ? 'SPEAKING' : 'STREAMING';
        });

        if (shouldSpeak && settingsSnapshot.speakWhileStreaming) {
          for (final phrase in chunker.add(chunk)) {
            _speechPipeline.submitPhrase(
              phrase,
              settings: settingsSnapshot,
              elevenLabsKey: elevenKey,
            );
          }
        }
      }

      if (answerId != _answerId || !mounted) return;

      if (shouldSpeak) {
        if (settingsSnapshot.speakWhileStreaming) {
          final tail = chunker.flush();
          if (tail != null) {
            _speechPipeline.submitPhrase(
              tail,
              settings: settingsSnapshot,
              elevenLabsKey: elevenKey,
            );
          }
        } else if (_reply.trim().isNotEmpty) {
          _speechPipeline.submitPhrase(
            _reply,
            settings: settingsSnapshot,
            elevenLabsKey: elevenKey,
          );
        }
        await _speechPipeline.finishAndAwait().timeout(
          const Duration(seconds: 45),
        );
      }
    } catch (_) {
      // Release the active transport and playback queue so a timed-out request
      // cannot block every request that follows it.
      _aiClient.cancelActive();
      await _speechPipeline.stop().timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    } finally {
      _requestWatchdog?.cancel();
      _requestWatchdog = null;
      if (answerId == _answerId && mounted) {
        setState(() {
          _busy = false;
          _status = 'READY';
        });
        _queueWakeRestart();
      }
    }
  }

  Future<void> _interruptAnswer() async {
    ++_answerId;
    _statusTimer?.cancel();
    _requestWatchdog?.cancel();
    _requestWatchdog = null;
    _aiClient.cancelActive();
    await _speechPipeline.stop().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = 'INTERRUPTED';
    });
    _statusTimer = Timer(const Duration(seconds: 2), () {
      if (mounted && _status == 'INTERRUPTED') {
        setState(() => _status = _listening ? 'LISTENING' : 'READY');
        _queueWakeRestart();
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
      r'^(jarvis\s+)?(stop|stop speaking|interrupt|cancel|be quiet|quiet)$',
    ).hasMatch(normalized);
  }

  void _sendRecognizedWords(String words) {
    () async {
      if (_busy) await _interruptAnswer();
      await _send(words);
    }();
  }

  Future<bool> _initializeSpeech() async {
    try {
      return await _speech.initialize(
        onStatus: _onSpeechStatus,
        onError: _onSpeechError,
      );
    } catch (_) {
      return false;
    }
  }

  void _onSpeechStatus(String status) {
    if (status != 'done' || !mounted) return;
    if (_wakeListening) {
      _wakeRestartTimer?.cancel();
      _wakeRestartTimer = Timer(const Duration(milliseconds: 650), () {
        if (!mounted || !_wakeListening) return;
        setState(() {
          _wakeListening = false;
          if (_settings.wakeWordEnabled) _status = 'READY';
        });
        _startWakeListener();
      });
      return;
    }
    if (_listening) {
      _voicePauseTimer?.cancel();
      final words = _prompt.text.trim();
      setState(() {
        _listening = false;
        if (_status == 'LISTENING') _status = 'READY';
      });
      if (words.isNotEmpty) {
        _sendRecognizedWords(words);
      } else {
        _queueWakeRestart();
      }
    }
  }

  void _onSpeechError(dynamic error) {
    _voicePauseTimer?.cancel();
    if (!mounted) return;
    final msg = error?.toString().toLowerCase() ?? '';
    final isBenign =
        msg.contains('no_match') ||
        msg.contains('speech_timeout') ||
        msg.contains('busy') ||
        msg.contains('cancel');

    setState(() {
      _listening = false;
      _wakeListening = false;
      _status = isBenign ? 'READY' : 'READY';
    });
    if (_settings.wakeWordEnabled) {
      _queueWakeRestart();
    }
  }

  void _queueWakeRestart() {
    _wakeRestartTimer?.cancel();
    if (!_settings.wakeWordEnabled ||
        _wakeListening ||
        _busy ||
        !mounted ||
        !_isAppActive) {
      return;
    }
    _wakeRestartTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted && _settings.wakeWordEnabled && !_busy && !_listening) {
        _startWakeListener();
      }
    });
  }

  Future<void> _startWakeListener() async {
    if (!_settings.wakeWordEnabled ||
        _wakeListening ||
        _wakeStarting ||
        _listening ||
        _busy ||
        !mounted ||
        !_isAppActive) {
      return;
    }
    _wakeStarting = true;
    try {
      final available = await _initializeSpeech();
      if (!available ||
          !mounted ||
          !_settings.wakeWordEnabled ||
          _busy ||
          _listening) {
        return;
      }
      _wakeRestartTimer?.cancel();
      setState(() {
        _wakeListening = true;
        _status = 'SAY JARVIS';
      });
      await _speech.listen(
        onResult: _handleSpeechResult,
        listenOptions: stt.SpeechListenOptions(
          localeId: 'en_US',
          partialResults: true,
          cancelOnError: false,
          listenMode: stt.ListenMode.confirmation,
          pauseFor: const Duration(seconds: 4),
          listenFor: const Duration(minutes: 2),
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _wakeListening = false);
    } finally {
      _wakeStarting = false;
    }
  }

  Future<void> _handleSpeechResult(dynamic result) async {
    final words = (result.recognizedWords as String).trim();
    if (words.isEmpty) return;
    if (_wakeListening) {
      if (!result.finalResult) return;
      _wakeRestartTimer?.cancel();
      final wakeMatch = RegExp(
        r'\bjarvis\b',
        caseSensitive: false,
      ).firstMatch(words);
      _wakeListening = false;
      await _safeStopSpeech();
      if (!mounted) return;
      if (wakeMatch == null) {
        setState(() => _status = 'READY');
        _queueWakeRestart();
        return;
      }
      unawaited(_playUiSound(UiSound.wake));
      final command = words.substring(wakeMatch.end).trim();
      if (command.isNotEmpty) {
        setState(() {
          _status = 'READY';
          _showPrompt = true;
          _prompt.text = command;
        });
        _sendRecognizedWords(command);
      } else {
        setState(() {
          _listening = true;
          _showPrompt = true;
          _prompt.clear();
          _status = 'LISTENING';
        });
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (mounted && _listening) await _listenForCommand();
      }
      return;
    }
    if (!_listening || !mounted) return;
    setState(() => _prompt.text = words);
    if (_isStopCommand(words)) {
      _voicePauseTimer?.cancel();
      setState(() => _listening = false);
      await _safeStopSpeech();
      await _interruptAnswer();
      _queueWakeRestart();
      return;
    }
    if (result.finalResult) {
      _voicePauseTimer?.cancel();
      setState(() => _listening = false);
      _sendRecognizedWords(words);
      return;
    }
    _voicePauseTimer?.cancel();
    _voicePauseTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!mounted || !_listening) return;
      final phrase = _prompt.text.trim();
      setState(() {
        _listening = false;
        _status = 'READY';
      });
      _safeStopSpeech();
      if (phrase.isNotEmpty) {
        _sendRecognizedWords(phrase);
      } else {
        _queueWakeRestart();
      }
    });
  }

  Future<void> _listenForCommand() async {
    if (!mounted || !_listening) return;
    try {
      await _speech.listen(
        onResult: _handleSpeechResult,
        listenOptions: stt.SpeechListenOptions(
          localeId: 'en_US',
          partialResults: true,
          cancelOnError: false,
          listenMode: stt.ListenMode.dictation,
          pauseFor: const Duration(seconds: 6),
          listenFor: const Duration(minutes: 2),
        ),
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _listening = false;
          _status = 'READY';
        });
      }
    }
  }

  Future<void> _toggleMic() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_listening) {
      _voicePauseTimer?.cancel();
      final words = _prompt.text.trim();
      setState(() {
        _listening = false;
        _status = 'READY';
      });
      await _safeStopSpeech();
      if (words.isNotEmpty) {
        _sendRecognizedWords(words);
      } else {
        _queueWakeRestart();
      }
      return;
    }
    if (_wakeListening) {
      _wakeListening = false;
      _wakeRestartTimer?.cancel();
      await _safeStopSpeech();
    }
    final available = await _initializeSpeech();
    if (!mounted) return;
    if (!available) {
      setState(() {
        _showPrompt = true;
        _status = 'TYPE PROMPT';
      });
      return;
    }
    setState(() {
      _listening = true;
      _showPrompt = true;
      _status = 'LISTENING';
    });
    _prompt.clear();
    await _listenForCommand();
  }

  @override
  void dispose() {
    _spin.dispose();
    _statusTimer?.cancel();
    _voicePauseTimer?.cancel();
    _wakeRestartTimer?.cancel();
    _requestWatchdog?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _prompt.dispose();
    _speechPipeline.dispose();
    _aiClient.dispose();
    _player.dispose();
    _soundPlayer.dispose();
    try {
      _speech.cancel();
    } catch (_) {
      // Ignore cancel on dispose.
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final showReplyText =
        _reply.isNotEmpty &&
        (_settings.replyMode != ReplyMode.voice || _settings.voiceMuted);

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, viewport) {
            final horizontal = viewport.maxWidth > 700 ? 32.0 : 18.0;
            final reactorSize = math
                .min(
                  310.0,
                  math.min(
                    viewport.maxWidth - horizontal * 2,
                    viewport.maxHeight * .54,
                  ),
                )
                .toDouble();

            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(horizontal, 8, horizontal, 12),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Image.asset(
                            widget.dark
                                ? 'assets/jarvis-wordmark-dark.png'
                                : 'assets/jarvis-wordmark.png',
                            width: 108,
                            height: 44,
                            fit: BoxFit.contain,
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: 'Settings',
                            onPressed: _openSettingsPage,
                            icon: const Icon(Icons.settings_outlined, size: 20),
                          ),
                        ],
                      ),
                      Expanded(
                        child: Center(
                          child: SizedBox(
                            width: reactorSize,
                            height: reactorSize,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                Positioned.fill(
                                  child: AnimatedBuilder(
                                    animation: _spin,
                                    builder: (_, __) => CustomPaint(
                                      painter: ReactorPainter(
                                        angle: _spin.value * math.pi * 2,
                                        color: colors.primary,
                                        secondary: colors.secondary,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _status,
                          style: TextStyle(
                            letterSpacing: 1.4,
                            fontSize: 9,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (_busy || showReplyText)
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
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: showReplyText
                                      ? SingleChildScrollView(
                                          reverse: true,
                                          child: SizedBox(
                                            width: double.infinity,
                                            child: Text(
                                              _reply,
                                              textAlign: TextAlign.left,
                                              style: TextStyle(
                                                fontSize: 14,
                                                height: 1.45,
                                                color: colors.onSurface,
                                              ),
                                            ),
                                          ),
                                        )
                                      : SizedBox(
                                          width: 12,
                                          height: 12,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 1.5,
                                            color: colors.onSurfaceVariant,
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
                          child: Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: _prompt,
                                  autofocus: false,
                                  maxLines: 1,
                                  textInputAction: TextInputAction.send,
                                  onSubmitted: (_) => _send(),
                                  onTapOutside: (_) => FocusManager
                                      .instance
                                      .primaryFocus
                                      ?.unfocus(),
                                  decoration: InputDecoration(
                                    hintText: 'Message...',
                                    filled: true,
                                    isDense: true,
                                    border: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(14),
                                      borderSide: BorderSide.none,
                                    ),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 12,
                                    ),
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: _busy ? null : () => _send(),
                                tooltip: 'Send',
                                icon: Icon(
                                  _busy
                                      ? Icons.hourglass_top
                                      : Icons.arrow_upward_rounded,
                                ),
                              ),
                            ],
                          ),
                        ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          IconButton(
                            tooltip: _showPrompt
                                ? 'Hide prompt'
                                : 'Show prompt',
                            onPressed: () =>
                                setState(() => _showPrompt = !_showPrompt),
                            icon: Icon(
                              _showPrompt
                                  ? Icons.keyboard_hide_outlined
                                  : Icons.edit_outlined,
                              size: 19,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Interrupt answer',
                            onPressed: _interruptAnswer,
                            icon: const Icon(Icons.stop_rounded, size: 19),
                          ),
                          const SizedBox(width: 6),
                          IconButton.filledTonal(
                            tooltip: _listening
                                ? 'Stop listening'
                                : _wakeListening
                                ? 'Wake word active · tap to speak'
                                : 'Voice command',
                            onPressed: _toggleMic,
                            icon: Icon(
                              _listening || _wakeListening
                                  ? Icons.mic
                                  : Icons.mic_none_rounded,
                              size: 19,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class ReactorPainter extends CustomPainter {
  ReactorPainter({
    required this.angle,
    required this.color,
    required this.secondary,
  });

  final double angle;
  final Color color;
  final Color secondary;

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
      center,
      radius * .52,
      ring..color = secondary.withValues(alpha: .28),
    );
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(angle);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawArc(
      Rect.fromCircle(center: Offset.zero, radius: radius * .78),
      0,
      math.pi * .68,
      false,
      arc,
    );
    canvas.restore();
    canvas.drawCircle(center, radius * .075, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant ReactorPainter old) =>
      old.angle != angle || old.color != color || old.secondary != secondary;
}
