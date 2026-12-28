# Lossless Studio: features, gaps and plans

What each app can do today, what is missing, and what could come next. Details of how the
features work are in [README.md](README.md) (Windows) and [mobile/README.md](mobile/README.md)
(phones).

Last updated: 2026-12-28.

## Where each app is

| App | Version | Status |
|---|---|---|
| Windows | 1.8.1 | Download on the [Releases page](https://github.com/purmarili/lossless-studio/releases). Not code-signed, so SmartScreen warns on first start. 1.8.0 and 1.8.1 (2026-12-08) added pixelate, styles, export quality, AI upscaling and the note about clips that need rotating. Export as an animated GIF is in the code (1.9.0) and not released yet. |
| iPhone | 1.1.0 | On the App Store. Version 1.2.0 (pixelate, styles, export quality, the note about clips that need rotating) was submitted for review on 2026-12-08 and is released automatically when approved. Export as an animated GIF is in the code (1.3.0) and not in a store build yet. |
| Android | 1.0.0 | Closed test on Google Play. Production needs 12 testers for 14 days. Version 1.1.0 was sent to the closed test on 2026-12-05 (in Google's review). Version 1.2.0 is built but held back: no new Android build goes to Play until Google has approved what is there. |

## What the apps can do

✅ = yes, ➖ = partly (see the note), ❌ = no.

### Joining and export

| Feature | Windows | Android | iPhone | Notes |
|---|---|---|---|---|
| Join clips without re-encoding | ✅ | ✅ | ✅ | Clips must match (same camera and settings) |
| Lossless trimming (smart cut) | ✅ | ➖ | ✅ | Android: only a single trimmed clip; several trimmed clips are re-encoded |
| Only edited parts re-encoded, the rest copied | ✅ | ❌ | ❌ | Phones re-encode the whole video as soon as one thing is edited |
| Join clips that differ (frame rate, rotation, codec headers) | ✅ | ❌ | ❌ | Phones re-encode when clips differ |
| HDR kept when re-encoding | ✅ | ➖ | ❌ | Android: when the phone has an HDR encoder. iPhone: converted to standard range. Lossless exports keep HDR everywhere |
| Export sizes | Original, 4K HEVC, 1080p, 720p | Original, 4K, 1080p, 720p | Original, 4K, 1080p, 720p | |
| Export as an animated GIF | ✅ | ✅ | ✅ | The whole edit, without sound. You choose the size (240 to 640 wide), 10 to 25 frames per second, and whether it repeats. Colours are chosen from the video. Phones save it to the gallery / Photos; at most 3,000 frames |
| Frame shapes (9:16, 1:1, 4:5 …), black or blurred background | ✅ | ✅ | ✅ | |
| Says before export what is copied and what is re-encoded | ✅ | ✅ | ✅ | |
| Shows the expected size and the free space before export | ✅ | ✅ | ✅ | An estimate ("about"); warns when it may not fit |
| Quality of re-encoded parts: presets or your own bit rate | ✅ | ✅ | ➖ | Shows the recommended upper limit. iPhone: its encoder chooses the rate, so the choice is an upper limit ("Highest" is the default) |
| Result checked after export | ✅ | ❌ | ❌ | Windows compares durations and the joins with the original |
| Export continues in the background | ✅ | ✅ | ❌ | iPhone: the app has to stay open (the screen is kept on). An export that iOS interrupts starts again when you come back |

### Editing

| Feature | Windows | Android | iPhone | Notes |
|---|---|---|---|---|
| Timeline: trim, split, reorder, duplicate, undo/redo | ✅ | ✅ | ✅ | |
| Speed 0.25× to 200× (time-lapse) | ✅ | ✅ | ✅ | Windows goes down to 0.1×. Above 8× the clip has no sound of its own; music keeps its normal speed |
| Fast time-lapse export (key frames only) | ✅ | ❌ | ❌ | Phones decode every frame, so a very long recording takes long |
| Play backwards | ✅ | ✅ | ✅ | |
| Freeze frame, photos as clips | ✅ | ✅ | ✅ | |
| Animated GIFs as clips | ✅ | ✅ | ✅ | Turned into a video when added, then edited like any clip. Plays once; duplicate the clip to repeat it |
| Colour: brightness, contrast, saturation, warmth, filters | ✅ | ✅ | ✅ | |
| Rotate, mirror, fit or fill | ✅ | ✅ | ✅ | |
| Sharpen, blur, vignette, fade from/to black | ✅ | ✅ | ✅ | |
| Pixelate: the picture in as many pixels as you choose (1, 4, 8 … 65,536), one clip or all | ✅ | ✅ | ✅ | The number is the whole picture: 1 is one colour, 4 is 2 × 2, 8 is 4 × 2 (2 × 4 on a tall video). A number that cannot be split evenly, such as 7, gives strips |
| Styles: glitch, VHS, film grain, poster, sketch, negative, mirror | ✅ | ✅ | ✅ | One style per clip with a strength. Windows: the paused preview is exact, while playing a quick version is shown |
| Zoom, crop, Ken Burns | ✅ | ✅ | ✅ | |
| Stabilize shaky footage | ✅ | ✅ | ✅ | |
| Transitions between clips | 13 | 7 | 7 | |
| Text with styles and animations | 6 styles | 5 styles | 5 styles | Any language, emoji |
| Picture-in-picture | ✅ | ✅ | ✅ | |
| Music, sounds, volume, fades | ✅ | ✅ | ✅ | |
| Music gets quieter under speech (ducking) | ✅ | ✅ | ✅ | |
| Voice-over recording | ✅ | ✅ | ✅ | |
| Reduce background noise | ✅ | ✅ | ✅ | |
| Automatic captions, on the device | ✅ | ✅ | ✅ | Windows and Android: whisper.cpp. iPhone: Apple speech recognition |
| 360° video as a normal view or tiny planet | ✅ | ✅ | ✅ | |
| AI upscaling (2× or 4×, Real-ESRGAN) | ✅ | ❌ | ❌ | Makes a new, larger file from a clip. Needs a graphics card and is slow: about 10 minutes for a minute of 1080p → 4K on a fast card. It invents plausible detail; faces can look artificial |
| Raw Insta360 two-lens files (`.insv`) | ✅ | ❌ | ❌ | On phones, export from the Insta360 app first |
| Sound waveform on the timeline | ✅ | ❌ | ❌ | |

### The app itself

| Feature | Windows | Android | iPhone | Notes |
|---|---|---|---|---|
| Live preview of the whole edit | ✅ | ➖ | ✅ | Android: edits with transitions, overlays or a time-lapse play from a quick low-resolution render |
| Full-screen preview | ✅ | ❌ | ❌ | Windows: F11, the button under the picture, or a double-click |
| Info about a file (size, resolution, length, format, sound) | ✅ | ✅ | ✅ | Windows: the Info button, right-click or Alt+Enter. Phones: the Info tool of a selected clip |
| Says when a few clips lie the other way (landscape among portrait) and rotates them | ✅ | ✅ | ✅ | From the files' own size and rotation, when clips are added. It cannot see a picture that was filmed sideways |
| Projects saved and reopened | ✅ file | ✅ automatic | ✅ automatic | Projects cannot be moved between the Windows and phone apps |
| Whole folder in recording order | ✅ | ❌ | ❌ | |
| Media panel, drag and drop | ✅ | ❌ | ❌ | |
| Works offline, nothing uploaded | ✅ | ✅ | ✅ | Only the caption model is downloaded, once |
| Free, no account, no watermark | ✅ | ✅ | ✅ | |

## Known problems

* **Windows: the app is not code-signed.** SmartScreen shows "Windows protected your PC" on first
  start.
* **Android: time-lapse preview.** A clip faster than 8× is previewed from a quick low-resolution
  render made in the background ("Preparing the preview"); until it is ready, the start of the clip
  is shown at 2×. For a very long recording that render takes long. The export is not affected.
* **iPhone: exports stop when the app leaves the screen.** iOS does not let the app draw the
  picture in the background. Version 1.0.0 reported this as a failed export, also when the phone
  simply locked itself during a long export. From 1.1.0 the screen stays on, and an interrupted
  export starts again from the beginning when the app is back on screen.
* **Export size** before a re-encoded export is an estimate and can be clearly off, mostly on
  iPhone, where the system encoder chooses the bit rate.
* **iPhone: time-lapse preview** has only been tried on a simulator with a short clip. With a long
  recording at 100× it may stutter; the export is not affected.
* **Android:** a clip's zoom and stabilization also move picture-in-picture layers and the
  neighbouring clip during a transition.
* **Android:** reversed clips, freeze frames and voice recordings are never removed from the app's
  storage.
* **iPhone:** re-encoded exports are 8-bit, so HDR footage loses its HDR as soon as something is
  edited.
* **iPhone store page:** the screenshots are plain phone captures; better ones can go out with
  the next version.
* **iPhone: pixelate, the styles and the quality limit** have only run on a simulator in the
  cloud, not yet on a real iPhone.
* **AI upscaling (Windows)** has only been tried on one computer with a fast graphics card and
  short clips. Sources with a changing frame rate get a constant one; HDR sources come out in
  standard range.
* **Styles differ slightly between the apps** (the grain and the sketch lines most): each app
  draws them with its own tools.
* **Georgian captions** are clearly less accurate than English or Russian ones.

## Not there yet

Things people may expect from a video editor that none of the apps have:

* Upscaling on phones (Windows has it)
* Keyframes: values that change during a clip (volume, position, zoom of an overlay), speed ramps
* More than one overlay track with its own effects (pixelate and styles are for clips on the
  main track only); masks; green screen
* Colour curves, LUT files
* Stickers, shapes, drawn annotations; text templates
* Hardware (GPU) encoding on Windows: re-encoding uses the processor only
* The interface in other languages (it is English only; text *in* the video can be any language)
* macOS, Linux and iPad versions
* An installer and automatic updates on Windows
* Moving a project between the Windows and phone apps

## Plans

In rough order. Nothing here is promised.

**Next**

1. Google Play production: 12 testers for 14 days, then apply.
2. Sign the Windows app (Microsoft Store or a signing service for open-source projects) so the
   SmartScreen warning goes away.
3. Better App Store and Play screenshots.

**Then**

4. Phones: export only the edited parts and copy the rest, as on Windows.
5. Phones: fast time-lapse export from key frames.
6. iPhone: keep HDR in re-encoded exports.
7. Windows: GPU encoding as an option for faster exports.
8. Full-screen preview on phones (landscape).
9. iPhone: exports that survive leaving the app (written in parts, so an interrupted export
    continues instead of starting again).
10. Fix the Android problems listed above.

**Later, if there is interest**

* Keyframes and speed ramps
* macOS and iPad versions
* The interface in Georgian and Russian
