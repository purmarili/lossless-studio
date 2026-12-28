# Lossless Studio for Android and iPhone

One Flutter app for both phones. The screens are shared Dart code (`lib/`). The video work is done
natively on each platform, using the phone's own video system and hardware encoders:

| | Android | iPhone |
|---|---|---|
| Engine | Media3 (Kotlin), `android/app/src/main/kotlin/.../` | AVFoundation (Swift), `packages/ls_engine/ios/` |
| Preview | CompositionPlayer → Flutter texture | AVPlayer + custom compositor → Flutter texture |
| Lossless export | Media3 transmux / trim optimization | `AVAssetExportPresetPassthrough` |
| Re-encoded export | Media3 Transformer (H.264/HEVC) | `AVAssetExportSession` (HEVC/H.264 highest quality) |
| Saved to | Gallery › Movies/Lossless Studio | Photos |

## Features

Timeline with a fixed centre playhead, pinch zoom and trim handles; split, speed from 0.25x to 200x (above 8x a time-lapse without the clip's own sound), volume and audio
fades, looks and colour adjustments, fade from/to black, blur, sharpen, vignette, zoom / Ken Burns /
crop, rotate, flip, fit / fill, freeze frame, reverse, duplicate, reorder; transitions between
clips (dissolve, fade to black, flash, slides, zoom); text in five styles with in/out animations;
picture-in-picture overlays (videos and photos); music and recorded voice-overs with fades and
automatic ducking; automatic captions (on-device speech recognition); speech noise reduction;
stabilization of shaky clips; 360° clips shown as a normal view, a fisheye look or a tiny planet; frame shapes (9:16, 1:1, 16:9 …) with a black or blurred background; undo/redo
and autosaved projects. Exports are lossless when nothing needs re-encoding. An animated GIF is
turned into a video clip when it is added (`Gif.kt`, `Gif.swift`). Before an export the app shows
about how large the video will be and how much storage is free.

**Export as an animated GIF**: the export sheet has a **Format** choice (Video / Animated GIF).
For a GIF you choose the width (240 to 640, never larger than the video), 10 to 25 frames per
second and whether it repeats; the sheet shows a rough size and warns when the video is long for a
GIF (3,000 frames is the most). It works in three steps (`lib/gif_export.dart`): the engine
renders the edit as a small video inside the app (`export` with `toFile`), the frames are read
back as RGBA (`frame`) and packed by the GIF writer in `lib/gif.dart` in a background isolate
(palette from the video by median cut, ordered dither only where the palette is not close enough,
only the changed rectangle of each frame stored, LZW), and `saveImage` puts the file into
`Pictures/Lossless Studio` (Android) or Photos (iPhone). `tool/gif_from_raw.dart` runs the same
writer on raw frames on a computer, to compare sizes and quality with FFmpeg.

The **Style** tool of a clip pixelates it (you choose how many pixels the whole picture has: 1, 4,
8 … up to 65,536) or gives it a look: glitch, VHS,
film grain, poster, sketch, negative or mirror; both can be copied to all clips. The export sheet
has a **Quality** choice for re-encoded exports (Automatic, Smaller file, Balanced, High, or a
custom bit rate) and shows the recommended upper limit. On iPhone the system encoder chooses the
bit rate itself, so there the choice is an upper limit and the default is the highest quality.
When a few added clips are landscape while the rest are portrait (or the reverse), the app says so
and offers to rotate them.

On iPhone an export only runs while the app is on screen: iOS does not let an app draw video in
the background. The screen is kept on during an export, and an export that was interrupted starts
again by itself when the user comes back.

On Android, edits with transitions, overlays or a time-lapse (faster than 8x) are previewed from a quick low-resolution render
made in the background (Media3's multi-layer preview player is not reliable yet); everything else
previews live. On iPhone, AVPlayer plays every edit live.

Both engines implement the same channel API (`lossless_studio/engine`, `lossless_studio/events`)
and read the same JSON edit description (`buildSpec()` in `lib/spec.dart`).

**Status:** Android has been tested end to end on the emulator. The iPhone engine is written but
has **not been compiled or run yet**: that needs a Mac. Expect a few compile fixes on the first build.

## Android

Requirements: Flutter 3.50+, Android SDK 36, JDK 17, plus NDK 28.2 and CMake 3.22.1 (SDK Manager ›
SDK Tools). The native part (whisper.cpp for captions, RNNoise) is built by Gradle; the first build
downloads whisper.cpp, so it needs internet.

```
cd mobile
flutter run                       # on a connected phone or emulator
flutter build apk --release       # installable APK
flutter build appbundle           # .aab for Google Play
```

## iPhone

You need a Mac with Xcode 26 or newer (Xcode only runs on macOS). On the Mac:

```
git clone https://github.com/purmarili/lossless-studio.git
cd lossless-studio/mobile
flutter pub get
open ios/Runner.xcworkspace
```

1. In Xcode select **Runner › Signing & Capabilities** and choose your Team. A free Apple ID is
   enough to run on your own iPhone; publishing needs the Apple Developer Program ($99/year).
2. Connect the iPhone, enable **Developer Mode** on it (Settings › Privacy & Security), then:

   ```
   flutter run                    # debug on the phone
   flutter build ipa              # release build for App Store Connect / TestFlight
   ```

The iOS simulator also works for most of the app (`flutter run` with a simulator open), but use a
real iPhone to judge video playback and export speed.

No Mac? A cloud build service can compile and sign it, for example Codemagic (free macOS build
minutes each month) or GitHub Actions macOS runners.

### Notes on the iPhone engine

* Picked videos and photos are **copied** into the app (byte for byte, so no quality loss): iOS
  only lends picked files for a moment. Copies no project uses are deleted after a day.
* Photos become a 60-second still video at import, so they behave exactly like clips.
* Lossless export: untouched clips from the same camera are joined with passthrough. Unlike
  Android, a trimmed clip stays lossless too: AVFoundation keeps the keyframes and trims with an
  edit list.
* Re-encoded exports are drawn in 8-bit: HDR footage is converted to standard range when effects,
  text or music force a re-encode. Lossless exports keep HDR and Dolby Vision untouched.
