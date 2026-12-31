# Vokel

**On-device voice dictation, offline system keyboard, real-time offline translation, local neural speaker diarization, and Meeting Mode with structured per-participant minutes for iPhone and iPad.**

100% local processing. No accounts, no cloud servers, and no audio ever leaves your device.

## Screenshots

### Core Dictation, Minutes & Themes (iPhone)

<table>
  <tr>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-dictate-dark.png" alt="Vokel iPhone Dictate screen in Dark Ink theme" width="210" /><br />
      <sub><strong>Dictate (Dark Ink)</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-meeting-minutes-dark.png" alt="Vokel iPhone on-device Meeting Minutes in Dark Ink theme" width="210" /><br />
      <sub><strong>Meeting Minutes</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-history-dark.png" alt="Vokel iPhone History screen with meetings and bilingual dictations" width="210" /><br />
      <sub><strong>History</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-dictate-light.png" alt="Vokel iPhone Dictate screen in Light Cream theme" width="210" /><br />
      <sub><strong>Light Cream Theme</strong></sub>
    </td>
  </tr>
</table>

### Diarization, Per-Participant Minutes, Cross-Device Import & Offline Keyboard (iPhone)

<table>
  <tr>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-diarization-prepare-dark.png" alt="Vokel on-device CoreML voice diarization and participant naming sheet" width="210" /><br />
      <sub><strong>Voice Diarization &amp; Naming</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-participants-minutes-dark.png" alt="Vokel per-participant meeting minutes with achievements, objectives, and commitments" width="210" /><br />
      <sub><strong>Per-Participant Minutes</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-import-dark.png" alt="Vokel cross-device .vokel package and separate audio/transcript import sheet" width="210" /><br />
      <sub><strong>Cross-Device Import</strong></sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/iphone-keyboard-dark.png" alt="Vokel offline system keyboard inside iOS Messages with live Dynamic Island standby countdown" width="210" /><br />
      <sub><strong>Offline System Keyboard</strong></sub>
    </td>
  </tr>
</table>

### iPad Pro (`NavigationSplitView`)

<p align="center">
  <img src="docs/screenshots/ipad-meeting-dark.png" alt="Vokel on iPad Pro with NavigationSplitView history sidebar and per-participant on-device meeting minutes" width="760" /><br />
  <sub><strong>iPad Pro:</strong> History sidebar paired with full local meeting minutes (Executive Summary, Per-Participant Achievements/Objectives/Commitments, Key Points, Decisions, clickable timestamped Action Items, and built-in audio player).</sub>
</p>

## Highlights

