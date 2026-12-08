# J.A.R.V.I.S Flutter

![J.A.R.V.I.S logo](assets/jarvis-icon.png)

A minimal cross-platform voice assistant with a spinning arc reactor, voice commands, selectable voice/text/both replies, dark mode, and secure API-key storage.

Created by Abhinav. Add a provider key in Settings, choose a reply style, then type a prompt or tap the microphone. Tap Stop or say "stop" to interrupt.

## Setup

Install Flutter, then run:

```sh
flutter create --platforms=android,ios,web,windows,macos,linux --project-name jarvis .
flutter pub get
dart run flutter_launcher_icons
flutter run
```

Open the connection settings to select OpenAI, Gemini, Claude, or a custom OpenAI-compatible API. Each provider's key is saved separately in platform secure storage. The built-in provider models are `gpt-4o-mini`, `gemini-3.5-flash`, and `claude-sonnet-4-6`; custom endpoints use a chat-completions URL and model ID.

Native voice replies use Microsoft Edge TTS `en-US-ChristopherNeural`. Web uses the browser's built-in English speech synthesis because the Edge TTS Flutter package does not support web. Speech recognition uses the device speech service. The prompt field is hidden until its toggle is tapped; the microphone button stays at the lower right. Tap Stop or tap the microphone and say "stop," "stop speaking," "cancel," or "be quiet" to interrupt an answer.

## iOS unsigned IPA

Push to GitHub or run the **Build unsigned iOS IPA** workflow manually under Actions. The workflow builds without code signing, packages `Jarvis-unsigned.ipa`, and uploads it as an artifact. An unsigned IPA needs signing before standard iPhone installation.

## Windows and web builds

The **Build Windows app** workflow packages the Windows release in `Jarvis-Windows.zip`. The **Build web app** workflow uploads the production web files as the `Jarvis-Web` artifact. Both run on pushes that change app code or can be started manually from the Actions tab.
