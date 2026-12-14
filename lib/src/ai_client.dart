import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'settings_store.dart';

enum _WireProtocol { ollamaChat, ollamaGenerate, openAi }

class _CustomTarget {
  const _CustomTarget(this.uri, this.protocol);
  final Uri uri;
  final _WireProtocol protocol;
}

class ConnectionTestResult {
  const ConnectionTestResult({
    required this.ok,
    required this.summary,
    this.latencyMs,
    this.models = const [],
  });

  final bool ok;
  final String summary;
  final int? latencyMs;
  final List<String> models;
}

/// Filters out `<think>...</think>` blocks from streaming LLM output so
/// reasoning models remain concise and fast to read/speak.
class ThinkTagFilter {
  String _buffer = '';
  bool _inThink = false;
  final StringBuffer _suppressed = StringBuffer();
  bool _emittedVisible = false;

  String add(String chunk) {
    if (chunk.isEmpty) return '';
    _buffer += chunk;
    final out = StringBuffer();

    while (_buffer.isNotEmpty) {
      if (_inThink) {
        final endIdx = _buffer.indexOf('</think>');
        if (endIdx == -1) {
          // Keep tail in case `</think>` spans chunk boundary.
          const keep = 7;
          if (_buffer.length > keep) {
            _suppressed.write(_buffer.substring(0, _buffer.length - keep));
            _buffer = _buffer.substring(_buffer.length - keep);
          }
          break;
        }
        _suppressed.write(_buffer.substring(0, endIdx));
        _buffer = _buffer.substring(endIdx + 8);
        _inThink = false;
        continue;
      }

      final startIdx = _buffer.indexOf('<think>');
      if (startIdx == -1) {
        // Keep a short tail in case `<think>` spans chunk boundary.
        const keep = 6;
        if (_buffer.length > keep) {
          final safe = _buffer.substring(0, _buffer.length - keep);
          out.write(safe);
          if (safe.trim().isNotEmpty) _emittedVisible = true;
          _buffer = _buffer.substring(_buffer.length - keep);
        }
        break;
      }

      if (startIdx > 0) {
        final before = _buffer.substring(0, startIdx);
        out.write(before);
        if (before.trim().isNotEmpty) _emittedVisible = true;
      }
      _buffer = _buffer.substring(startIdx + 7);
      _inThink = true;
    }

    return out.toString();
  }

  String flush() {
    final out = StringBuffer();
    if (!_inThink && _buffer.isNotEmpty) {
      out.write(_buffer);
      if (_buffer.trim().isNotEmpty) _emittedVisible = true;
    }
    _buffer = '';
    if (!_emittedVisible && _suppressed.isNotEmpty) {
      return _suppressed.toString().trim();
    }
    return out.toString();
  }
}

class AiClient {
  AiClient({http.Client Function()? clientFactory})
      : _clientFactory = clientFactory ?? http.Client.new {
    _client = _clientFactory();
  }

  final http.Client Function() _clientFactory;
  late http.Client _client;
  final Set<String> _thinkUnsupportedHosts = {};
  final Map<String, List<String>> _modelCache = {};

  void cancelActive() {
    try {
      _client.close();
    } catch (_) {
      // Ignore close errors.
    }
    _client = _clientFactory();
  }

  void dispose() {
    try {
      _client.close();
    } catch (_) {
      // Ignore dispose errors.
    }
  }

  static Uri? normalizeEndpoint(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) trimmed = defaultCustomEndpoint;
    if (!trimmed.contains('://')) {
      final lower = trimmed.toLowerCase();
      final isLocal = lower.startsWith('localhost') ||
          lower.startsWith('127.') ||
          lower.startsWith('192.168.') ||
          lower.startsWith('10.') ||
          lower.startsWith('[::1]') ||
          RegExp(r'^[^/]+:\d+').hasMatch(lower);
      trimmed = '${isLocal ? 'http' : 'https'}://$trimmed';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return uri;
  }

