# Dictation Mac

A native macOS dictation app in development. Hold a shortcut, speak, release, and get punctuated text in the app you were using. The initial focus is Brazilian Portuguese and English. The MVP prioritizes cloud transcription using an explicit opt-in and the user's API key; local processing remains a separate option.

**Status:** early development; no downloadable release. The menu-bar build records a clip on explicit Start/Stop (or the automatic stop at 30 s). Cloud transcription requires an OpenAI API key, consent and confirmation of the first upload. The saved key is read from the Keychain once per app run, on the first upload; with the build signed by a stable identity (`scripts/build-app.sh`), "Always Allow" avoids further prompts. Launching, opening menus and recording never touch the Keychain. Every clip discarded for a reason the user did not choose raises a macOS notification with the reason (a beep and an alert icon if notifications are not allowed). Automated cloud tests use fake transport only; there has been no verified speech-to-text round trip against the real API. The latest physical capture opened the system-default line input and captured silence; selecting and testing the active mic is still pending. Transcribed text is copied to the clipboard automatically (switchable in the menu); direct insertion into the focused field is tracked in #12.

- [Product roadmap and engineering plan (PT-BR)](docs/plan.md)
- [Cloud transcription: consent, key and status (PT-BR)](docs/cloud-transcription.md)
- [Public backlog](https://github.com/mruniverse/dictation-mac/issues)

## Reproduce the offline smoke test

On macOS, use Python 3, `whisper-cli`, `ffmpeg`, the installed Luciana pt-BR system voice, and a trusted local multilingual whisper.cpp model. Run `python3 Probes/whisper_smoke.py /path/to/ggml-small.bin`. The probe checks exact text and punctuation and confirms one model load per three-clip batch. It creates transient synthetic audio; do not publish those clips. Batch elapsed time is not interactive latency.

One non-negotiable baseline: dictating into a terminal must never run a command on your behalf. This repository is public; a redistribution license has not been selected.
