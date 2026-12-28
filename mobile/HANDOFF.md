# Lossless Studio mobile: where things stand (2026-12-04)

Read this first when picking the work up on another computer. The app itself is described in
[README.md](README.md); the desktop app lives in the repository root.

## Summary

* One Flutter app (`mobile/`) for Android and iPhone. Screens are shared Dart (`lib/`); the video
  engines are native: **Media3 (Kotlin)** on Android, **AVFoundation (Swift)** on iPhone
  (`packages/ls_engine/ios/`). Both read the same JSON edit description built by
  `buildSpec()` in `lib/spec.dart`.
* **Android: feature-complete**, tested on the emulator and on a real phone. On Google Play it is
  in a closed test; production access needs 12 testers for 14 days.
* **iPhone: version 1.0.0 is on the App Store** (released 2026-12-03, app ID 6841953231). The
  engine tests run on a simulator in the cloud for every build; the review recording was the first
  full run on a real iPhone.
* Version 1.1.0 was sent to both stores on 2026-12-05 (App Store review, automatic release;
  Play closed test, build 4): speeds up to 200x (time-lapse),
  animated GIFs as clips, the expected size and free storage before an export, and the fix for
  iPhone exports that failed when the phone locked itself (the screen now stays on; an export
  that iOS interrupts starts again when the app is back on screen, see `Exporter.swift`).
