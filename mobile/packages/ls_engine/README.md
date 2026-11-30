# ls_engine

iOS half of the Lossless Studio video engine (Swift, AVFoundation). It implements the same
method/event channel API as the Android engine in `mobile/android/.../Engine.kt`:

| Android (Kotlin, Media3)        | iOS (Swift, AVFoundation)                 |
|---------------------------------|-------------------------------------------|
| `Engine.kt` channel + pickers   | `LsEnginePlugin.swift`                    |
| `Media.kt` probe / thumbnails   | `Media.swift`                             |
| `EditGraph.kt` spec / planner   | `Spec.swift`, `Composer.swift`            |
| Media3 effects + overlays       | `Compositor.swift` (Core Image)           |
| `Preview.kt` CompositionPlayer  | `Preview.swift` (AVPlayer -> texture)     |
| Transformer export              | `Exporter.swift` (AVAssetExportSession)   |
| `Tools.kt` reverse / freeze / voice | `Tools.swift`                        |
| `Captions.kt` (whisper.cpp, NDK)  | `SpeechCaptions.swift` (Apple Speech)   |
| `DenoiseProcessor` (RNNoise)     | `NoiseTap.swift` (RNNoise via MTAudioProcessingTap) |
| `Stabilizer.kt` shake analysis  | `Stabilizer.swift` (AVAssetReader)        |
| `View360Effect` (GL shader)     | `Reframe360.swift` (Core Image warp kernel) |

`Sources/rnnoise` is RNNoise 0.1.1 (BSD), compiled by both the Swift package and the Android
CMake build.
