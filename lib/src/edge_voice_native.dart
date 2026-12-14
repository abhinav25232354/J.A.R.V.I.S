import 'dart:typed_data';

import 'package:edge_tts/edge_tts.dart';

Future<Uint8List> synthesize(String text, {required double speed}) {
  final percent = ((speed - 1.0) * 100).round().clamp(-50, 100);
  final rate = percent >= 0 ? '+$percent%' : '$percent%';
  return Communicate(
    text: text,
    voice: 'en-US-ChristopherNeural',
    rate: rate,
  ).toBytes();
}
