<p align="center">
  <img src="docs/icon.png" width="128" alt="whisp">
</p>

<h1 align="center">whisp</h1>

<p align="center">
  <b>Private, on-device dictation, meeting notes and file transcription for macOS.</b><br>
  Hold a key, speak, and your words appear in whatever app you're using.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2026%2B-lightgray?style=flat-square&logo=apple&logoColor=white&labelColor=555555" alt="macOS 26+">
  &nbsp;
  <img src="https://img.shields.io/github/v/release/slava-makeenko/whisp?style=flat-square&label=release&color=007AFF" alt="Release">
  &nbsp;
  <img src="https://img.shields.io/github/downloads/slava-makeenko/whisp/total?style=flat-square&label=downloads&color=34C759" alt="Downloads">
  &nbsp;
  <img src="https://img.shields.io/github/stars/slava-makeenko/whisp?style=flat-square&color=FF9F0A" alt="Stars">
</p>

<p align="center">
  <a href="https://github.com/slava-makeenko/whisp/releases/latest">
    <img src="https://img.shields.io/badge/%E2%AC%87%20Download-Latest%20Release-007AFF?style=for-the-badge&logo=apple&logoColor=white&labelColor=3a3a3a" alt="Download Latest Release">
  </a>
</p>

---

**whisp** turns your voice into text anywhere on your Mac. Press your hotkey, talk, and
what you say is transcribed **on-device** and inserted straight into your editor, your
email, your chat — no cloud, no account, no 500 MB Electron bundle. The whole thing is
native Swift and about **15 MB**.

## Why whisp

- 🔒 **Private** — speech is transcribed on your Mac and never leaves it.
- ⚡ **Fast & tiny** — native, ~15 MB, ready instantly.
- 🌍 **Works everywhere** — types into any app, just like a keyboard.
- ✨ **Optional AI cleanup** — strip filler words or reformat for email / chat / code.
  Basic clean-up runs on-device with no API key.

## Features

- **Meetings without a bot** — record your microphone and the call's sound from any app, get a
  transcript split by speaker, and keep the audio. A recording survives even a crash.
- **Find any moment** — ⌘K searches dictations, files and meetings at once and opens the exact line;
  click the time next to it to hear it.
- **Meeting notes** — every meeting is also saved as a Markdown file, in a folder you choose.
- **Files** — drop audio or video to get a transcript, plain or by speaker with timecodes.
- **Four on-device engines** — [TinyASR](https://github.com/dkaraush/tinyasr) by Telegram
  (default for Russian, English and Ukrainian; built in, nothing to download), FluidAudio Parakeet
  (its backup and the default for other languages), WhisperKit, and whisper.cpp.
- **Flexible hotkey** — *Toggle*, *Push-to-Talk*, or *Hybrid* (double-tap to toggle, hold
  to talk). Use a single modifier (🌐 fn / ⌃ / ⌥ / ⌘) or any key combo.
- **Notch indicator** — a Dynamic-Island-style pill under the menu bar while you record.
- **Formatting modes** — *Auto* (adapts to the focused app), *Clean-up*, *Email*,
  *Message*, *Code*, *Custom*. Only text is ever sent to an LLM — never audio.
- **Power Mode** — per-app formatting rules.
- **Command Mode** — select text, dictate an instruction ("make it shorter", "translate
  to English"), and whisp rewrites it in place.
- **Multilingual** — recognize several languages at once (e.g. English + Русский).
- **Make it yours** — four color themes, light and dark, and interface language
  (System / English / Русский).
- **Stays out of the way** — lives in the menu bar and keeps running with the window closed.

## How it works

1. **Press your hotkey** — a pill appears under the notch.
2. **Speak** — whisp records and transcribes on-device, trimming silence automatically.
3. **Done** — your text, optionally cleaned up, is pasted into the active app.

## Build it yourself

Requires macOS 26+, Xcode 26.x, and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
(`brew install xcodegen`).

```sh
xcodegen generate          # generate whisp.xcodeproj from project.yml
xcodebuild -project whisp.xcodeproj -scheme whisp -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
swift test                 # run the core test suite

packaging/build-dmg.sh     # → a styled, self-contained ~/Desktop/whisp.dmg
```

Private unsigned auto-updates are documented in [`docs/sparkle-updates.md`](docs/sparkle-updates.md).

On first launch whisp asks for **Microphone** (to record) and **Accessibility** (to paste
text into other apps).

## License

Personal project — all rights reserved.

Includes [tinyasr](https://github.com/dkaraush/tinyasr) and its models (Apache License 2.0; trained on
[YODAS v3](https://huggingface.co/datasets/espnet/yodas3), CC BY 3.0) and
[Silero VAD](https://github.com/snakers4/silero-vad) (MIT).
