"""Tests of the editing renderer (smart cut, splits, effects, transitions,
presets, music) against real FFmpeg.

Run:  python -m unittest tests.test_render -v
"""

import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from lossless_studio import ffmpeg_tools as ff  # noqa: E402
from lossless_studio import render  # noqa: E402
from lossless_studio.media import image_clip, probe  # noqa: E402
from lossless_studio.project import AudioItem, OverlayItem, Project, Segment, TextItem, Transform  # noqa: E402
from tests.test_engine import decoded_hashes, frame_times, psnr_frames  # noqa: E402

FF = None


def make(out: Path, vcodec: list[str], size="640x360", rate=30, seconds=8, hz=440, pix="yuv420p",
         two_audio=False, extra=()):
    a2 = ["-f", "lavfi", "-i", f"sine=frequency={hz * 2}:sample_rate=48000:duration={seconds}"] if two_audio else []
    maps = ["-map", "0:v", "-map", "1:a"] + (["-map", "2:a"] if two_audio else [])
    subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y",
                    "-f", "lavfi", "-i", f"testsrc2=size={size}:rate={rate}:duration={seconds}",
                    "-f", "lavfi", "-i", f"sine=frequency={hz}:sample_rate=48000:duration={seconds}",
                    *a2, *maps, *vcodec, "-pix_fmt", pix, "-c:a", "aac", "-b:a", "128k", *extra,
                    "-metadata", "creation_time=2025-05-05T10:00:00Z", str(out)], check=True)


X265 = "log-level=error:keyint=30:min-keyint=30:bframes=4"


class RenderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="ls-render-"))
        r = cls.root
        make(r / "open.mov", ["-c:v", "libx265", "-tag:v", "hvc1", "-x265-params", X265], pix="yuv420p10le",
             two_audio=True)
        make(r / "closed.mov", ["-c:v", "libx265", "-tag:v", "hvc1", "-x265-params", X265 + ":open-gop=0"],
             pix="yuv420p10le", two_audio=True, hz=660)
        make(r / "h264.mp4", ["-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-bf", "3"])
        make(r / "h264b.mp4", ["-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-bf", "3"], seconds=4, hz=880)
        # HDR HLG, rotated like an iPhone portrait clip
        make(r / "hlg_tmp.mov", ["-c:v", "libx265", "-tag:v", "hvc1", "-x265-params",
                                 X265 + ":colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc"],
             pix="yuv420p10le", seconds=4, size="1280x720")
        subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "90",
                        "-i", str(r / "hlg_tmp.mov"), "-map", "0", "-c", "copy", str(r / "hlg.mov")], check=True)
        # background music (stereo, 3 s, gets looped)
        subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                        "-i", "sine=frequency=330:sample_rate=44100:duration=3", "-ac", "2",
                        "-c:a", "aac", str(r / "music.m4a")], check=True)
        cls.clips = {p.stem: probe(p) for p in r.glob("*.*") if p.suffix in (".mov", ".mp4")}
        cls.out = r / "out"
        cls.out.mkdir()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, ignore_errors=True)

    def render(self, project, name):
        out = self.out / name
        if out.exists():
            out.unlink()
        calls = []
        res = render.render_project(project, out, lambda f, s, st: calls.append((f, st)), threading.Event())
        self.assertTrue(out.exists())
        self.assertFalse([p for p in self.out.iterdir() if p.name.startswith(".")], "temp files left")
        fr = [f for f, _ in calls]
        self.assertTrue(all(0 <= f <= 1.0001 for f in fr), [c for c in calls if not 0 <= c[0] <= 1.0001][:3])
        return res, probe(out)

    # ------------------------------------------------------------------ #
    def _check_trim(self, key, ext):
        clip = self.clips[key]
        seg = Segment(clip)
        seg.edit.start, seg.edit.end = 1.37, 6.42
        idx = render.packet_index(clip.path)
        cut = render.plan_cut(idx, 1.37, 6.42, clip.v.codec)
        self.assertIsNotNone(cut.middle, "nothing could be stream-copied")
        res, m = self.render(Project([seg]), f"trim_{key}{ext}")

        src = decoded_hashes(clip.path)
        out = decoded_hashes(self.out / f"trim_{key}{ext}")
        first = render._count(idx.frames, 0, cut.a)          # index of first kept frame
        n = render._count(idx.frames, cut.a, cut.b)
        self.assertEqual(len(out), n, "frame count")
        k1, k2 = cut.middle[0], cut.middle[1]
        mid_from = render._count(idx.frames, cut.a, k1)
        mid_n = render._count(idx.frames, k1, k2)
        self.assertGreater(mid_n, 60)
        self.assertEqual(out[mid_from:mid_from + mid_n], src[first + mid_from:first + mid_from + mid_n],
                         "stream-copied frames must be bit-exact")
        # re-encoded head/tail frames are visually identical
        if cut.head:
            self.assertGreater(psnr_frames(self.out / f"trim_{key}{ext}", 0, clip.path, first), 38)
        self.assertGreater(psnr_frames(self.out / f"trim_{key}{ext}", n - 1, clip.path, first + n - 1), 38)
        self.assertAlmostEqual(m.duration, cut.b - cut.a, delta=0.08)
        t = frame_times(self.out / f"trim_{key}{ext}")
        self.assertTrue(all(b > a for a, b in zip(t, t[1:])), "timestamps must increase")
        return m

    def test_smart_trim_hevc_open_gop(self):
        m = self._check_trim("open", ".mov")
        self.assertEqual(len(m.audio), 2, "both audio tracks copied")
        self.assertEqual(m.v.codec, "hevc")

    def test_smart_trim_hevc_closed_gop(self):
        self._check_trim("closed", ".mov")

    def test_smart_trim_h264(self):
        self._check_trim("h264", ".mp4")

    def test_split_reorder_and_join(self):
        a, b = self.clips["h264"], self.clips["h264b"]
        first, second = Segment(a).split(4.0)
        p = Project([second, Segment(b), first])
        tgt = render.make_target(p)
        self.assertTrue(tgt.audio_copy and tgt.allow_copy)
        res, m = self.render(p, "split.mp4")
        self.assertAlmostEqual(m.duration, 12.0, delta=0.1)
        out = decoded_hashes(self.out / "split.mp4")
        src_a, src_b = decoded_hashes(a.path), decoded_hashes(b.path)
        self.assertEqual(len(out), len(src_a) + len(src_b))
        # untouched clip b is in the middle, bit-exact
        self.assertEqual(out[120:120 + len(src_b)], src_b)

    def test_visual_edits_speed_text_color(self):
        clip = self.clips["closed"]
        seg = Segment(clip)
        seg.edit.speed = 2.0
        seg.edit.look = "warm"
        seg.edit.contrast = 1.2
        seg.edit.rotate = 90
        plain = Segment(self.clips["open"])
        txt = TextItem("ვიდეო — Привет", start=0.0, duration=2.0, anim_in="pop", anim_out="fade")
        p = Project([seg, plain], texts=[txt])
        out = self.out / "fx.mov"
        render.render_project(p, out, lambda *a: None, threading.Event(), texts={txt.id: _text(80, 30)})
        m = probe(out)
        self.assertAlmostEqual(m.duration, 4 + 8, delta=0.15)
        # 2x speed keeps 30 fps: 8 s of source -> 4 s -> 120 frames
        self.assertEqual(len(decoded_hashes(out)), 120 + 240)
        # a speed change re-encodes the sound: one mixed AAC track
        self.assertEqual([x.codec for x in m.audio], ["aac"])

    def test_timelapse_with_music_at_normal_speed(self):
        # a long clip (40 s, a key frame every second) played 16x: 2.5 s of picture
        long = self.root / "long.mp4"
        if not long.exists():
            make(long, ["-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-bf", "3"], seconds=40)
        clip = probe(long)
        seg = Segment(clip)
        seg.edit.speed = 16.0
        self.assertTrue(seg.timelapse)
        music = AudioItem(self.root / "music.m4a", 3.0, volume=1.0, fade_out=0.0, loop=False)
        p = Project([seg], audios=[music])
        self.assertAlmostEqual(p.duration, 2.5, places=3)
        res, m = self.render(p, "lapse.mp4")
        self.assertAlmostEqual(m.duration, 2.5, delta=0.1)
        self.assertEqual(len(decoded_hashes(self.out / "lapse.mp4")), 75)       # 2.5 s at 30 fps
        # the picture really runs through the whole source: the last frame is from its end
        self.assertGreater(psnr_frames(self.out / "lapse.mp4", 74, long, 74 * 16 + 7), 40)       # the frame nearest in time
        # The sound is the song alone, at its own pitch (330 Hz), not the clip's 440 Hz
        # tone sped up, and it lasts as long as the picture.
        self.assertAlmostEqual(_adur(self.out / "lapse.mp4"), 2.5, delta=0.1)
        self.assertAlmostEqual(_pitch(self.out / "lapse.mp4"), 330, delta=15)

    def test_timelapse_from_key_frames_reversed_and_any_speed(self):
        long = self.root / "long.mp4"
        if not long.exists():
            make(long, ["-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-bf", "3"], seconds=40)
        clip = probe(long)
        target = None
        for speed, keys in ((16.0, False), (40.0, True), (200.0, True)):
            seg = Segment(clip)
            seg.edit.speed = speed
            p = Project([seg])
            target = render.make_target(p)
            idx = render.packet_index(clip.path)
            parts = render.plan_parts(p, target, lambda c: idx)
            self.assertEqual([x.opts.keys_only for x in parts], [keys], f"{speed}x")
        # 40x from key frames only: 1 s, 30 frames, and it still ends at the end of the source
        seg = Segment(clip)
        seg.edit.speed = 40.0
        res, m = self.render(Project([seg]), "lapse_keys.mp4")
        self.assertEqual(len(decoded_hashes(self.out / "lapse_keys.mp4")), 30)
        self.assertGreater(psnr_frames(self.out / "lapse_keys.mp4", 29, long, 1170), 40)
        # backwards: starts at the end of the source
        back = Segment(clip)
        back.edit.speed = 20.0
        back.edit.reverse = True
        res, m = self.render(Project([back]), "lapse_back.mp4")
        self.assertEqual(len(decoded_hashes(self.out / "lapse_back.mp4")), 60)
        self.assertGreater(psnr_frames(self.out / "lapse_back.mp4", 0, long, 1189), 40)
        self.assertGreater(psnr_frames(self.out / "lapse_back.mp4", 59, long, 9), 40)
        # a speed out of range is brought back into it
        seg.edit.speed = 5000
        self.assertEqual(seg.speed, 200.0)

    def test_transitions_and_music(self):
        a, b, c = (Segment(self.clips[k]) for k in ("h264", "h264b", "h264"))
        a.edit.transition, a.edit.transition_dur = "fade", 1.0
        b.edit.transition, b.edit.transition_dur = "slideleft", 0.5
        music = AudioItem(self.root / "music.m4a", 3.0, volume=0.5)
        p = Project([a, b, c], audios=[music], fade_in=True, fade_out=True)
        self.assertAlmostEqual(p.duration, 8 + 4 + 8 - 1.5, places=3)
        res, m = self.render(p, "trans.mp4")
        self.assertAlmostEqual(m.duration, p.duration, delta=0.1)
        decoded_hashes(self.out / "trans.mp4")
        self.assertAlmostEqual(_adur(self.out / "trans.mp4"), p.duration, delta=0.1)

    def test_caption_over_untouched_clip_keeps_rest_copied(self):
        clip = self.clips["closed"]
        txt = TextItem("Hi", start=3.0, duration=1.0, anim_in="slide_up", anim_out="slide_down")
        p = Project([Segment(clip)], texts=[txt])
        out = self.out / "caption.mov"
        res = render.render_project(p, out, lambda *a: None, threading.Event(), texts={txt.id: _text(60, 24)})
        src, o = decoded_hashes(clip.path), decoded_hashes(out)
        self.assertEqual(len(o), len(src))
        same = sum(1 for x, y in zip(src, o) if x == y)
        # only the GOPs around the caption (3-4 s) are re-encoded
        self.assertGreater(same, 240 - 75, f"{same} of 240 frames bit-exact")
        self.assertNotEqual(o[105], src[105], "caption must be burned in")
        self.assertEqual(len(probe(out).audio), 2, "audio still copied")

    def test_photos_freeze_reverse_kenburns_effects(self):
        photo = self.root / "photo.png"
        if not photo.exists():
            ff.run([ff.ffmpeg_path(), "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=800x1000", "-frames:v", "1",
                    str(photo)])
        pc = image_clip(photo, 800, 1000)
        ph = Segment(pc, kind="image", still_len=2.0)
        ph.edit.tf = Transform(1.0)
        ph.edit.tf_end = Transform(1.4, 0.3, -0.2)
        v = Segment(self.clips["h264"])
        v.edit.reverse = True
        v.edit.end = 3.0
        v.edit.vignette, v.edit.sharpen = 0.6, 0.5
        fr = Segment(self.clips["closed"], kind="freeze", still_at=2.0, still_len=1.5)
        fr.edit.blur = 0.4
        p = Project([ph, v, fr], canvas="9:16", background="blur")
        res, m = self.render(p, "mix_media.mp4")
        self.assertAlmostEqual(m.duration, 2 + 3 + 1.5, delta=0.12)
        self.assertEqual(m.v.display_size, (202, 360))
        decoded_hashes(self.out / "mix_media.mp4")
        # reversed: first frame of the reversed clip == last frame of the source range
        self.assertGreater(psnr_frames(self.out / "mix_media.mp4", 60, self.out / "mix_media.mp4", 60), 40)

    def test_pip_overlay_with_audio_and_ducking(self):
        base = Segment(self.clips["h264"])
        pip = OverlayItem(self.clips["h264b"], start=1.0, duration=3.0, src_in=0.5, scale=0.4, opacity=0.9)
        music = AudioItem(self.root / "music.m4a", 3.0, volume=0.7, duck=True)
        voice = AudioItem(self.clips["h264b"].path, 4.0, kind="voice", start=5.0, volume=1.0)
        p = Project([base], overlays=[pip], audios=[music, voice])
        res, m = self.render(p, "pip.mp4")
        self.assertAlmostEqual(m.duration, 8.0, delta=0.1)
        self.assertAlmostEqual(_adur(self.out / "pip.mp4"), 8.0, delta=0.1)
        o, src = decoded_hashes(self.out / "pip.mp4"), decoded_hashes(self.clips["h264"].path)
        self.assertNotEqual(o[60], src[60], "picture-in-picture visible at 2 s")

    def test_stabilize(self):
        seg = Segment(self.clips["h264b"])
        seg.edit.stabilize = True
        seg.edit.end = 2.0
        res, m = self.render(Project([seg]), "stab.mp4")
        self.assertAlmostEqual(m.duration, 2.0, delta=0.1)
        decoded_hashes(self.out / "stab.mp4")

    def test_export_1080p_sdr_from_hdr(self):
        p = Project([Segment(self.clips["hlg"]), Segment(self.clips["hlg"])], preset="1080p")
        res, m = self.render(p, "sdr.mp4")
        v = m.v
        self.assertEqual((v.codec, v.pix_fmt, v.color_transfer), ("h264", "yuv420p", "bt709"))
        self.assertEqual(v.display_size, (720, 1280))      # portrait, upright, not upscaled
        self.assertEqual(v.rotation, 0)
        self.assertFalse(res.lossless)

    def test_canvas_vertical(self):
        p = Project([Segment(self.clips["h264"])], canvas="9:16")
        tgt = render.make_target(p)
        self.assertEqual((tgt.width, tgt.height), (202, 360))
        self.assertFalse(tgt.allow_copy)
        res, m = self.render(p, "vertical.mp4")
        self.assertEqual(m.v.display_size, (202, 360))

    def test_hdr_keeps_rotation_when_copying(self):
        clip = self.clips["hlg"]
        seg = Segment(clip)
        seg.edit.start = 0.9
        res, m = self.render(Project([seg]), "hlg_trim.mov")
        self.assertEqual(m.v.rotation, clip.v.rotation)
        self.assertEqual(m.v.color_transfer, "arib-std-b67")
        n = len(decoded_hashes(self.out / "hlg_trim.mov"))
        self.assertEqual(n, 120 - 27)

    def test_mixed_formats_with_transition(self):
        a, b = Segment(self.clips["h264"]), Segment(self.clips["closed"])
        a.edit.end = 5.0
        a.edit.transition, a.edit.transition_dur = "dissolve", 0.8
        b.edit.start = 2.0
        p = Project([a, b])
        res, m = self.render(p, "mixed_trans.mov")
        self.assertAlmostEqual(m.duration, 5 + 6 - 0.8, delta=0.1)
        decoded_hashes(self.out / "mixed_trans.mov")
        t = frame_times(self.out / "mixed_trans.mov")
        self.assertTrue(all(y > x for x, y in zip(t, t[1:])))

    def test_animated_gif_becomes_a_video_clip(self):
        import os
        from unittest import mock
        from lossless_studio import projectio
        from lossless_studio.media import load_gif
        r = self.root
        gen = [ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi"]
        # 2 s at 12.5 pictures a second, odd size, black made see-through
        subprocess.run(gen + ["-i", "testsrc2=size=322x242:rate=25/2:duration=2", "-vf",
                              "format=rgba,crop=321:241,colorkey=black:0.1:0,split[a][b];"
                              "[a]palettegen=reserve_transparent=1[p];[b][p]paletteuse",
                              str(r / "anim.gif")], check=True)
        subprocess.run(gen + ["-i", "testsrc2=size=320x240:rate=1:duration=1", "-frames:v", "1",
                              str(r / "still.gif")], check=True)
        with mock.patch.dict(os.environ, {"LOCALAPPDATA": str(r / "appdata")}):
            self.assertIsNone(load_gif(r / "still.gif"), "one picture: a photo")
            clip = load_gif(r / "anim.gif")
            self.assertIsNone(clip.error, clip.error)
            self.assertFalse(clip.is_image)
            self.assertEqual(clip.name, "anim.gif")
            self.assertEqual(clip.folder, r)
            self.assertEqual((clip.v.codec, clip.v.pix_fmt), ("h264", "yuv420p"))
            self.assertEqual((clip.v.width, clip.v.height), (322, 242))       # even, not scaled
            self.assertFalse(clip.audio)
            self.assertAlmostEqual(clip.duration, 2.0, delta=0.05)
            self.assertEqual(len(decoded_hashes(clip.path)), 25)
            stamp = clip.path.stat().st_mtime_ns
            self.assertEqual(load_gif(r / "anim.gif").path, clip.path)
            self.assertEqual(clip.path.stat().st_mtime_ns, stamp, "converted only once")

            # an ordinary clip: trimmed and sped up, next to a camera clip
            seg = Segment(clip)
            seg.edit.start, seg.edit.end, seg.edit.speed = 0.4, 1.6, 2.0
            proj = Project([seg, Segment(self.clips["h264b"])])
            res, m = self.render(proj, "gif.mp4")
            self.assertAlmostEqual(m.duration, 0.6 + 4, delta=0.15)

            # a saved project finds the clip again, also after the cache was emptied
            projectio.save(proj, r / "gif.lsproj")
            clip.path.unlink()
            again, _, missing = projectio.load(r / "gif.lsproj", lambda p: image_clip(p, 16, 9))
            self.assertEqual(missing, [])
            c2 = again.segments[0].clip
            self.assertTrue(c2.path.exists())
            self.assertEqual((c2.source, c2.error), (r / "anim.gif", None))
            self.assertAlmostEqual(again.segments[0].length, 0.6, delta=0.01)

    def test_estimated_size(self):
        clip = self.clips["h264"]
        # copied: the size of the clip, or of the part that is kept
        p = Project([Segment(clip)])
        tgt = render.make_target(p)
        self.assertAlmostEqual(render.estimate_size(p, tgt) / clip.size, 1.0, delta=0.02)
        half = Segment(clip)
        half.edit.start, half.edit.end = 2.0, 6.0
        p = Project([half])
        self.assertAlmostEqual(render.estimate_size(p, render.make_target(p)) / clip.size, 0.5, delta=0.02)
        # re-encoded: follows the picture size and the length
        sizes = {}
        for preset in ("720p", "1080p", "4k"):
            p = Project([Segment(clip)], preset=preset)
            sizes[preset] = render.estimate_size(p, render.make_target(p))
        self.assertGreater(sizes["720p"], 0)
        p = Project([Segment(clip), Segment(clip)], preset="720p")
        self.assertAlmostEqual(render.estimate_size(p, render.make_target(p)) / sizes["720p"], 2.0, delta=0.05)
        big = self.clips["hlg"]                       # 1280x720 source
        small, large = (render.encode_bitrate(render.make_target(Project([Segment(big)], preset=k)), 30)
                        for k in ("720p", "1080p"))
        self.assertGreater(large, small)
        # the right order of size: 1080p30 at high quality is some megabits per second
        fake = render.make_target(Project([Segment(big)], preset="1080p"))
        fake.width, fake.height = 1920, 1080
        self.assertTrue(6e6 < render.encode_bitrate(fake, 30) < 30e6, render.encode_bitrate(fake, 30))

    def test_file_info(self):
        from lossless_studio.media import clip_info
        hdr = dict(clip_info(probe(self.root / "hlg.mov")))
        self.assertEqual(hdr["File"], "hlg.mov")
        self.assertEqual(hdr["Kind"], "Video")
        self.assertEqual(hdr["Resolution"], "720×1280 HD")       # as shown, not as stored
        self.assertIn("HEVC", hdr["Video"])
        self.assertIn("10-bit", hdr["Video"])
        self.assertEqual(hdr["HDR"], "HLG")
        self.assertIn("90°", hdr["Rotation"])
        self.assertEqual(hdr["Frame rate"], "30 fps")
        self.assertTrue(hdr["Length"].startswith("0:04"))
        self.assertIn("bit/s", hdr["Bit rate"])
        self.assertIn("48 kHz", hdr["Sound"])
        music = dict(clip_info(probe(self.root / "music.m4a")))
        self.assertEqual(music["Kind"], "Audio")
        self.assertIn("stereo", music["Sound"])
        self.assertNotIn("Resolution", music)

    def test_pixelate(self):
        from lossless_studio import projectio
        from lossless_studio.project import pixel_grid
        # the number is how many pixels the whole picture is made of, as square as they can be
        wide = {0: (0, 0), 1: (1, 1), 2: (2, 1), 4: (2, 2), 6: (3, 2), 7: (7, 1), 8: (4, 2), 16: (4, 4), 32: (8, 4),
                144: (16, 9), 1000: (40, 25), 65536: (256, 256), 10 ** 9: (256, 256)}
        for n, grid in wide.items():
            self.assertEqual(pixel_grid(n, 1920, 1080), grid, n)
        self.assertEqual(pixel_grid(8, 1080, 1920), (2, 4))       # a tall picture: more rows
        self.assertEqual(pixel_grid(2, 1080, 1920), (1, 2))
        self.assertEqual(pixel_grid(9, 1080, 1080), (3, 3))
        self.assertEqual(pixel_grid(7, 4, 4), (3, 2))             # 7 x 1 does not fit: the nearest below
        self.assertEqual(render.pixel_filters(4, 2, 1920, 1080)[0], "format=yuv444p")
        self.assertEqual(render.pixel_filters(4, 2, 1920, 1080)[-2:], ["scale=4:2:flags=area", "scale=1920:1080:flags=neighbor"])
        self.assertEqual(render.pixel_filters(1, 1, 640, 360, ten_bit=True)[0], "format=yuv444p10le")
        clip = self.clips["h264"]                      # 640x360
        seg = Segment(clip)
        self.assertFalse(seg.edit.has_visual)
        seg.edit.pixels = 144                          # 16 x 9 pixels
        self.assertTrue(seg.edit.has_effects and seg.edit.has_visual and seg.edited)
        plain = Segment(clip)
        project = Project([seg, plain])
        self.assertTrue(render._needs_encode(seg, render.make_target(project)))
        self.assertFalse(render._needs_encode(plain, render.make_target(project)))
        res, m = self.render(project, "pixelate.mp4")
        self.assertEqual((m.v.width, m.v.height), (640, 360))
        self.assertAlmostEqual(m.duration, 16, delta=0.2)
        out = self.out / "pixelate.mp4"
        cols, rows = 16, 9

        def squares_error(t):
            """How much the picture at *t* differs from itself made of squares (0 = it is)."""
            def gray(extra):
                raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-ss", str(t), "-i", str(out), "-frames:v", "1",
                                      "-vf", extra + "format=gray", "-f", "rawvideo", "-"],
                                     capture_output=True, check=True).stdout
                self.assertEqual(len(raw), 640 * 360)
                return raw
            a = gray("")
            b = gray(f"format=yuv444p,scale={cols}:{rows}:flags=area,scale=640:360:flags=neighbor,")
            return sum(abs(x - y) for x, y in zip(a, b)) / len(a)

        blocky, normal = squares_error(2.0), squares_error(10.0)
        self.assertLess(blocky, 3.0, "the pixelated clip is made of squares")
        self.assertGreater(normal, blocky * 3, "the clip after it is untouched")
        # the paused preview shows the same squares; the setting is saved with the project
        png = render.preview_frame(seg, project, 1.0, 320)
        self.assertTrue(png and png.startswith(b"\x89PNG"))
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "p.lsproj"
            projectio.save(project, path)
            again, _, _ = projectio.load(path, image_clip)
            self.assertEqual([s.edit.pixels for s in again.segments], [144, 0])
            # a project from 1.8.0 still has the old block size: it is left out, not converted
            import json
            data = json.loads(path.read_text(encoding="utf-8"))
            text = json.dumps(data).replace('"pixels": 144', '"pixelate": 32')
            self.assertIn('"pixelate": 32', text)
            path.write_text(text, encoding="utf-8")
            old, _, _ = projectio.load(path, image_clip)
            self.assertEqual([s.edit.pixels for s in old.segments], [0, 0])
        # one pixel is one colour: the whole frame is flat
        one = Segment(clip)
        one.edit.pixels = 1
        self.render(Project([one]), "pixel1.mp4")
        raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-ss", "2", "-i", str(self.out / "pixel1.mp4"),
                              "-frames:v", "1", "-vf", "format=gray", "-f", "rawvideo", "-"],
                             capture_output=True, check=True).stdout
        self.assertEqual(len(raw), 640 * 360)
        self.assertLessEqual(max(raw) - min(raw), 4, "a single colour")

    def test_styles(self):
        from lossless_studio import projectio
        from lossless_studio.project import FX, FX_WITH_AMOUNT
        self.assertEqual(list(FX), ["none", "glitch", "vhs", "grain", "poster", "sketch", "negative", "mirror"])
        # the filters follow the rules the phone apps use
        sf = render.style_filters
        self.assertEqual(sf("glitch", 0.5, 1920, 1080), ["rgbashift=rh=-19:bh=19:edge=smear"])
        self.assertEqual(sf("glitch", 0.0, 1920, 1080), ["rgbashift=rh=-1:bh=1:edge=smear"])
        vhs = sf("vhs", 1.0, 3840, 2160)
        self.assertIn("rgbashift=rh=-12:bh=12:edge=smear", vhs)
        self.assertTrue(any(f.startswith("drawgrid=") and ":h=8:t=4:c=black@0.450" in f for f in vhs), vhs)
        self.assertTrue(any(":h=2:t=1:c=black@0.150" in f for f in sf("vhs", 0.0, 640, 360)))
        self.assertEqual(sf("grain", 1.0, 640, 360), ["noise=alls=45:allf=t"])
        self.assertEqual(sf("grain", 0.0, 640, 360), [])
        self.assertIn("floor(val*6/(maxval+1))*maxval/5", sf("poster", 0.5, 640, 360)[0])   # round(8 - 2.5) = 6
        self.assertIn("floor(val*3/", sf("poster", 1.0, 640, 360)[0])
        self.assertEqual(sf("sketch", 0.5, 640, 360)[0], "sobel=planes=1:scale=3.000")
        self.assertEqual(sf("none", 0.5, 640, 360), [])
        self.assertEqual(sf("mirror", 0.5, 640, 360), [])            # built in seg_chain (two branches)

        clip = self.clips["h264"]                                    # 640x360
        segs = []
        for fx in FX:
            s = Segment(clip)
            s.edit.start, s.edit.end, s.edit.fx = 1.0, 2.0, fx
            self.assertEqual(s.edit.has_effects, fx != "none")
            segs.append(s)
        self.assertTrue(all(k in FX for k in FX_WITH_AMOUNT))
        bad = Segment(clip)
        bad.edit.fx = "from-a-newer-version"                         # unknown: left alone, no re-encode
        self.assertFalse(bad.edit.has_effects)
        project = Project(segs)
        res, m = self.render(project, "styles.mp4")
        self.assertEqual((m.v.width, m.v.height), (640, 360))
        self.assertAlmostEqual(m.duration, len(FX), delta=0.3)

        def gray(t):
            raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-ss", str(t), "-i", str(self.out / "styles.mp4"),
                                  "-frames:v", "1", "-vf", "format=gray", "-f", "rawvideo", "-"],
                                 capture_output=True, check=True).stdout
            self.assertEqual(len(raw), 640 * 360)
            return raw

        plain = gray(0.5)
        for i, fx in enumerate(FX):
            if fx == "none":
                continue
            pic = gray(i + 0.5)
            diff = sum(abs(a - b) for a, b in zip(plain, pic)) / len(plain)
            self.assertGreater(diff, 0.5, f"style {fx} changes the picture")
            if fx == "mirror":                                       # right half = left half, mirrored
                rows = [pic[y * 640:(y + 1) * 640] for y in range(0, 360, 7)]
                sym = sum(abs(r[x] - r[639 - x]) for r in rows for x in range(0, 316)) / (len(rows) * 316)
                self.assertLess(sym, 4.0)
            if fx == "sketch":                                       # mostly white paper
                self.assertGreater(sum(pic) / len(pic), 150)
        # 10-bit HEVC and a rotated HDR clip go through every style too (paused preview frame)
        for key in ("open", "hlg"):
            for fx in FX:
                s = Segment(self.clips[key])
                s.edit.fx, s.edit.fx_amount = fx, 1.0
                png = render.preview_frame(s, Project([s]), 1.0, 320)
                self.assertTrue(png and png.startswith(b"\x89PNG"), f"{key} {fx}")
        s10 = Segment(self.clips["open"])
        s10.edit.start, s10.edit.end, s10.edit.fx = 1.0, 2.0, "poster"
        res, m = self.render(Project([s10]), "styles10.mov")
        self.assertEqual(m.v.pix_fmt, "yuv420p10le")
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "p.lsproj"
            segs[1].edit.fx_amount = 0.8
            projectio.save(project, path)
            again, _, _ = projectio.load(path, image_clip)
            self.assertEqual([s.edit.fx for s in again.segments], list(FX))
            self.assertAlmostEqual(again.segments[1].edit.fx_amount, 0.8)

    def test_quality_and_bitrate(self):
        clip = self.clips["h264"]
        p = Project([Segment(clip)], preset="720p")
        base = render.make_target(p)
        self.assertEqual((base.crf, base.bitrate), (23, 0))
        sizes = {}
        for q in ("small", "balanced", "high"):
            tgt = render.set_quality(render.make_target(p), q)
            sizes[q] = render.estimate_size(p, tgt)
            self.assertEqual(tgt.crf, {"small": 29, "balanced": 26, "high": 23}[q])
            self.assertIn("-crf", render._encoder_args(tgt))
        self.assertTrue(sizes["small"] < sizes["balanced"] < sizes["high"], sizes)
        self.assertEqual(sizes["high"], render.estimate_size(p, base), "High is what the app did before")
        tgt = render.make_target(p)
        for q in ("small", "custom", "high", "small"):       # choosing again starts from the format's own value
            render.set_quality(tgt, q, 3.0)
        self.assertEqual((tgt.crf, tgt.bitrate), (29, 0))
        # a bit rate of one's own
        tgt = render.set_quality(render.make_target(p), "custom", 0.8)
        self.assertEqual(tgt.bitrate, 800_000)
        args = render._encoder_args(tgt)
        self.assertEqual(args[args.index("-b:v") + 1], "800000")
        self.assertNotIn("-crf", args)
        self.assertAlmostEqual(render.estimate_size(p, tgt), (800_000 + 128_000) / 8 * 8, delta=2000)
        out = self.out / "rate.mp4"
        res = render.render_project(p, out, lambda f, s, st: None, threading.Event(), None, tgt)
        self.assertTrue(out.exists(), res)

        def video_rate(path):
            pkts = ff.decode(ff.run([ff.ffprobe_path(), "-v", "error", "-select_streams", "v:0", "-show_entries",
                                     "packet=size", "-of", "csv=p=0", str(path)]).stdout).split()
            return sum(int(x.strip(",")) for x in pkts) * 8 / probe(path).duration
        low = video_rate(out)
        self.assertTrue(500_000 < low < 1_100_000, low)
        out2 = self.out / "rate2.mp4"
        render.render_project(p, out2, lambda f, s, st: None, threading.Event(), None,
                              render.set_quality(render.make_target(p), "custom", 2.4))
        high = video_rate(out2)
        self.assertTrue(1_700_000 < high < 3_100_000, high)
        # HEVC takes the bit rate too
        p4 = Project([Segment(clip)], preset="4k")
        out3 = self.out / "rate3.mp4"
        render.render_project(p4, out3, lambda f, s, st: None, threading.Event(), None,
                              render.set_quality(render.make_target(p4), "custom", 0.8))
        self.assertEqual(probe(out3).v.codec, "hevc")
        self.assertTrue(450_000 < video_rate(out3) < 1_150_000, video_rate(out3))
        # recommended upper limit: 1080p30 H.264 about 16 Mbit/s, 4K60 HEVC a few times that
        fake = render.make_target(Project([Segment(self.clips["hlg"])], preset="1080p"))
        fake.width, fake.height = 1920, 1080
        self.assertAlmostEqual(render.recommended_max_bitrate(fake, 30) / 1e6, 15.7, delta=0.3)
        self.assertGreater(render.recommended_max_bitrate(fake, 60), render.recommended_max_bitrate(fake, 30))
        self.assertGreater(render.recommended_max_bitrate(fake, 30), render.encode_bitrate(fake, 30))
        # when nothing is re-encoded there is no quality to choose
        both = Project([Segment(clip), Segment(self.clips["h264b"])])
        t2 = render.make_target(both)
        self.assertFalse(render.encodes_picture(both, t2))
        self.assertEqual(render.source_bitrate(both, t2), 0.0)
        both.segments[0].edit.pixels = 8
        self.assertTrue(render.encodes_picture(both, t2))
        self.assertAlmostEqual(render.source_bitrate(both, t2), clip.size * 8 / clip.duration, delta=1)
        self.assertEqual(render.export_fps(both, t2), 30.0)

    def test_gif_export(self):
        self.assertEqual(render.gif_size(480, 1920, 1080), (480, 270))
        self.assertEqual(render.gif_size(480, 1080, 1920), (480, 853))
        self.assertEqual(render.gif_size(640, 300, 200), (300, 200))        # never larger than the picture
        self.assertEqual(render.gif_width_choices(1920), [240, 320, 480, 640])
        self.assertEqual(render.gif_width_choices(400), [240, 320])
        self.assertEqual(render.gif_width_choices(160), [160])
        self.assertEqual(render.gif_frame_count(2.0, 15), 30)
        self.assertEqual(render.gif_frame_count(0.01, 10), 1)
        self.assertGreater(render.estimate_gif_bytes(480, 270, 60), render.estimate_gif_bytes(240, 135, 60))

        def gif(project, name, **kw):
            out = self.out / name
            calls = []
            res = render.render_gif(project, out, lambda f, s, st: calls.append((f, st)), threading.Event(), **kw)
            self.assertEqual(res.output, out)
            self.assertEqual(res.size, out.stat().st_size)
            self.assertFalse(res.lossless)
            self.assertFalse([p for p in self.out.iterdir() if p.name.startswith(".")], "temp files left")
            fr = [f for f, _ in calls]
            self.assertTrue(all(0 <= f <= 1.0001 for f in fr))
            self.assertEqual(fr, sorted(fr), "progress went backwards")
            self.assertEqual(calls[-1][1], "Making the GIF")
            self.assertGreater(fr[-1], 0.99)
            data = out.read_bytes()
            self.assertEqual(data[:6], b"GIF89a")
            self.assertEqual(data[-1], 0x3B)
            info = subprocess.run([ff.ffprobe_path(), "-v", "error", "-count_frames", "-select_streams", "v:0",
                                   "-show_entries", "stream=width,height,nb_read_frames:format=duration",
                                   "-of", "default=nw=1", str(out)], capture_output=True, text=True, check=True)
            vals = dict(line.split("=") for line in info.stdout.split())
            return res, data, vals

        def bars(path):
            """The first frame's colours in eight columns."""
            raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-i", str(path), "-frames:v", "1", "-vf",
                                  "format=rgb24,crop=iw:8:0:ih*0.6,scale=8:1:flags=area", "-f", "rawvideo",
                                  "-pix_fmt", "rgb24", "-"], capture_output=True, check=True).stdout
            return [tuple(raw[i:i + 3]) for i in range(0, 24, 3)]

        # Two seconds of an edited clip with a caption and a style, 320 wide, 10 frames a second.
        seg = Segment(self.clips["h264"])                      # 640x360
        seg.edit.end = 2.0
        seg.edit.fx = "poster"
        project = Project([seg])
        project.texts.append(TextItem(text="GIF", start=0.0, duration=2.0))
        texts = {t.id: _text(640, 360) for t in project.texts}
        res, data, vals = gif(project, "edit.gif", texts=texts, width=320, fps=10, loop=True)
        self.assertEqual((vals["width"], vals["height"]), ("320", "180"))
        self.assertEqual(int(vals["nb_read_frames"]), 20)
        self.assertAlmostEqual(float(vals["duration"]), 2.0, delta=0.11)
        self.assertIn(b"NETSCAPE2.0", data)                     # repeats forever
        self.assertIn("repeats forever", res.notes[0])
        self.assertIn("320×180", res.notes[0])
        # the caption (a red box over most of the picture in these tests) is in the GIF
        self.assertTrue(all(r > 150 and g < 90 and b < 90 for r, g, b in bars(self.out / "edit.gif")),
                        bars(self.out / "edit.gif"))

        # Plays once, at the picture's own width when the width asked for is larger; twice as fast.
        fast = Segment(self.clips["h264b"])                    # 4 s
        fast.edit.speed = 2.0
        res, data, vals = gif(Project([fast]), "once.gif", width=2000, fps=15, loop=False)
        self.assertEqual((vals["width"], vals["height"]), ("640", "360"))
        self.assertEqual(int(vals["nb_read_frames"]), 30)
        self.assertNotIn(b"NETSCAPE2.0", data)                  # no loop block: plays once
        self.assertIn("plays once", res.notes[0])
        # the picture is the clip's own: the colour bars of the test picture, not black or grey
        cells = bars(self.out / "once.gif")
        self.assertGreater(len({(r > 128, g > 128, b > 128) for r, g, b in cells}), 3, cells)

        # HDR portrait footage: upright, and in normal colours (bright, not washed-out grey).
        res, data, vals = gif(Project([Segment(self.clips["hlg"])]), "hdr.gif", width=240, fps=10, loop=True)
        self.assertEqual((vals["width"], vals["height"]), ("240", "427"))
        pix = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-i", str(self.out / "hdr.gif"), "-frames:v", "1",
                              "-vf", "scale=1:8:flags=area", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                             capture_output=True, check=True).stdout
        self.assertGreater(max(pix) - min(pix), 150, list(pix))

        # Cancelling leaves nothing behind, and an existing file is kept.
        keep = self.out / "keep.gif"
        keep.write_bytes(b"old")
        cancel = threading.Event()

        def stop(f, s, st):
            if f > 0.7:
                cancel.set()

        with self.assertRaises(render.Cancelled):
            render.render_gif(Project([Segment(self.clips["h264"])]), keep, stop, cancel, width=640, fps=25)
        self.assertEqual(keep.read_bytes(), b"old")
        keep.unlink()
        self.assertFalse([p for p in self.out.iterdir() if p.name.startswith(".")], "temp files left")

    def test_orientation_outliers(self):
        from types import SimpleNamespace as NS
        from lossless_studio.project import orientation_outliers

        def seg(w, h, rotate=0, kind="video", error=None):
            return NS(kind=kind, edit=NS(rotate=rotate), clip=NS(error=error, v=NS(display_size=(w, h))))
        tall, wide = (1080, 1920), (1920, 1080)
        segs = [seg(*tall) for _ in range(97)] + [seg(*wide) for _ in range(3)]
        word, few, total = orientation_outliers(segs)
        self.assertEqual((word, len(few), total), ("landscape", 3, 100))
        self.assertTrue(all(s in segs[97:] for s in few))
        word, few, total = orientation_outliers([seg(*wide), seg(*wide), seg(*tall), seg(*wide)])
        self.assertEqual((word, len(few), total), ("portrait", 1, 4))
        # the clip's own rotation counts: once turned, it no longer stands out
        self.assertEqual(orientation_outliers([seg(*wide), seg(*wide), seg(*tall, rotate=90)])[0], "")
        self.assertEqual(orientation_outliers([seg(*wide), seg(*wide), seg(*wide, rotate=270)])[0], "portrait")
        # nothing to say: too few clips, all alike, mixed about evenly, square, photos, unreadable files
        self.assertEqual(orientation_outliers([seg(*wide), seg(*tall)]), ("", [], 2))
        self.assertEqual(orientation_outliers([seg(*wide)] * 5)[0], "")
        self.assertEqual(orientation_outliers([seg(*wide)] * 5 + [seg(*tall)] * 4)[0], "")
        self.assertEqual(orientation_outliers([seg(*wide)] * 5 + [seg(1080, 1100)])[0], "")
        self.assertEqual(orientation_outliers([seg(*wide)] * 5 + [seg(*tall, kind="image")])[0], "")
        self.assertEqual(orientation_outliers([seg(*wide)] * 5 + [seg(*tall, error="bad")])[0], "")
        self.assertEqual(orientation_outliers([]), ("", [], 0))

    def test_preview_frame(self):
        seg = Segment(self.clips["hlg"])
        seg.edit.look = "bw"
        png = render.preview_frame(seg, Project([seg]), 1.0, 320)
        self.assertTrue(png and png.startswith(b"\x89PNG"))


