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