  List<_CustomTarget> _resolveCustomTargets(String rawEndpoint) {
    final primary = normalizeEndpoint(rawEndpoint);
    if (primary == null) return const [];

    final uris = <Uri>[
      if (primary.host.toLowerCase() == 'localhost')
        primary.replace(host: '127.0.0.1'),
      primary,
    ];

    final targets = <_CustomTarget>[];
    final seen = <String>{};

    void addTarget(Uri uri, _WireProtocol protocol) {
      final key = '${protocol.name}|$uri';
      if (seen.add(key)) {
        targets.add(_CustomTarget(uri, protocol));
      }
    }

    for (final uri in uris) {
      final path = uri.path.replaceAll(RegExp(r'/+$'), '');
      final lowerPath = path.toLowerCase();
      final looksOllama = uri.port == 11434 ||
          uri.host.toLowerCase().contains('ollama') ||
          lowerPath.contains('/api/');

      if (lowerPath.endsWith('/api/chat')) {
        addTarget(uri, _WireProtocol.ollamaChat);
        addTarget(
            uri.replace(path: '/v1/chat/completions'), _WireProtocol.openAi);
      } else if (lowerPath.endsWith('/api/generate')) {
        addTarget(uri, _WireProtocol.ollamaGenerate);
        addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
      } else if (lowerPath.endsWith('/chat/completions')) {
        addTarget(uri, _WireProtocol.openAi);
        addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
      } else if (lowerPath.endsWith('/v1')) {
        addTarget(uri.replace(path: '$path/chat/completions'),
            _WireProtocol.openAi);
        addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
      } else if (path.isEmpty) {
        if (looksOllama) {
          addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
          addTarget(
              uri.replace(path: '/v1/chat/completions'), _WireProtocol.openAi);
          addTarget(uri.replace(path: '/api/generate'),
              _WireProtocol.ollamaGenerate);
        } else {
          addTarget(
              uri.replace(path: '/v1/chat/completions'), _WireProtocol.openAi);
          addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
        }
      } else {
        // Custom proxy/API path: try exact URL in both OpenAI and Ollama formats,
        // then standard subpaths under the custom path and root.
        if (looksOllama) {
          addTarget(uri, _WireProtocol.ollamaChat);
          addTarget(uri, _WireProtocol.openAi);
        } else {
          addTarget(uri, _WireProtocol.openAi);
          addTarget(uri, _WireProtocol.ollamaChat);
        }
        addTarget(uri.replace(path: '$path/v1/chat/completions'),
            _WireProtocol.openAi);
        addTarget(uri.replace(path: '$path/api/chat'), _WireProtocol.ollamaChat);
        addTarget(
            uri.replace(path: '/v1/chat/completions'), _WireProtocol.openAi);
        addTarget(uri.replace(path: '/api/chat'), _WireProtocol.ollamaChat);
      }
    }

    return targets;
  }

