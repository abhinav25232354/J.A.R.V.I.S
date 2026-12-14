import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jarvis/main.dart';
import 'package:jarvis/src/ai_client.dart';
import 'package:jarvis/src/settings_store.dart';
import 'package:jarvis/src/speech_pipeline.dart';

void main() {
  group('PhraseChunker', () {
    test('splits streaming tokens early at punctuation and flushes tail', () {
      final chunker = PhraseChunker();
      expect(chunker.add('Hello **there** my friend, '), [
        'Hello there my friend,',
      ]);
      expect(chunker.add('I am '), isEmpty);
      expect(chunker.add('ready to help you today.'), isEmpty);
      expect(chunker.flush(), 'I am ready to help you today.');
    });

    test('splits long unpunctuated streams after max word threshold', () {
      final chunker = PhraseChunker();
      final emitted = chunker.add(
        'one two three four five six seven eight nine ten',
      );
      expect(emitted, isNotEmpty);
      expect(emitted.first.split(' ').length, 8);
      expect(chunker.flush(), 'nine ten');
    });
  });

  group('ThinkTagFilter', () {
    test('removes think blocks split across chunk boundaries', () {
      final filter = ThinkTagFilter();
      final out = StringBuffer()
        ..write(filter.add('<thi'))
        ..write(filter.add('nk>secret reasoning</th'))
        ..write(filter.add('ink>Final answer.'))
        ..write(filter.flush());
      expect(out.toString(), 'Final answer.');
    });
  });

  group('AiClient', () {
    test('extractTextFromDecoded supports Ollama, OpenAI, and custom JSON', () {
      expect(
        AiClient.extractTextFromDecoded({
          'message': {'content': 'Hello'},
        }),
        'Hello',
      );
      expect(
        AiClient.extractTextFromDecoded({
          'choices': [
            {
              'delta': {'content': 'World'},
            },
          ],
        }),
        'World',
      );
      expect(AiClient.extractTextFromDecoded({'response': 'Fast'}), 'Fast');
      expect(AiClient.extractTextFromDecoded({'answer': 'Custom'}), 'Custom');
    });

    test(
      'streams Ollama NDJSON chunks and strips think rejection cleanly',
      () async {
        var calls = 0;
        final client = AiClient(
          clientFactory: () => MockClient.streaming((
            request,
            bodyStream,
          ) async {
            calls++;
            final reqBody = await bodyStream.bytesToString();
            final jsonReq = jsonDecode(reqBody) as Map<String, dynamic>;
            if (jsonReq.containsKey('think')) {
              return http.StreamedResponse(
                Stream.value(utf8.encode('{"error":"unknown field think"}')),
                400,
              );
            }
            final lines = [
              '{"message":{"content":"Hello "},"done":false}\n',
              '{"message":{"content":"Abhinav."},"done":true}\n',
            ];
            return http.StreamedResponse(
              Stream.fromIterable(lines.map(utf8.encode)),
              200,
            );
          }),
        );

        final chunks = await client
            .askStream(
              question: 'Hi',
              settings: const JarvisSettings(
                provider: AiProvider.custom,
                customEndpoint: 'http://127.0.0.1:11434/api/chat',
                customModel: 'llama3.2:1b',
              ),
              apiKey: '',
              isCancelled: () => false,
            )
            .toList();

        expect(calls, 2);
        expect(chunks.join(), 'Hello Abhinav.');
        client.dispose();
      },
    );

    test('never throws when endpoint is completely unreachable', () async {
      final client = AiClient(
        clientFactory: () => MockClient((_) async {
          throw Exception('Connection refused');
        }),
      );

      final chunks = await client
          .askStream(
            question: 'what time is it?',
            settings: const JarvisSettings(
              provider: AiProvider.custom,
              customEndpoint: 'http://127.0.0.1:11434/api/chat',
            ),
            apiKey: '',
            isCancelled: () => false,
          )
          .toList();

      expect(chunks.join(), contains('It is '));
      client.dispose();
    });

    test(
      'allows consecutive Ollama requests with the same client factory',
      () async {
        var calls = 0;
        final client = AiClient(
          clientFactory: () => MockClient.streaming((
            request,
            bodyStream,
          ) async {
            calls++;
            await bodyStream.drain<void>();
            final line =
                '{"message":{"content":"Answer '
                '${calls.toString()}"},"done":true}\n';
            return http.StreamedResponse(Stream.value(utf8.encode(line)), 200);
          }),
        );

        final settings = const JarvisSettings(
          provider: AiProvider.custom,
          customEndpoint: 'http://127.0.0.1:11434/api/chat',
          customModel: 'llama3.2:1b',
        );

        final first =
            (await client
                    .askStream(
                      question: 'first',
                      settings: settings,
                      apiKey: '',
                      isCancelled: () => false,
                    )
                    .toList())
                .join();
        final second =
            (await client
                    .askStream(
                      question: 'second',
                      settings: settings,
                      apiKey: '',
                      isCancelled: () => false,
                    )
                    .toList())
                .join();

        expect(first, 'Answer 1');
        expect(second, 'Answer 2');
        expect(calls, greaterThanOrEqualTo(2));
        client.dispose();
      },
    );
  });

  group('Single Settings Page UI', () {
    testWidgets('opens unified settings page with all sections on one page', (
      tester,
    ) async {
      await tester.pumpWidget(const JarvisApp());
      await tester.pump(const Duration(milliseconds: 100));

      final settingsBtn = find.byTooltip('Settings');
      expect(settingsBtn, findsOneWidget);

      await tester.tap(settingsBtn);
      await tester.pumpAndSettle();

      expect(find.text('SETTINGS'), findsOneWidget);
      expect(find.text('AI CONNECTION & OLLAMA'), findsOneWidget);

      final listFinder = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('SPEED & STREAMING'),
        300,
        scrollable: listFinder,
      );
      expect(find.text('SPEED & STREAMING'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('VOICE & SPEECH'),
        300,
        scrollable: listFinder,
      );
      expect(find.text('VOICE & SPEECH'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('SAVE SETTINGS'),
        300,
        scrollable: listFinder,
      );
      expect(find.text('APPEARANCE & ABOUT'), findsOneWidget);
      expect(find.text('SAVE SETTINGS'), findsOneWidget);
    });
  });
}
