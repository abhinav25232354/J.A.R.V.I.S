import 'package:edge_tts/edge_tts.dart';

Future<List<int>> synthesize(String text) =>
    Communicate(text: text, voice: 'en-US-ChristopherNeural').toBytes();
