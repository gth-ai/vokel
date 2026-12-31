# Third-Party Notices

Vokel is licensed under the GNU General Public License, version 3 or later (see `LICENSE`).
Vokel began as an iOS and iPadOS adaptation of [TinyDictate](https://github.com/caliperdynamics/TinyDictate)
(GNU GPL-3.0-or-later, v0.2.1), substantially expanded with background recording, real-time offline
translation, on-device contextual homophone refinement, local audio recording, meeting mode with
hierarchical on-device meeting minutes, iPadOS split layouts, and 6-language UI localization.

## tinyasr & tinylid

Vokel links [tinyasr](https://github.com/dkaraush/tinyasr) statically and bundles its INT4 model files
(`en-es-it-pt.tzf`, `fr-de.tzf`, `tinylid.bin`, `tinypar.tpar`).

- License: GNU GPL v3.0 or later (`LICENSE`), with an additional permission for App Store distribution
  (`LICENSES/tinyasr-LICENSE-EXCEPTION.md`).
- Source code: https://github.com/dkaraush/tinyasr
- Model repository: https://huggingface.co/TelegramMessenger/TinyASR
- Models were trained primarily on YODAS v3 (ESPnet, CC BY 3.0):
  https://huggingface.co/datasets/espnet/yodas3

## Silero VAD

Voice activity detection uses [Silero VAD](https://github.com/snakers4/silero-vad) (`silero_vad.onnx`).

- License: MIT (`LICENSES/silero-vad-LICENSE.txt`).
- Copyright (c) 2020-present Silero Team.

## Speaker Diarization CoreML Models (PyAnnote + WeSpeaker)

On-device speaker diarization uses modified CoreML conversions published by
[Fluid Inference](https://huggingface.co/FluidInference/speaker-diarization-coreml):

- `pyannote_segmentation.mlmodelc`: CoreML conversion of [pyannote/segmentation-3.0](https://huggingface.co/pyannote/segmentation-3.0)
  (Copyright (c) 2023 CNRS, MIT License).
- `wespeaker_int8.mlmodelc`: 8-bit palettized CoreML conversion of
  [pyannote/wespeaker-voxceleb-resnet34-LM](https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM)
  wrapping WeSpeaker VoxCeleb ResNet34-LM (CC-BY-4.0 License).

## Apple System Frameworks

Vokel uses native iOS/iPadOS system frameworks: SwiftUI, AVFoundation, CoreML, Accelerate,
NaturalLanguage, Speech, Translation, FoundationModels, BackgroundTasks, AppIntents,
ActivityKit, WidgetKit, and UniformTypeIdentifiers.