  /// Queries `/api/tags` and `/v1/models` on the custom endpoint without
  /// throwing, returning any discovered model IDs.
  Future<List<String>> fetchCustomModels(
    String rawEndpoint, {
    String apiKey = '',
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final parsed = normalizeEndpoint(rawEndpoint);
    if (parsed == null) return const [];

    final baseUri = parsed.host.toLowerCase() == 'localhost'
        ? parsed.replace(host: '127.0.0.1')
        : parsed;
    final origin = '${baseUri.scheme}://${baseUri.authority}';
    final headers = <String, String>{
      'Accept': 'application/json',
      if (apiKey.trim().isNotEmpty) 'Authorization': 'Bearer ${apiKey.trim()}',
    };

    final found = <String>{};
    for (final path in ['/api/tags', '/v1/models']) {
      try {
        final res = await _client
            .get(baseUri.replace(path: path, query: ''), headers: headers)
            .timeout(timeout);
        if (res.statusCode < 200 || res.statusCode >= 300) continue;
        final data = jsonDecode(res.body);
        if (data is Map) {
          final ollamaModels = data['models'];
          if (ollamaModels is List) {
            for (final item in ollamaModels) {
              if (item is Map && item['name'] != null) {
                found.add(item['name'].toString());
              }
            }
          }
          final openAiModels = data['data'];
          if (openAiModels is List) {
            for (final item in openAiModels) {
              if (item is Map && item['id'] != null) {
                found.add(item['id'].toString());
              }
            }
          }
        }
        if (found.isNotEmpty) break;
      } catch (_) {
        // Ignore probe failures.
      }
    }

    final list = found.toList()..sort();
    if (list.isNotEmpty) {
      _modelCache[origin] = list;
    }
    return list;
  }

  /// Silently keeps the configured Ollama model warm in memory.
  Future<void> warmupOllama(JarvisSettings settings) async {
    if (settings.provider != AiProvider.custom || !settings.fastOllamaMode) {
      return;
    }
    final parsed = normalizeEndpoint(settings.customEndpoint);
    if (parsed == null) return;
    final target = parsed.host.toLowerCase() == 'localhost'
        ? parsed.replace(host: '127.0.0.1')
        : parsed;
    final model = settings.customModel.trim().isEmpty
        ? defaultCustomModel
        : settings.customModel.trim();
    try {
      await _client
          .post(
            target.replace(path: '/api/chat', query: ''),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'model': model,
              'messages': const [],
              'keep_alive': '30m',
            }),
          )
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Warmup is strictly best-effort.
    }
  }

  /// Tests the currently configured endpoint safely without throwing.
  Future<ConnectionTestResult> testConnection(
    JarvisSettings settings,
    String apiKey,
  ) async {
    final watch = Stopwatch()..start();
    try {
      if (settings.provider == AiProvider.custom) {
        final models = await fetchCustomModels(
          settings.customEndpoint,
          apiKey: apiKey,
          timeout: const Duration(seconds: 5),
        );
        watch.stop();
        if (models.isNotEmpty) {
          return ConnectionTestResult(
            ok: true,
            latencyMs: watch.elapsedMilliseconds,
            models: models,
            summary:
                'Connected in ${watch.elapsedMilliseconds}ms · ${models.length} model(s) ready',
          );
        }
        // Fallback probe on exact configured URL.
        final uri = normalizeEndpoint(settings.customEndpoint);
        if (uri == null) {
          return const ConnectionTestResult(
            ok: false,
            summary: 'Check the custom endpoint URL format.',
          );
        }
        try {
          final res = await _client.get(uri).timeout(const Duration(seconds: 4));
          watch.stop();
          if (res.statusCode < 500) {
            return ConnectionTestResult(
              ok: true,
              latencyMs: watch.elapsedMilliseconds,
              summary:
                  'Endpoint reachable (${res.statusCode}) in ${watch.elapsedMilliseconds}ms',
            );
          }
        } catch (_) {
          // Try a tiny chat request check below.
        }
        final probeBuffer = StringBuffer();
        await for (final chunk in _streamCustomOrOllama(
          question: 'Say ok',
          settings: settings.copyWith(maxTokens: 12),
          apiKey: apiKey,
          isCancelled: () => false,
        )) {
          probeBuffer.write(chunk);
          if (probeBuffer.isNotEmpty) break;
        }
        watch.stop();
        if (probeBuffer.isNotEmpty) {
          return ConnectionTestResult(
            ok: true,
            latencyMs: watch.elapsedMilliseconds,
            summary: 'Streaming verified in ${watch.elapsedMilliseconds}ms',
          );
        }
        return const ConnectionTestResult(
          ok: false,
          summary: 'Could not reach custom API / Ollama server.',
        );
      }

      if (apiKey.trim().isEmpty) {
        return ConnectionTestResult(
          ok: false,
          summary: 'Enter a ${settings.provider.label} API key first.',
        );
      }
      final probe = StringBuffer();
      await for (final chunk in _streamCloud(
        question: 'Reply with: Ready',
        apiKey: apiKey,
        settings: settings.copyWith(maxTokens: 12),
        isCancelled: () => false,
      )) {
        probe.write(chunk);
      }
      watch.stop();
      if (probe.isNotEmpty) {
        return ConnectionTestResult(
          ok: true,
          latencyMs: watch.elapsedMilliseconds,
          summary:
              '${settings.provider.label} verified in ${watch.elapsedMilliseconds}ms',
        );
      }
      return ConnectionTestResult(
        ok: false,
        summary: '${settings.provider.label} did not return a response.',
      );
    } catch (_) {
      return const ConnectionTestResult(
        ok: false,
        summary: 'Connection check could not complete.',
      );
    }
  }

  /// Streams answer tokens as quickly as possible. Never throws; gracefully
  /// adapts protocols, retries transient failures, and handles offline states.
  Stream<String> askStream({
    required String question,
    required JarvisSettings settings,
    required String apiKey,
    required bool Function() isCancelled,
  }) async* {
    final trimmedQuestion = question.trim();
    if (trimmedQuestion.isEmpty) return;

    var yieldedAny = false;
    final thinkFilter = ThinkTagFilter();

    Stream<String> emitFiltered(Stream<String> source) async* {
      await for (final raw in source) {
        if (isCancelled()) return;
        final cleaned = thinkFilter.add(raw);
        if (cleaned.isNotEmpty) {
          yieldedAny = true;
          yield cleaned;
        }
      }
      if (!isCancelled()) {
        final tail = thinkFilter.flush();
        if (tail.isNotEmpty) {
          yieldedAny = true;
          yield tail;
        }
      }
    }

    try {
      if (settings.provider == AiProvider.custom) {
        await for (final chunk in emitFiltered(_streamCustomOrOllama(
          question: trimmedQuestion,
          settings: settings,
          apiKey: apiKey,
          isCancelled: isCancelled,
        ))) {
          yield chunk;
        }
      } else if (apiKey.trim().isNotEmpty) {
        await for (final chunk in emitFiltered(_streamCloud(
          question: trimmedQuestion,
          apiKey: apiKey.trim(),
          settings: settings,
          isCancelled: isCancelled,
        ))) {
          yield chunk;
        }
      }
    } catch (_) {
      // Fall through cleanly to local fallback if nothing was streamed yet.
    }

    if (isCancelled() || yieldedAny) return;

    // Silent fallback to local Ollama if the primary provider was unavailable.
    if (settings.provider != AiProvider.custom ||
        !settings.customEndpoint.contains('11434')) {
      try {
        final localSettings = settings.copyWith(
          provider: AiProvider.custom,
          customEndpoint: defaultCustomEndpoint,
        );
        await for (final chunk in emitFiltered(_streamCustomOrOllama(
          question: trimmedQuestion,
          settings: localSettings,
          apiKey: '',
          isCancelled: isCancelled,
          fastProbeTimeout: const Duration(seconds: 2),
        ))) {
          yield chunk;
        }
      } catch (_) {
        // Ignore fallback probe failure.
      }
    }

    if (isCancelled() || yieldedAny) return;

    // Final error-free local fallback so the assistant never crashes or shows
    // raw error codes.
    yield _offlineHelpfulReply(trimmedQuestion, settings, apiKey);
  }

  Stream<String> _streamCustomOrOllama({
    required String question,
    required JarvisSettings settings,
    required String apiKey,
    required bool Function() isCancelled,
    Duration? fastProbeTimeout,
  }) async* {
    final targets = _resolveCustomTargets(settings.customEndpoint);
    if (targets.isEmpty) return;

    var model = settings.customModel.trim();
    if (model.isEmpty) {
      final discovered = await fetchCustomModels(
        settings.customEndpoint,
        apiKey: apiKey,
        timeout: fastProbeTimeout ?? const Duration(seconds: 2),
      );
      model = discovered.isNotEmpty ? discovered.first : defaultCustomModel;
    }

    final systemPrompt = settings.systemPrompt.trim().isEmpty
        ? defaultJarvisSystemPrompt
        : settings.systemPrompt.trim();

    var retriedWithDiscoveredModel = false;

    for (final target in targets) {
      if (isCancelled()) return;

      final hostKey = target.uri.authority;
      final tryStreamModes = settings.streamResponses ? [true, false] : [false];

      for (final useStream in tryStreamModes) {
        if (isCancelled()) return;
        final useThinkFalse = settings.fastOllamaMode &&
            target.protocol == _WireProtocol.ollamaChat &&
            !_thinkUnsupportedHosts.contains(hostKey);

        final attemptResult = await _attemptRequest(
          target: target,
          model: model,
          question: question,
          systemPrompt: systemPrompt,
          maxTokens: settings.maxTokens,
          apiKey: apiKey,
          stream: useStream,
          fastOllamaOptions: settings.fastOllamaMode,
          includeThinkFalse: useThinkFalse,
          headerTimeout: fastProbeTimeout ?? const Duration(seconds: 15),
          isCancelled: isCancelled,
        );

        if (attemptResult.stream != null) {
          var emittedFromTarget = false;
          await for (final chunk in attemptResult.stream!) {
            if (isCancelled()) return;
            emittedFromTarget = true;
            yield chunk;
          }
          if (emittedFromTarget) return;
        }

        if (attemptResult.thinkRejected) {
          _thinkUnsupportedHosts.add(hostKey);
          final retryNoThink = await _attemptRequest(
            target: target,
            model: model,
            question: question,
            systemPrompt: systemPrompt,
            maxTokens: settings.maxTokens,
            apiKey: apiKey,
            stream: useStream,
            fastOllamaOptions: settings.fastOllamaMode,
            includeThinkFalse: false,
            headerTimeout: fastProbeTimeout ?? const Duration(seconds: 15),
            isCancelled: isCancelled,
          );
          if (retryNoThink.stream != null) {
            var emitted = false;
            await for (final chunk in retryNoThink.stream!) {
              if (isCancelled()) return;
              emitted = true;
              yield chunk;
            }
            if (emitted) return;
          }
        }

        if (attemptResult.modelNotFound && !retriedWithDiscoveredModel) {
          retriedWithDiscoveredModel = true;
          final discovered = await fetchCustomModels(
            settings.customEndpoint,
            apiKey: apiKey,
            timeout: const Duration(seconds: 2),
          );
          if (discovered.isNotEmpty && discovered.first != model) {
            model = discovered.first;
            final retryModel = await _attemptRequest(
              target: target,
              model: model,
              question: question,
              systemPrompt: systemPrompt,
              maxTokens: settings.maxTokens,
              apiKey: apiKey,
              stream: useStream,
              fastOllamaOptions: settings.fastOllamaMode,
              includeThinkFalse: false,
              headerTimeout: fastProbeTimeout ?? const Duration(seconds: 15),
              isCancelled: isCancelled,
            );
            if (retryModel.stream != null) {
              var emitted = false;
              await for (final chunk in retryModel.stream!) {
                if (isCancelled()) return;
                emitted = true;
                yield chunk;
              }
              if (emitted) return;
            }
          }
        }

        // If connection itself failed (unreachable host/port), skip other
        // paths on the exact same authority to keep fallback super fast.
        if (attemptResult.connectionFailed) break;
      }
    }
  }

  Future<_RequestAttempt> _attemptRequest({
    required _CustomTarget target,
    required String model,
    required String question,
    required String systemPrompt,
    required int maxTokens,
    required String apiKey,
    required bool stream,
    required bool fastOllamaOptions,
    required bool includeThinkFalse,
    required Duration headerTimeout,
    required bool Function() isCancelled,
  }) async {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': stream
          ? 'text/event-stream, application/x-ndjson, application/json'
          : 'application/json',
      if (apiKey.trim().isNotEmpty) 'Authorization': 'Bearer ${apiKey.trim()}',
    };

    final Map<String, Object?> body;
    switch (target.protocol) {
      case _WireProtocol.ollamaChat:
        body = {
          'model': model,
          'messages': [
            {'role': 'system', 'content': systemPrompt},
            {'role': 'user', 'content': question},
          ],
          'stream': stream,
          if (fastOllamaOptions) 'keep_alive': '30m',
          if (includeThinkFalse) 'think': false,
          if (fastOllamaOptions)
            'options': {
              'num_predict': maxTokens,
              'num_ctx': 2048,
              'temperature': 0.4,
            },
        };
      case _WireProtocol.ollamaGenerate:
        body = {
          'model': model,
          'system': systemPrompt,
          'prompt': question,
          'stream': stream,
          if (fastOllamaOptions) 'keep_alive': '30m',
          if (fastOllamaOptions)
            'options': {
              'num_predict': maxTokens,
              'num_ctx': 2048,
              'temperature': 0.4,
            },
        };
      case _WireProtocol.openAi:
        body = {
          'model': model,
          'stream': stream,
          'max_tokens': maxTokens,
          'temperature': 0.4,
          'messages': [
            {'role': 'system', 'content': systemPrompt},
            {'role': 'user', 'content': question},
          ],
        };
    }

    try {
      final request = http.Request('POST', target.uri)
        ..headers.addAll(headers)
        ..body = jsonEncode(body);
      final response = await _client.send(request).timeout(headerTimeout);

      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errBody = await response.stream
            .bytesToString()
            .timeout(const Duration(seconds: 3), onTimeout: () => '');
        final lower = errBody.toLowerCase();
        return _RequestAttempt(
          thinkRejected: response.statusCode == 400 &&
              (lower.contains('think') || lower.contains('unknown field')),
          modelNotFound: response.statusCode == 404 &&
              (lower.contains('model') || lower.contains('not found')),
        );
      }

      return _RequestAttempt(
        stream: _decodeResponseStream(
          response.stream,
          isCancelled: isCancelled,
        ),
      );
    } on TimeoutException {
      return const _RequestAttempt(connectionFailed: true);
    } catch (_) {
      return const _RequestAttempt(connectionFailed: true);
    }
  }

  Stream<String> _streamCloud({
    required String question,
    required String apiKey,
    required JarvisSettings settings,
    required bool Function() isCancelled,
  }) async* {
    final systemPrompt = settings.systemPrompt.trim().isEmpty
        ? defaultJarvisSystemPrompt
        : settings.systemPrompt.trim();

    late final Uri uri;
    late final Map<String, String> headers;
    late final Map<String, Object?> body;

    switch (settings.provider) {
      case AiProvider.openAI:
        uri = Uri.parse('https://api.openai.com/v1/chat/completions');
        headers = {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
        };
        body = {
          'model': 'gpt-4o-mini',
          'stream': settings.streamResponses,
          'max_tokens': settings.maxTokens,
          'messages': [
            {'role': 'system', 'content': systemPrompt},
            {'role': 'user', 'content': question},
          ],
        };
      case AiProvider.gemini:
        final endpoint = settings.streamResponses
            ? 'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse'
            : 'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent';
        uri = Uri.parse(endpoint);
        headers = {
          'x-goog-api-key': apiKey,
          'Content-Type': 'application/json',
        };
        body = {
          'generationConfig': {'maxOutputTokens': settings.maxTokens},
          'systemInstruction': {
            'parts': [
              {'text': systemPrompt}
            ]
          },
          'contents': [
            {
              'parts': [
                {'text': question}
              ]
            }
          ],
        };
      case AiProvider.claude:
        uri = Uri.parse('https://api.anthropic.com/v1/messages');
        headers = {
          'x-api-key': apiKey,
          'anthropic-version': '2023-06-01',
          'Content-Type': 'application/json',
        };
        body = {
          'model': 'claude-sonnet-4-6',
          'stream': settings.streamResponses,
          'max_tokens': settings.maxTokens,
          'system': systemPrompt,
          'messages': [
            {'role': 'user', 'content': question},
          ],
        };
      case AiProvider.custom:
        return;
    }

    try {
      final request = http.Request('POST', uri)
        ..headers.addAll(headers)
        ..body = jsonEncode(body);
      final response =
          await _client.send(request).timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return;
      }
      await for (final chunk in _decodeResponseStream(
        response.stream,
        isCancelled: isCancelled,
      )) {
        yield chunk;
      }
    } catch (_) {
      // Handled by caller fallback.
    }
  }

  /// Decodes SSE (`data: ...`), NDJSON (Ollama), single JSON, or raw text
  /// streams incrementally without throwing.
  Stream<String> _decodeResponseStream(
    Stream<List<int>> byteStream, {
    required bool Function() isCancelled,
  }) async* {
    var lineBuffer = '';
    final rawBuffer = StringBuffer();
    var emittedAnyLineToken = false;

    await for (final chunk in utf8.decoder
        .bind(byteStream)
        .timeout(const Duration(seconds: 35), onTimeout: (sink) => sink.close())) {
      if (isCancelled()) return;
      rawBuffer.write(chunk);
      lineBuffer += chunk;

      while (true) {
        final newlineIndex = lineBuffer.indexOf('\n');
        if (newlineIndex == -1) break;
        final line = lineBuffer.substring(0, newlineIndex).trim();
        lineBuffer = lineBuffer.substring(newlineIndex + 1);
        if (line.isEmpty ||
            line.startsWith(':') ||
            line.startsWith('event:')) {
          continue;
        }

        final payload = line.startsWith('data:')
            ? line.substring(5).trim()
            : line;
        if (payload.isEmpty || payload == '[DONE]') continue;

        final extracted = _extractTextFromJsonLine(payload);
        if (extracted != null && extracted.isNotEmpty) {
          emittedAnyLineToken = true;
          yield extracted;
        }
      }
    }

    if (isCancelled()) return;

    // Handle trailing line without trailing newline.
    final trailing = lineBuffer.trim();
    if (trailing.isNotEmpty &&
        !trailing.startsWith(':') &&
        !trailing.startsWith('event:')) {
      final payload = trailing.startsWith('data:')
          ? trailing.substring(5).trim()
          : trailing;
      if (payload.isNotEmpty && payload != '[DONE]') {
        final extracted = _extractTextFromJsonLine(payload);
        if (extracted != null && extracted.isNotEmpty) {
          emittedAnyLineToken = true;
          yield extracted;
        }
      }
    }

    // Fallback: multi-line single JSON object or plain-text response.
    if (!emittedAnyLineToken) {
      final full = rawBuffer.toString().trim();
      if (full.isNotEmpty) {
        final fromFullJson = _extractTextFromJsonLine(full);
        if (fromFullJson != null && fromFullJson.isNotEmpty) {
          yield fromFullJson;
        } else if (!full.startsWith('{') &&
            !full.startsWith('[') &&
            !full.startsWith('<')) {
          yield full;
        }
      }
    }
  }

  static String? _extractTextFromJsonLine(String jsonText) {
    try {
      final decoded = jsonDecode(jsonText);
      return extractTextFromDecoded(decoded);
    } catch (_) {
      return null;
    }
  }

  /// Extracts streamed delta or complete text across Ollama, OpenAI, Gemini,
  /// Claude, and common custom API JSON schemas.
  static String? extractTextFromDecoded(dynamic data) {
    if (data is! Map) return null;

    // 1. OpenAI-compatible SSE / completion
    final choices = data['choices'];
    if (choices is List && choices.isNotEmpty) {
      final first = choices.first;
      if (first is Map) {
        final delta = first['delta'];
        if (delta is Map && delta['content'] is String) {
          return delta['content'] as String;
        }
        final message = first['message'];
        if (message is Map && message['content'] is String) {
          return message['content'] as String;
        }
        if (first['text'] is String) {
          return first['text'] as String;
        }
      }
    }

    // 2. Ollama /api/chat
    final message = data['message'];
    if (message is Map && message['content'] is String) {
      return message['content'] as String;
    }

    // 3. Ollama /api/generate
    if (data['response'] is String) {
      return data['response'] as String;
    }

    // 4. Gemini SSE / generateContent
    final candidates = data['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final first = candidates.first;
      if (first is Map) {
        final content = first['content'];
        if (content is Map && content['parts'] is List) {
          final text = (content['parts'] as List)
              .whereType<Map>()
              .map((p) => p['text']?.toString() ?? '')
              .join();
          if (text.isNotEmpty) return text;
        }
      }
    }

    // 5. Claude SSE / messages
    if (data['type'] == 'content_block_delta') {
      final delta = data['delta'];
      if (delta is Map && delta['text'] is String) {
        return delta['text'] as String;
      }
    }
    if (data['content'] is List) {
      final text = (data['content'] as List)
          .whereType<Map>()
          .where((p) => p['type'] == 'text' || p.containsKey('text'))
          .map((p) => p['text']?.toString() ?? '')
          .join();
      if (text.isNotEmpty) return text;
    }

    // 6. Generic custom JSON shapes
    for (final key in ['delta', 'token', 'text', 'answer', 'reply', 'output', 'content']) {
      final val = data[key];
      if (val is String && val.isNotEmpty) {
        return val;
      }
    }

    return null;
  }

  String _offlineHelpfulReply(
    String question,
    JarvisSettings settings,
    String apiKey,
  ) {
    final lower = question.toLowerCase().trim();
    if (RegExp(r'^(hi|hello|hey|jarvis)\b').hasMatch(lower) &&
        lower.split(RegExp(r'\s+')).length <= 4) {
      return 'Hello! I am ready. Check Settings if you want to connect your Ollama server.';
    }
    if (lower.contains('what time') || lower == 'time') {
      final now = DateTime.now();
      final hour = now.hour % 12 == 0 ? 12 : now.hour % 12;
      final minute = now.minute.toString().padLeft(2, '0');
      final period = now.hour >= 12 ? 'PM' : 'AM';
      return 'It is $hour:$minute $period.';
    }
    if (lower.contains('what date') ||
        lower.contains("today's date") ||
        lower.contains('what day')) {
      final now = DateTime.now();
      const days = [
        'Monday',
        'Tuesday',
        'Wednesday',
        'Thursday',
        'Friday',
        'Saturday',
        'Sunday',
      ];
      return 'Today is ${days[now.weekday - 1]}, ${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}.';
    }
    if (settings.provider != AiProvider.custom && apiKey.trim().isEmpty) {
      return 'Add your ${settings.provider.label} key in Settings, or switch to Custom API for Ollama.';
    }
    return 'I could not reach ${settings.provider == AiProvider.custom ? "your custom API" : settings.provider.label} right now. Check that Ollama is running and verify the URL in Settings.';
  }
}

class _RequestAttempt {
  const _RequestAttempt({
    this.stream,
    this.thinkRejected = false,
    this.modelNotFound = false,
    this.connectionFailed = false,
  });

  final Stream<String>? stream;
  final bool thinkRejected;
  final bool modelNotFound;
  final bool connectionFailed;
}
