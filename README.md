# Vokel

**On-device voice dictation, real-time offline translation, and Meeting Mode with local structured minutes for iPhone and iPad, by [Acadie Intelligent Inc.](https://www.acadieintelligent.ca).**

100% local processing. No accounts, no cloud servers, and no audio ever leaves your device.

## Screenshots

### iPhone (Dark Ink default & Light Cream theme)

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

### iPad Pro (`NavigationSplitView`)

<p align="center">
  <img src="docs/screenshots/ipad-meeting-dark.png" alt="Vokel on iPad Pro with NavigationSplitView history sidebar and full on-device meeting minutes" width="760" /><br />
  <sub><strong>iPad Pro:</strong> History sidebar paired with full local meeting minutes (Executive Summary, Key Points, Decisions, interactive Action Items, timestamped Markers, and built-in audio player).</sub>
</p>

## Highlights

- **Acadie Intelligent design language**: Dark Ink (`#0A0F14`) default signature surface with optional Light Cream (`#E8E4DB`), disciplined Amber (`#D4A853`) and Teal (`#3B82C4`) two-pole accents, and tabular monospaced metrics.

- **Real-time on-device transcription**: powered by [tinyasr](https://github.com/dkaraush/tinyasr) (INT4 quantized models, Silero VAD, TinyLID auto FR/EN detection, TinyPar paragraphing) with optional Apple Speech fallback on iOS 26+.
- **Runs while locked**: background audio capture (`UIBackgroundModes: audio`) and background finalization continue seamlessly when your iPhone or iPad screen is locked or when switching apps.
- **Real-time offline translation**: live coalescing translation across all 6 bundled languages using Apple's on-device `Translation` framework.
- **Contextual homophone refinement**: optional on-device Apple `FoundationModels` proofreading guarded by a deterministic phonetic verifier (fixes clear homophones without paraphrasing, always 1-tap undoable).
- **Meeting Mode & structured minutes**:
  - Disk-backed continuous audio capture (`CAF` -> compact `.m4a` AAC, ~360 KB/min) so multi-hour meetings keep flat memory usage.
  - Pause/resume, phone-call interruption recovery, live timestamped segments, and 1-tap markers (also triggered via the iPhone Action Button during an active meeting).
  - Hierarchical block-by-block on-device meeting minutes (**Executive Summary**, **Key Points**, **Decisions**, interactive **Action Items** checklist) plus native `.md` Markdown and `.m4a` audio export.
- **Personal vocabulary**: add custom proper nouns and acronyms, or learn from your edits locally.
- **iPhone & iPad native layout**: compact iPhone navigation stack, iPad side-by-side bilingual workspace and `NavigationSplitView` history, Dynamic Type up to Accessibility sizes, and WCAG AA contrast in light and dark modes.
- **6-language interface**: full localization in **English, French, Spanish, German, Italian, and Portuguese** (`Localizable.xcstrings`, `InfoPlist.xcstrings`, `AppShortcuts.xcstrings`).

## Requirements

- macOS with **Xcode 26+** (iOS / iPadOS 26.0 deployment target)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- [Rust](https://rustup.rs/) (`rustup`) to compile `TinyASR.xcframework` for iOS arm64 & Simulator arm64
- On-device contextual refinement and meeting minutes require an Apple Intelligence-compatible device running iOS/iPadOS 26+. Core dictation, live transcription, audio recording, and offline translation work independently.

## Quick Start (Build from Source)

1. Clone the repository and fetch upstream models + build `TinyASR.xcframework`:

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

On iPhone models with an Action Button (iOS 26+), you can trigger Vokel in either of two ways:
- **Controls (fastest)**: go to **Settings > Action Button > Controls > Choose a Control > Vokel (`Dictate`)** (also available in **Control Center** and on the **Lock Screen**).
- **Shortcut**: go to **Settings > Action Button > Shortcut** and select **Dictate with Vokel**.

Behavior:
- When idle: opens Vokel and starts/stops local dictation immediately.
- During an active Meeting: drops a timestamped marker without interrupting recording.

## Architecture Overview

- `App/Sources/Core/`: `TinyASRBridge`, `AppleSpeechEngine`, `AudioRecorder`, `AudioStorage` (disk streaming + AAC encoding + playback), `TranslationEngine` (latest-wins coalescing worker), `ContextRefiner` (phonetic guard), `MeetingController`, `MeetingReportGenerator` (hierarchical chunked `@Generable` minutes + Markdown export), `DictationController`, `VocabularyStore`, `L10n`.
- `App/Sources/Views/`: `RootTabView`, `DictateView`, `HistoryView`, `RecordDetailView`, `MeetingSetupSheet`, `MeetingRecordingView`, `SettingsView`, `VocabularyView`, `WaveformView`.
- `App/Resources/Localization/`: `Localizable.xcstrings`, `InfoPlist.xcstrings`, `AppShortcuts.xcstrings` (`en`, `fr`, `es`, `de`, `it`, `pt`).
- `DESIGN.md`: design system tokens and layout budgets.

## License & Third-Party Notices

Vokel is licensed under the **GNU General Public License v3.0 or later** ([LICENSE](LICENSE)).
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full upstream attributions to:
- [caliperdynamics/TinyDictate](https://github.com/caliperdynamics/TinyDictate) (GNU GPL-3.0-or-later)
- [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr) (GNU GPL-3.0-or-later with App Store exception; models trained on YODAS v3, CC BY 3.0)
- [snakers4/silero-vad](https://github.com/snakers4/silero-vad) (MIT)