- **Real-time on-device transcription**: powered by [tinyasr](https://github.com/dkaraush/tinyasr) (INT4 quantized models, Silero VAD, TinyLID multilingual auto-detection, TinyPar paragraphing) with optional Apple Speech fallback on iOS 26+.
- **Offline System Keyboard (`VokelKeyboard`)**:
  - Dictate and live-translate offline inside any iOS app (Messages, Mail, Telegram, Notes, Safari) over a local App Group loopback bridge (`127.0.0.1` + ephemeral Keychain token).
  - Arm or stop the 15-minute standby bridge directly from **Control Center** without leaving your current app, with live countdown status in the **Dynamic Island** and on the Lock Screen.
- **Runs while locked**:
  - Background audio capture (`UIBackgroundModes: audio`) continues seamlessly when your iPhone or iPad screen is locked or when switching apps.
  - Native iOS 26 **`BGContinuedProcessingTask`** (`UIBackgroundModes: processing`) plus atomic block-by-block disk checkpoints keep multi-hour meeting reports, local diarization, and refined re-transcription running while locked and allow instant 1-tap **Resume** if iOS suspends execution.
- **Real-time offline translation & local speech readout**:
  - Live coalescing translation across all 6 bundled languages using Apple's on-device `Translation` framework.
  - Built-in **offline voice readout** (`AVSpeechSynthesizer`) with regional voice matching, speed presets, and optional auto-speak for translated output.
- **Contextual homophone refinement**: optional on-device Apple `FoundationModels` proofreading guarded by a deterministic phonetic verifier (fixes clear homophones without paraphrasing, always 1-tap undoable).
- **On-device neural speaker diarization & refined re-transcription**:
  - 100% local CoreML speaker separation using **PyAnnote 3.0** segmentation + **WeSpeaker ResNet34-LM INT8** embeddings running on the Apple Neural Engine.
  - Audition each detected voice with solo 5-second clips, rename or assign speakers, and optionally run full-context TinyASR beam re-transcription seeded with your meeting participants and domain glossary.
- **Meeting Mode & fact-ledger structured minutes**:
  - Multilingual code-switching across active meeting languages (e.g. FR/EN, ES/EN) using on-device `TinyLID`, tagging each timestamped segment cleanly.
  - Disk-backed rotating `CAF` write-ahead journal -> compact `.m4a` AAC (~360 KB/min) with automatic crash recovery on relaunch so multi-hour meetings keep flat memory usage.
  - Pause/resume, phone-call interruption recovery, and 1-tap timestamped markers (also triggered via the iPhone Action Button during an active meeting).
  - Lossless Swift **Fact Ledger** + hierarchical on-device Apple `FoundationModels` synthesis (**Auto**, **Standard**, and **Roundtable / Per-Speaker** templates) producing **Executive Summary**, per-participant **Achievements / Objectives / Commitments**, **Key Points**, **Decisions**, **Recommendations**, and interactive **Action Items** with clickable segment-level audio timestamps.
- **Cross-device `.vokel` transfer & multi-source import**:
  - Export and import portable `.vokel` packages (manifest, transcript, segments, markers, speaker profiles, and `.m4a` audio protected by streaming SHA-256 checksums) over AirDrop or Files, e.g. record a meeting on an iPad and generate Apple Intelligence minutes on an iPhone.
  - Also import external audio files (`.m4a`, `.mp3`, `.wav`, `.caf`) and/or plain text or Markdown transcripts (`.txt`, `.md`).
- **Personal vocabulary**: add custom proper nouns and acronyms, or learn from your edits locally.
- **iPhone & iPad native layout**: compact iPhone navigation stack, iPad side-by-side bilingual workspace and `NavigationSplitView` history, Dynamic Type up to Accessibility sizes, and WCAG AA contrast in Dark Ink and Light Cream themes.
- **6-language interface**: full localization in **English, French, Spanish, German, Italian, and Portuguese** (`Localizable.xcstrings`, `InfoPlist.xcstrings`, `AppShortcuts.xcstrings`).

## Requirements

- macOS with **Xcode 26+** (iOS / iPadOS 26.0 deployment target)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- [Rust](https://rustup.rs/) (`rustup`) to compile `TinyASR.xcframework` for iOS arm64 & Simulator arm64
- On-device contextual refinement and meeting minutes require an Apple Intelligence-compatible device running iOS/iPadOS 26+. Core dictation, offline keyboard, live transcription, speaker diarization, `.vokel` import/export, offline translation, and local voice readout work independently.

## Quick Start (Build from Source)

1. Clone the repository, download upstream TinyASR INT4 + SHA-256 verified CoreML diarization models, and build `TinyASR.xcframework`:

   ```bash
   git clone https://github.com/gth-ai/vokel.git
   cd vokel
   ./scripts/setup.sh
   ```

2. Configure local signing (gitignored):

   ```bash
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   # Edit Config/Local.xcconfig and set your Apple Developer DEVELOPMENT_TEAM
   ```

3. Open `Vokel.xcodeproj` in Xcode, pick your iPhone, iPad, or Simulator, and press **`⌘R`**.

4. Run unit and UI tests from Xcode (`⌘U`) or CLI:

   ```bash
   xcodebuild test \
     -project Vokel.xcodeproj \
     -scheme Vokel \
     -destination 'platform=iOS Simulator,name=iPhone 17' \
     -only-testing:VokelTests \
     CODE_SIGNING_ALLOWED=NO
   ```

## Action Button, Control Center & Shortcuts

On iPhone models with an Action Button (iOS 26+), you can trigger Vokel in two ways:
- **Controls (fastest)**: go to **Settings > Action Button > Controls > Choose a Control > Vokel** (`Dictate` or `Vokel Keyboard`, also available in **Control Center** and on the **Lock Screen**).
- **Shortcut**: go to **Settings > Action Button > Shortcut** and select **Dictate with Vokel**.

Behavior:
- **Dictate**: when idle, opens Vokel and starts/stops local dictation; during an active Meeting, drops a timestamped marker without interrupting recording.
- **Vokel Keyboard (Control Center)**: arms or stops the offline keyboard audio bridge directly in the background without leaving your current app.

## Architecture Overview

- `App/Sources/Core/`: `TinyASRBridge`, `AppleSpeechEngine`, `AudioRecorder`, `AudioStorage` (rotating CAF write-ahead journal + AAC encoding + playback), `LocalSpeakerDiarizer` (CoreML PyAnnote 3.0 + WeSpeaker INT8), `TranslationEngine` (latest-wins coalescing worker), `SpeechReadoutController` (offline TTS), `ContextRefiner` (phonetic guard), `MeetingController`, `MeetingReportGenerator` (Swift Fact Ledger + hierarchical `@Generable` minutes + Markdown export), `MeetingBackgroundRunner` (iOS 26 `BGContinuedProcessingTask` + atomic disk checkpoints), `VokelTransferService` (`.vokel` streaming SHA-256 package import/export), `KeyboardSessionServer` (local loopback bridge for `VokelKeyboard`), `DictationController`, `VocabularyStore`, `L10n`.
- `App/Sources/Views/`: `RootTabView`, `DictateView`, `HistoryView`, `RecordDetailView`, `MeetingSetupSheet`, `MeetingRecordingView`, `MeetingPrepareSheet`, `ImportRecordingView`, `SettingsView`, `VocabularyView`, `WaveformView`.
- `Keyboard/`: custom iOS keyboard extension (`VokelKeyboard`) with live local transcription, inline translation, and full Dark Ink / Light Cream theming.
- `Controls/`: Control Center widgets (`VokelControls`: `Dictate`, `Vokel Keyboard`) and Dynamic Island / Lock Screen Live Activity.
- `App/Resources/Localization/`: `Localizable.xcstrings`, `InfoPlist.xcstrings`, `AppShortcuts.xcstrings` (`en`, `fr`, `es`, `de`, `it`, `pt`).
- `DESIGN.md`: design system tokens and layout budgets.

## License & Third-Party Notices

Vokel is licensed under the **GNU General Public License v3.0 or later** ([LICENSE](LICENSE)).
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full upstream attributions to:
- [caliperdynamics/TinyDictate](https://github.com/caliperdynamics/TinyDictate) (GNU GPL-3.0-or-later)
- [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr) (GNU GPL-3.0-or-later with App Store exception; models trained on YODAS v3, CC BY 3.0)
- [snakers4/silero-vad](https://github.com/snakers4/silero-vad) (MIT)
- [pyannote/segmentation-3.0](https://huggingface.co/pyannote/segmentation-3.0) (MIT) and [WeSpeaker VoxCeleb ResNet34-LM](https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM) (CC-BY-4.0), CoreML conversions by [Fluid Inference](https://huggingface.co/FluidInference/speaker-diarization-coreml)
