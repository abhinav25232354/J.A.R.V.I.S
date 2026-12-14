import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;

import 'edge_voice_stub.dart'
    if (dart.library.io) 'edge_voice_native.dart'
    as edge_voice;
import 'settings_store.dart';

/// Splits streaming text tokens into natural short phrases so speech synthesis
/// starts immediately after the first few words.
class PhraseChunker {
  String _buffer = '';
  bool _firstPhrase = true;

  static final RegExp _punctuationPattern = RegExp(r'[.!?;:\n]');
  static final RegExp _clausePattern = RegExp(r'[,—–]');
  static final RegExp _wordMatches = RegExp(r'\S+');

  static String sanitizeForSpeech(String raw) {
    var text = raw;
    // Replace markdown links [label](url) with label.
    text = text.replaceAllMapped(
      RegExp(r'\[([^\]]+)\]\([^)]+\)'),
      (m) => m.group(1) ?? '',
    );
    // Strip common markdown symbols that TTS shouldn't read literally.
    text = text.replaceAll(RegExp(r'[*_`#>~]'), '');
    text = text.replaceAll(RegExp(r'^\s*[-•]\s+', multiLine: true), '');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  List<String> add(String chunk) {
    if (chunk.isEmpty) return const [];
    _buffer += chunk;
    final ready = <String>[];

    while (true) {
      final minWords = _firstPhrase ? 3 : 6;
      final maxWords = _firstPhrase ? 9 : 16;

      final boundary = _findBoundary(_buffer, minWords);
      if (boundary != null) {
        final piece = sanitizeForSpeech(_buffer.substring(0, boundary));
        _buffer = _buffer.substring(boundary).trimLeft();
        if (piece.isNotEmpty) {
          ready.add(piece);
          _firstPhrase = false;
          continue;
        }
      }

      final words = _wordMatches.allMatches(_buffer).toList();
      if (words.length >= maxWords) {
        // Cut at maxWords - 1 so the last word isn't half-typed.
        final cutIndex = words[maxWords - 2].end;
        final piece = sanitizeForSpeech(_buffer.substring(0, cutIndex));
        _buffer = _buffer.substring(cutIndex).trimLeft();
        if (piece.isNotEmpty) {
          ready.add(piece);
          _firstPhrase = false;
          continue;
        }
      }
      break;
    }

    return ready;
  }

  String? flush() {
    final cleaned = sanitizeForSpeech(_buffer);
    _buffer = '';
    return cleaned.isEmpty ? null : cleaned;
  }

  int? _findBoundary(String text, int minWords) {
    int? bestCut;
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      final isSentence = _punctuationPattern.hasMatch(ch);
      final isClause = _clausePattern.hasMatch(ch);
      if (!isSentence && !isClause) continue;

      final atEndWithSpace =
          i + 1 < text.length && RegExp(r'\s').hasMatch(text[i + 1]);
      if (!atEndWithSpace && ch != '\n') continue;

      final candidate = text.substring(0, i + 1);
      final wordCount = _wordMatches.allMatches(candidate).length;
      if (wordCount >= minWords) {
        bestCut = i + 1;
        break;
      }
    }
    return bestCut;
  }
}

class _SpeechItem {
  _SpeechItem({required this.text, required this.audioFuture});
  final String text;
  final Future<Uint8List?> audioFuture;
}

/// Pipelined simultaneous TTS player: pre-synthesizes upcoming phrases in the
/// background while speaking current phrases in order, falling back cleanly
/// to device TTS if network TTS is unavailable.
class SpeechPipeline {
  SpeechPipeline({required AudioPlayer player, required FlutterTts deviceTts})
    : _player = player,
      _deviceTts = deviceTts;

  final AudioPlayer _player;
  final FlutterTts _deviceTts;
  final Queue<_SpeechItem> _queue = Queue<_SpeechItem>();
  final http.Client _ttsHttp = http.Client();

  int _generation = 0;
  int? _workerGeneration;
  bool _streamEnded = false;
  Completer<void>? _idleCompleter;
  Completer<void>? _activePlayCompleter;

  bool get _prefersDeviceTtsOnly =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS;

  void beginSession() {
    _generation++;
    _queue.clear();
    _streamEnded = false;
    _workerGeneration = null;
    _idleCompleter?.complete();
    _idleCompleter = Completer<void>();
    _activePlayCompleter?.complete();
    _activePlayCompleter = null;
    unawaited(_stopPlaybackNow());
  }

  Future<void> _stopPlaybackNow() async {
    try {
      await _player.stop();
    } catch (_) {
      // Playback may already be stopped by the platform.
    }
    try {
      await _deviceTts.stop();
    } catch (_) {
      // Device TTS may already be stopped by the platform.
    }
  }

