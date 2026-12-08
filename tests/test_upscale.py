"""Tests of AI upscaling (lossless_studio/upscale.py).

The pure parts always run. The real run needs the upscaler (the ``realesrgan`` folder, or
LOSSLESS_STUDIO_REALESRGAN_DIR) and a graphics card with Vulkan; it is skipped without them.

Run:  python -m unittest tests.test_upscale -v
"""

import io
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from fractions import Fraction
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from lossless_studio import ffmpeg_tools as ff  # noqa: E402
from lossless_studio import upscale  # noqa: E402
from lossless_studio.media import probe  # noqa: E402
from lossless_studio.merger import Cancelled, MergeError  # noqa: E402


def make(out: Path, size="640x360", seconds=2, vcodec=("-c:v", "libx264", "-preset", "veryfast"), sound=True,
         pix="yuv420p", extra=()):
    a = ["-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration={seconds}"] if sound else []
    subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y",
                    "-f", "lavfi", "-i", f"testsrc2=size={size}:rate=30:duration={seconds}", *a,
                    *vcodec, "-pix_fmt", pix, *(["-c:a", "aac", "-b:a", "128k"] if sound else []), *extra, str(out)],
                   check=True)


class UpscaleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="ls-upscale-test-"))
        make(cls.root / "a.mp4")
        cls.clip = probe(cls.root / "a.mp4")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, ignore_errors=True)

    # ------------------------------------------------------------ pure parts
    def test_sizes_and_limits(self):
        self.assertEqual(upscale.output_size(1920, 1080, 2), (3840, 2160))
        self.assertEqual(upscale.output_size(853, 480, 2), (1706, 960))
        self.assertEqual(upscale.output_size(1281, 721, 4), (5124, 2884))
        self.assertIsNone(upscale.refusal(self.clip, 2))
        self.assertIsNone(upscale.refusal(self.clip, 4))
        big = probe(self.root / "a.mp4")
        big.video[0].width, big.video[0].height = 3840, 2160
        self.assertIsNone(upscale.refusal(big, 2))                    # 4K -> 8K is the limit
        self.assertIn("8K", upscale.refusal(big, 4))
        big.video[0].width = 3842
        self.assertIn("larger than 8K", upscale.refusal(big, 2))
        tall = probe(self.root / "a.mp4")                             # a rotated phone clip counts as shown
        tall.video[0].width, tall.video[0].height, tall.video[0].rotation = 3840, 2160, 90
        self.assertIn("8640 × 15360", upscale.refusal(tall, 4) or "")
        self.assertIsNone(upscale.refusal(tall, 2))

    def test_groups(self):
        self.assertEqual(upscale.groups(0), [])
        self.assertEqual(upscale.groups(5, 24), [(0, 5)])
        self.assertEqual(upscale.groups(48, 24), [(0, 24), (24, 24)])
        self.assertEqual(upscale.groups(50, 24), [(0, 24), (24, 24), (48, 2)])
        self.assertEqual(sum(n for _, n in upscale.groups(1000)), 1000)

    def test_models(self):
        # the Fast model makes 2x and 4x itself; the Detailed one only 4x (its 2x is broken)
        self.assertEqual(upscale.model_scale("fast", 2), 2)
        self.assertEqual(upscale.model_scale("fast", 4), 4)
        self.assertEqual(upscale.model_scale("detailed", 2), 4)
        self.assertEqual(upscale.model_scale("detailed", 4), 4)
        cmd = upscale.upscale_cmd(r"C:\x\realesrgan\realesrgan-ncnn-vulkan.exe", Path("in"), Path("out"), "detailed", 2)
        self.assertEqual(cmd[cmd.index("-n") + 1], "realesrgan-x4plus")
        self.assertEqual(cmd[cmd.index("-s") + 1], "4")
        self.assertTrue(cmd[cmd.index("-m") + 1].endswith("models"))
        self.assertEqual(cmd[cmd.index("-f") + 1], "png")

    def test_commands(self):
        c = self.clip
        self.assertEqual(upscale.frame_rate(c), Fraction(30))
        self.assertEqual(upscale.frame_count(c, 0.5, 1.5), 30)
        dec = upscale.decode_cmd(c, 0.5, 1.5)
        self.assertEqual(dec[dec.index("-ss") + 1], "0.500000")
        self.assertEqual(dec[dec.index("-t") + 1], "1.000000")
        self.assertEqual(dec[dec.index("-frames:v") + 1], "30")
        self.assertIn("fps=30/1", dec[dec.index("-vf") + 1])
        self.assertLess(dec.index("-ss"), dec.index("-i"))            # seek before reading: fast and exact
        out = self.root / "o.mp4"
        enc = upscale.encode_cmd(c, 0.5, 1.5, (1280, 720), out)
        self.assertIn("libx264", enc)
        self.assertIn("scale=1280:720", enc[enc.index("-vf") + 1])
        self.assertEqual(enc[enc.index("-c:a") + 1], "copy")          # AAC sound is copied
        self.assertEqual(enc[-1], str(out))
        self.assertEqual(enc[enc.index("-framerate") + 1], "30/1")
        silent = probe(self.root / "a.mp4")
        silent.audio.clear()
        enc = upscale.encode_cmd(silent, 0, 1, (1280, 720), out)
        self.assertNotIn("-c:a", enc)
        self.assertEqual(enc.count("-i"), 1)
        hevc = probe(self.root / "a.mp4")
        hevc.video[0].codec = "hevc"
        hevc.audio[0].codec = "pcm_s16le"
        enc = upscale.encode_cmd(hevc, 0, 1, (1280, 720), out)
        self.assertIn("libx265", enc)
        self.assertEqual(enc[enc.index("-c:a") + 1], "aac")           # PCM cannot go into MP4

    def test_output_name(self):
        out = upscale.default_output(self.clip, 2)
        self.assertEqual(out, self.root / "a_upscaled_2x.mp4")
        out.write_bytes(b"x")
        self.assertEqual(upscale.default_output(self.clip, 2), self.root / "a_upscaled_2x_2.mp4")
        out.unlink()
        self.assertEqual(upscale.default_output(self.clip, 4).name, "a_upscaled_4x.mp4")
        with mock.patch.object(upscale, "_writable", return_value=False):   # e.g. a read-only card
            self.assertNotEqual(upscale.default_output(self.clip, 2).parent, self.root)

    def test_png_stream(self):
        dec = subprocess.run(upscale.decode_cmd(self.clip, 0.0, 0.2), capture_output=True, check=True).stdout
        s = io.BytesIO(dec)
        pics = []
        while (p := upscale.read_png(s)) is not None:
            pics.append(p)
        self.assertEqual(len(pics), 6)
        self.assertTrue(all(p.startswith(upscale.PNG_SIG) and p.endswith(b"IEND\xaeB`\x82") for p in pics))
        self.assertEqual(sum(map(len, pics)), len(dec))
        self.assertIsNone(upscale.read_png(io.BytesIO(dec[:100])))    # cut off in the middle: the end
        with self.assertRaises(MergeError):
            upscale.read_png(io.BytesIO(b"not a png at all"))

    def test_missing_upscaler_and_messages(self):
        with mock.patch.object(ff, "upscaler_path", return_value=None):
            self.assertFalse(upscale.available())
            with self.assertRaises(upscale.UpscalerMissing):
                upscale.upscale(self.clip, 0, 1, 2, "fast", self.root / "x.mp4", lambda *a: None, threading.Event())
        self.assertFalse((self.root / "x.mp4").exists())
        self.assertIn("graphics card", upscale.explain("invalid gpu device"))
        self.assertIn("graphics card", upscale.explain("vkCreateInstance failed -9"))
        self.assertIn("out of memory", upscale.explain("vkAllocateMemory failed -2"))
        self.assertIn("stopped with an error", upscale.explain("something odd\n12.50%"))
        self.assertNotIn("12.50%", upscale.explain("something odd\n12.50%"))
        with mock.patch.dict(os.environ, {"LOSSLESS_STUDIO_REALESRGAN_DIR": str(self.root / "nothing-here")}):
            ff.upscaler_path()                                         # a wrong folder is simply skipped

    def test_original_is_never_the_output(self):
        if not upscale.available():
            self.skipTest("no upscaler")
        with self.assertRaises(MergeError):
            upscale.upscale(self.clip, 0, 1, 2, "fast", self.clip.path, lambda *a: None, threading.Event())
        self.assertGreater(self.clip.path.stat().st_size, 1000)

    # ------------------------------------------------------------ the real thing
    def _run(self, clip, model, factor, start, end, name):
        out = self.root / name
        calls = []
        t0 = time.monotonic()
        res = upscale.upscale(clip, start, end, factor, model, out, lambda f, s, st: calls.append((f, st)),
                              threading.Event())
        took = time.monotonic() - t0
        self.assertEqual(res, out)
        m = probe(out)
        self.assertIsNone(m.error)
        fr = [f for f, _ in calls]
        self.assertTrue(fr == sorted(fr) and fr[-1] == 1.0 and all(0 <= f <= 1 for f in fr), fr[:5])
        self.assertFalse([p for p in self.root.iterdir() if p.name.startswith(".")], "temp files left")
        n = int(subprocess.run([ff.ffprobe_path(), "-v", "error", "-count_frames", "-select_streams", "v:0",
                                "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", str(out)],
                               capture_output=True, text=True, check=True).stdout.strip())
        print(f"\n  {model} {factor}x: {n} frames in {took:.1f} s = {n / took:.2f} frames/s "
              f"({m.v.width}x{m.v.height})", file=sys.stderr)
        return m, n

    def test_real_run(self):
        if not upscale.available():
            self.skipTest("no upscaler")
        c = self.clip
        for model in ("fast", "detailed"):
            m, n = self._run(c, model, 2, 0.5, 1.5, f"real_{model}.mp4")
            self.assertEqual((m.v.width, m.v.height), (1280, 720))
            self.assertEqual(n, 30)
            self.assertAlmostEqual(m.duration, 1.0, delta=0.12)
            self.assertEqual(m.v.codec, "h264")
            self.assertIsNotNone(m.a, "the sound is kept")
            self.assertEqual(m.a.codec, "aac")
            self.assertEqual(m.v.rotation, 0)
        # more frames than one group, 4x, and the picture really is the source enlarged
        m, n = self._run(c, "fast", 4, 0.0, 2.0, "real_fast4.mp4")
        self.assertEqual((m.v.width, m.v.height), (2560, 1440))
        self.assertEqual(n, 60)

        def gray(path, t, extra=""):
            raw = subprocess.run([ff.ffmpeg_path(), "-v", "error", "-ss", str(t), "-i", str(path), "-frames:v", "1",
                                  "-vf", extra + "scale=320:180:flags=area,format=gray", "-f", "rawvideo", "-"],
                                 capture_output=True, check=True).stdout
            self.assertEqual(len(raw), 320 * 180)
            return raw

        for t in (0.2, 1.7):                                          # also in the third group of frames
            a, b = gray(c.path, t), gray(self.root / "real_fast4.mp4", t)
            self.assertLess(sum(abs(x - y) for x, y in zip(a, b)) / len(a), 6.0, f"same picture at {t} s")
        a, b = gray(c.path, 0.2), gray(self.root / "real_fast4.mp4", 1.7)
        self.assertGreater(sum(abs(x - y) for x, y in zip(a, b)) / len(a), 6.0, "other times do differ")

    def test_real_rotated_hdr_without_sound(self):
        """A 10-bit HLG clip recorded upright on a phone (rotation tag), no sound, HEVC."""
        if not upscale.available():
            self.skipTest("no upscaler")
        tmp = self.root / "hlg_tmp.mov"
        make(tmp, size="320x180", seconds=1, sound=False, pix="yuv420p10le",
             vcodec=("-c:v", "libx265", "-tag:v", "hvc1", "-x265-params",
                     "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc"))
        subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "90",
                        "-i", str(tmp), "-map", "0", "-c", "copy", str(self.root / "hlg.mov")], check=True)
        clip = probe(self.root / "hlg.mov")
        self.assertEqual(clip.v.display_size, (180, 320))
        m, n = self._run(clip, "fast", 2, 0.0, 1.0, "real_hlg.mp4")
        self.assertEqual((m.v.width, m.v.height), (360, 640))         # upright, no rotation tag needed
        self.assertEqual(m.v.rotation, 0)
        self.assertEqual(m.v.codec, "hevc")
        self.assertEqual(m.v.pix_fmt, "yuv420p")                      # normal (SDR) colours
        self.assertEqual(m.v.color_transfer, "bt709")
        self.assertIsNone(m.a)
        self.assertEqual(n, 30)

    def test_real_cancel(self):
        if not upscale.available():
            self.skipTest("no upscaler")
        out = self.root / "cancelled.mp4"
        ev = threading.Event()
        seen = []

        def progress(f, s, st):
            seen.append(f)
            if f > 0:
                ev.set()                                              # cancel as soon as it is under way

        t0 = time.monotonic()
        with self.assertRaises(Cancelled):
            upscale.upscale(self.clip, 0.0, 2.0, 4, "detailed", out, progress, ev)
        self.assertLess(time.monotonic() - t0, 60)
        self.assertFalse(out.exists())
        self.assertFalse([p for p in self.root.iterdir() if p.name.startswith(".")], "partial file left")
        self.assertFalse(list(Path(tempfile.gettempdir()).glob("ls-upscale-*/in")), "temp frames left")


if __name__ == "__main__":
    unittest.main()