def _png(w, h) -> bytes:
    """A caption-like RGBA PNG (made by FFmpeg, so the tests need no Qt)."""
    return ff.run([ff.ffmpeg_path(), "-v", "error", "-f", "lavfi", "-i", f"color=c=red@0.7:s={w}x{h}",
                   "-frames:v", "1", "-pix_fmt", "rgba", "-f", "image2pipe", "-c:v", "png", "pipe:1"]).stdout


def _text(w, h) -> "render.TextRender":
    return render.TextRender(_png(w, h), 20, 30, w, h)


def _pitch(path) -> float:
    """Main frequency of the sound, from how often the wave crosses zero."""
    raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-i", str(path), "-vn", "-ac", "1", "-ar", "8000",
                          "-f", "s16le", "-"], capture_output=True, check=True).stdout
    import array
    x = array.array("h", raw[:len(raw) // 2 * 2])
    x = x[2000:-2000] if len(x) > 8000 else x          # away from the edges
    crossings = sum(1 for i in range(1, len(x)) if (x[i - 1] < 0) != (x[i] < 0))
    return crossings / 2 / (len(x) / 8000)


def _adur(path) -> float:
    return float(ff.decode(ff.run([ff.ffprobe_path(), "-v", "error", "-select_streams", "a:0",
                                   "-show_entries", "stream=duration", "-of", "csv=p=0",
                                   str(path)]).stdout).strip())


if __name__ == "__main__":
    unittest.main()
