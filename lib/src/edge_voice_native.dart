import 'dart:typed_data';

import 'package:edge_tts/edge_tts.dart';

Future<Uint8List> synthesize(String text) =>
    Communicate(text: text, voice: 'en-US-ChristopherNeural').toBytes();