* Version 1.1.0 is live on the App Store. Version 1.2.0 (2026-12-08; iPhone build 9 submitted for
  App Review with automatic release, **Android held back until Google has approved the pending
  Play release**, by the owner's decision): pixelate and styles
  (`PixelateEffect` / `FxEffect` in `Effects.kt`, `style()` and `pixelate()` in `Compositor.swift`;
  the pixel count becomes a grid in `pixelGrid`, `lib/model.dart`),
  an export quality (`qualityBitrate` in `lib/model.dart`; Android sets the encoder's bit rate,
  the iPhone can only hold its preset below a size with `fileLengthLimit`), and a dialog when a
  few added clips lie the other way than the rest (`turnedOtherWay`). Android: engine and UI
  tests pass on the emulator (`integration_test/engine_test.dart`, `ui_test.dart`).
* Version 1.3.0 (2026-12-28; iPhone build 10 submitted for App Review with automatic release, 1.2.0 is live on the App Store; **Android not sent to Play**): export as an animated GIF
  (issue #5). `lib/gif_export.dart` runs it in three steps: the engine renders the edit as a small
  video inside the app (`export` with `toFile`; Android forces H.264 SDR), the frames are read
  back as RGBA (`frame`: `FrameReader` in `Tools.kt` and in `Media.swift`) and packed by the
  writer in `lib/gif.dart` in an isolate, and `saveImage` saves the file to the gallery / Photos.
  Tests: `test/gif_test.dart` (the writer), three GIF tests in `integration_test/engine_test.dart`
  (pass on the Android emulator and on the iOS simulator in the cloud) and two in `ui_test.dart`
  (Android emulator). Not yet tried on a real phone; opening and sharing the finished GIF was not
  exercised by a test.
* What every app can do, what is missing and what is planned: [../FEATURES.md](../FEATURES.md).

## Feature parity with the desktop app

| Feature | Dart UI | Android | iPhone |
|---|---|---|---|
| Timeline, trim, split, speed (0.25x to 200x), volume, reorder, duplicate, undo/redo, autosave | ✅ | ✅ tested | ✅ written |
| Lossless export (stream copy when nothing needs re-encoding) | ✅ | ✅ tested (bit-exact video) | ✅ written (passthrough) |
| Looks / colour, fades, blur, sharpen, vignette, zoom / Ken Burns / crop | ✅ | ✅ tested | ✅ written |
| Rotate, flip, fit/fill, blurred background, frame shapes | ✅ | ✅ tested | ✅ written |
| Transitions (dissolve, black, flash, slides, zoom) | ✅ | ✅ tested | ✅ written |
| Text with styles and in/out animations | ✅ | ✅ tested | ✅ written |
| Picture-in-picture overlays | ✅ | ✅ tested | ✅ written |
| Music, voice-over recording, audio fades, ducking | ✅ | ✅ tested | ✅ written |
| Freeze frame, reverse | ✅ | ✅ tested | ✅ written |
| Auto captions | ✅ | ✅ tested (whisper.cpp, model downloaded on first use) | ✅ written (Apple Speech) |
| Speech noise reduction (RNNoise) | ✅ | ✅ tested (noise floor −22 → −48 dB) | ✅ written (audio tap) |
| Stabilization | ✅ | ✅ tested (analysis vs known shake: corr. 0.98, ~2 px error) | ✅ written |
| 360° reframe (normal / wide / tiny planet) | ✅ | ✅ tested (matches FFmpeg `v360` output) | ✅ written (CIWarpKernel) |

Not on mobile, on purpose:

* **Raw Insta360 two-lens footage** (`.insv`, dual fisheye). Mobile takes stitched
  (equirectangular, 2:1) 360° files only; export from the Insta360 app first.
* **Keyframed 360° camera moves**: the 360° view is one fixed direction per clip. Split the clip
  to change the direction.

## Setting up the other PC

### Android (Windows/macOS/Linux)

1. Install Flutter **3.50** (stable), JDK 17, and Android Studio or the command-line SDK with:
   * Android SDK Platform 36, build tools
   * **NDK 28.2** and **CMake 3.22.1** (SDK Manager › SDK Tools)
2. `git clone https://github.com/purmarili/lossless-studio.git`, then `cd lossless-studio/mobile`
   and `flutter pub get`.
3. Start an emulator (a Pixel image, API 34+). If video preview freezes, start the emulator
   with `-gpu host`; the software GPU stalls Media3. Then `flutter run`.
4. The first build downloads whisper.cpp v1.9.6 through CMake, so it needs internet. Caption models
   (60 MB / 190 MB) download inside the app the first time captions are used.

On the laptop the tools were in `~/dev` (flutter, android-sdk, jdk). Nothing in the repository
depends on that location.

### iPhone (needs a Mac)

See the "iPhone" section of [README.md](README.md): open `ios/Runner.xcworkspace`, pick a signing
team, then `flutter run` on a real iPhone. Things to check on the first build:

* Swift compile errors in `packages/ls_engine/ios/ls_engine/Sources/ls_engine/*.swift`. The code has
  only been reviewed by eye.
* The `rnnoise` C target in `Package.swift` (and the podspec, if CocoaPods is used).
* `Reframe360.swift` uses `CIWarpKernel(source:)`. It is deprecated but still works; it logs a
  warning. If it fails at runtime, port the kernel to a Metal Core Image kernel.
* Test these on a device: captions (the Speech permission prompt), voice-over (the microphone
  prompt), saving to Photos, and lossless export of iPhone HEVC/Dolby Vision clips.

## Cloud builds (no Mac needed to compile)

`.github/workflows/mobile.yml` builds both apps on every push that touches `mobile/`: Android on
Linux, iPhone on a GitHub macOS runner (unsigned, so nothing is published). Read the iPhone job's
"Swift errors and warnings" step for compile errors; the full logs, the Android APK and an iOS
simulator app are attached to the run as artifacts, together with `ios-unsigned-ipa`: an unsigned
`.ipa` that a Windows sideloading tool (Sideloadly, AltStore) can sign with a free Apple ID and
install on your own iPhone over USB (it expires after 7 days). Pushing a workflow file needs a token with the
`workflow` scope: `gh auth refresh -s workflow`.

Compiling is not testing: playback, export, captions and the permission prompts still need a real
iPhone (or at least a simulator on a Mac).

Release steps, signing and store texts: [RELEASE.md](RELEASE.md), [store/listing.md](store/listing.md),
[PRIVACY.md](PRIVACY.md).

Known and not fixed: a clip's zoom and stabilization also move picture-in-picture layers and the
neighbouring clip during a transition (EditGraph.kt, composition-level effects); reversed clips,
freeze frames and voice recordings are never deleted from the app's storage on Android
(cleanupMedia does nothing there); export does not release the preview's decoders first.

## Next steps (in order)

1. **Test the iPhone version on a real iPhone** (it compiles; see the cloud build above for how
   to get it onto a phone). Check every row of the table above against Android.
2. **Real-device Android test.** Use real phone footage (4K HEVC, HDR, 60 fps, portrait) and check
   that exports play in the gallery. Measure export speed.
3. **Store preparation**:
   * Google Play: developer account ($25 one-time); upload key / keystore; `flutter build appbundle`;
     privacy policy URL; content rating; data-safety form. The app collects no data.
   * App Store: Apple Developer Program ($99/year); App Store Connect record; `flutter build ipa`;
     TestFlight; privacy "nutrition label" (no data collected; microphone, speech and photos are
     used on the device only).
   * Both stores: screenshots, icon (check `assets/`), short and long descriptions, support URL.
   * Licences: done. The ⓘ button on the home screen opens About › View licenses, which lists
     whisper.cpp (MIT), RNNoise (BSD) and Media3 (Apache 2.0) next to the Dart packages
     (`lib/licenses.dart`, texts in `assets/licenses/`). Not yet looked at on a device.
4. Optional polish: keyframed 360° direction, stabilization strength slider, preview drag to aim
   360° clips, caption styles.

## Ground rules from the owner

* Ask before publishing releases or submitting to the stores.
* Never modify the owner's real footage. Test with generated clips. FFmpeg is in the repo root's
  `ffmpeg/` folder on Windows; `testsrc2` and `sine` sources work well.

## Useful testing tricks (used on the laptop)

* Drive the app from adb: `adb shell uiautomator dump` + `adb shell input tap x y`. Generated test
  clips go in `/sdcard/Movies` (then send a media-scanner broadcast) so the photo picker shows them.
* Exports land in `/sdcard/Movies/Lossless Studio/`. Pull them with
  `adb exec-out cat "<path>" > file.mp4`. `adb shell cat` corrupts binary data.
* Projects are JSON in the app's private folder:
  `adb shell run-as io.github.purmarili.lossless_studio ls app_flutter/projects`.
* In Git Bash, set `MSYS_NO_PATHCONV=1` before adb commands so `/sdcard/...` paths aren't rewritten.
* 360° check: compare an exported frame with
  `ffmpeg -i eq.mp4 -vf v360=input=e:output=flat:h_fov=100:v_fov=67.7:w=1280:h=720`.
  The PSNR was about 40 dB.
