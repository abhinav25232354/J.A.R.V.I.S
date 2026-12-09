import 'dart:typed_data';

import 'package:edge_tts/edge_tts.dart';

Future<Uint8List> synthesize(String text, {required double speed}) =>
    Communicate(
      text: text,
      voice: 'en-US-ChristopherNeural',
      rate: '+${((speed - 1) * 100).round()}%',
    ).toBytes();