  void submitPhrase(
    String rawText, {
    required JarvisSettings settings,
    required String elevenLabsKey,
  }) {
    final text = PhraseChunker.sanitizeForSpeech(rawText);
    if (text.isEmpty) return;
    final gen = _generation;

    final Future<Uint8List?> audioFuture;
    if (settings.speechEngine == SpeechEngine.device || _prefersDeviceTtsOnly) {
      audioFuture = Future<Uint8List?>.value(null);
    } else if (settings.speechEngine == SpeechEngine.elevenLabs) {
      audioFuture = _synthesizeElevenLabs(text, elevenLabsKey);
    } else {
      audioFuture = _synthesizeEdge(text, settings.speechSpeed);
    }

    _queue.add(_SpeechItem(text: text, audioFuture: audioFuture));
    if (_workerGeneration != gen) {
      _workerGeneration = gen;
      _runWorker(gen, settings);
    }
  }

  Future<void> finishAndAwait() async {
    _streamEnded = true;
    if (_workerGeneration != _generation && _queue.isEmpty) {
      _completeIdle();
      return;
    }
    await (_idleCompleter?.future ?? Future<void>.value());
  }

  Future<void> stop() async {
    _generation++;
    _streamEnded = true;
    _queue.clear();
    _workerGeneration = null;
    _activePlayCompleter?.complete();
    _activePlayCompleter = null;
    try {
      await _player.stop();
    } catch (_) {
      // Ignore stop errors.
    }
    try {
      await _deviceTts.stop();
    } catch (_) {
      // Ignore stop errors.
    }
    _completeIdle();
  }

  void dispose() {
    _generation++;
    _queue.clear();
    _activePlayCompleter?.complete();
    _completeIdle();
    try {
      _ttsHttp.close();
    } catch (_) {
      // Ignore close errors.
    }
  }

  void _completeIdle() {
    final c = _idleCompleter;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }

  Future<void> _runWorker(int gen, JarvisSettings settings) async {
    try {
      while (gen == _generation && _queue.isNotEmpty) {
        final item = _queue.removeFirst();
        Uint8List? bytes;
        try {
          bytes = await item.audioFuture;
        } catch (_) {
          bytes = null;
        }
        if (gen != _generation) break;

        if (bytes != null && bytes.isNotEmpty) {
          final played = await _playBytes(bytes, gen);
          if (!played && gen == _generation) {
            await _speakDevice(item.text, settings, gen);
          }
        } else {
          await _speakDevice(item.text, settings, gen);
        }
      }
    } finally {
      if (_workerGeneration == gen) {
        _workerGeneration = null;
        if (gen == _generation && _streamEnded && _queue.isEmpty) {
          _completeIdle();
        } else if (gen == _generation && _queue.isNotEmpty) {
          _workerGeneration = gen;
          _runWorker(gen, settings);
        }
      }
    }
  }

  Future<Uint8List?> _synthesizeEdge(String text, double speed) async {
    try {
      final bytes = await edge_voice
          .synthesize(text, speed: speed)
          .timeout(const Duration(seconds: 7));
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> _synthesizeElevenLabs(String text, String apiKey) async {
    final key = apiKey.trim();
    if (key.isEmpty) return null;
    for (final modelId in ['eleven_flash_v2_5', 'eleven_multilingual_v2']) {
      try {
        final response = await _ttsHttp
            .post(
              Uri.parse(
                'https://api.elevenlabs.io/v1/text-to-speech/21m00Tcm4TlvDq8ikWAM',
              ),
              headers: {'xi-api-key': key, 'Content-Type': 'application/json'},
              body: jsonEncode({'model_id': modelId, 'text': text}),
            )
            .timeout(const Duration(seconds: 12));
        if (response.statusCode >= 200 &&
            response.statusCode < 300 &&
            response.bodyBytes.isNotEmpty) {
          return response.bodyBytes;
        }
      } catch (_) {
        // Try fallback model or device TTS.
      }
    }
    return null;
  }

  Future<bool> _playBytes(Uint8List bytes, int gen) async {
    if (gen != _generation) return false;
    final done = Completer<void>();
    _activePlayCompleter = done;
    StreamSubscription<void>? sub;
    try {
      sub = _player.onPlayerComplete.listen((_) {
        if (!done.isCompleted) done.complete();
      });
      await _player.play(BytesSource(bytes));
      await done.future.timeout(const Duration(seconds: 30), onTimeout: () {});
      return gen == _generation;
    } catch (_) {
      return false;
    } finally {
      await sub?.cancel();
      if (identical(_activePlayCompleter, done)) {
        _activePlayCompleter = null;
      }
    }
  }

  Future<void> _speakDevice(
    String text,
    JarvisSettings settings,
    int gen,
  ) async {
    if (gen != _generation) return;
    try {
      final voice = settings.selectedVoice;
      await _deviceTts.setLanguage(voice?['locale'] ?? 'en-US');
      final rate = kIsWeb
          ? settings.speechSpeed.clamp(0.5, 2.0)
          : (settings.speechSpeed / 2).clamp(0.25, 1.0);
      await _deviceTts.setSpeechRate(rate);
      if (voice != null) {
        await _deviceTts.setVoice(voice);
      }
      if (gen != _generation) return;
      await _deviceTts
          .speak(text)
          .timeout(const Duration(seconds: 30), onTimeout: () => 0);
    } catch (_) {
      // Never propagate device TTS exceptions.
    }
  }
}
