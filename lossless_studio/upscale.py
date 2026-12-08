"""AI upscaling of a clip with Real-ESRGAN (realesrgan-ncnn-vulkan, shipped in ``realesrgan``).

The part of the file a clip uses is decoded once, upscaled a few frames at a time on the
graphics card and encoded into a NEW video file; the original file is never changed.
Frames only exist as pictures on disk for one small group at a time (4K PNGs are huge).

    decoder (FFmpeg, PNG stream) -> group of frames -> Real-ESRGAN -> encoder (FFmpeg)
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import threading
import time
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

from . import ffmpeg_tools as ff
from .appdirs import sub
from .media import Clip
from .merger import Cancelled, MergeError

FACTORS = (2, 4)
MAX_SIDE = 7680                 # longest side of the result (8K)
GROUP = 24                      # frames upscaled per run of the upscaler
last_device = ""                # graphics card the upscaler listed first (for messages)
PNG_SIG = b"\x89PNG\r\n\x1a\n"


@dataclass(frozen=True)
class Model:
    key: str
    name: str                   # file name in realesrgan/models
    label: str
    hint: str
    native: tuple[int, ...]     # factors the model makes by itself


MODELS = {
    "fast": Model("fast", "realesr-animevideov3", "Fast",
                  "Best for animation, games, screen recordings and clean video.", (2, 3, 4)),
    "detailed": Model("detailed", "realesrgan-x4plus", "Detailed",
                      "Slow. For real footage: brings out more texture.", (4,)),
}

NOTE = ("The upscaler invents detail that looks plausible; it cannot bring back what the camera "
        "never recorded. It can look artificial, most of all on faces and noisy footage. It needs "
        "a graphics card and takes long: often minutes for every minute of video, with the "
        "Detailed model much longer.")

HDR_TRANSFERS = {"arib-std-b67", "smpte2084"}
COPY_AUDIO = {"aac", "mp3", "ac3", "eac3", "alac", "opus"}


class UpscalerMissing(MergeError):
    pass


def available() -> bool:
    return ff.upscaler_path() is not None


def model_scale(model: str, factor: int) -> int:
    """The factor the upscaler itself is run at. A model that only makes 4x is run at 4x and
    the encoder scales the result down (its own 2x mode gives a broken picture)."""
    m = MODELS[model]
    return factor if factor in m.native else max(m.native)


def output_size(width: int, height: int, factor: int) -> tuple[int, int]:
    """Size of the upscaled picture (even numbers, as video needs)."""
    w, h = width * factor, height * factor
    return w - w % 2, h - h % 2


def refusal(clip: Clip, factor: int) -> str | None:
    """Why this clip cannot be upscaled by *factor* (None = it can)."""
    if clip.error or clip.v is None or clip.is_image:
        return "Only video clips can be upscaled."
    w, h = output_size(*clip.v.display_size, factor)
    if max(w, h) > MAX_SIDE:
        return (f"{factor}× would make {w} × {h}, which is larger than 8K "
                f"({MAX_SIDE} pixels on the long side). Choose a smaller factor.")
    return None


def groups(frames: int, size: int = GROUP) -> list[tuple[int, int]]:
    """(first frame, count) of each group the frames are upscaled in."""
    return [(a, min(size, frames - a)) for a in range(0, max(0, frames), max(1, size))]


def frame_rate(clip: Clip) -> Fraction:
    fps = clip.v.nominal_fps if clip.v else 30.0
    if not fps or fps <= 0:
        fps = 30.0
    return Fraction(fps).limit_denominator(1001)


def frame_count(clip: Clip, start: float, end: float) -> int:
    return max(1, round((end - start) * float(frame_rate(clip))))


def default_output(clip: Clip, factor: int) -> Path:
    """<name>_upscaled_2x.mp4 next to the original (a number is added if that exists);
    in the app's own folder when the original's folder cannot be written to."""
    src = clip.source or clip.path
    folder = src.parent
    if not _writable(folder):
        folder = sub("upscaled")
    base = f"{src.stem}_upscaled_{factor}x"
    out = folder / f"{base}.mp4"
    n = 2
    while out.exists():
        out = folder / f"{base}_{n}.mp4"
        n += 1
    return out


def _writable(folder: Path) -> bool:
    try:
        fd, name = tempfile.mkstemp(prefix=".ls-", dir=str(folder))
        os.close(fd)
        os.unlink(name)
        return True
    except OSError:
        return False


# ------------------------------------------------------------------ commands
def decode_cmd(clip: Clip, start: float, end: float) -> list[str]:
    """FFmpeg writing the frames of [start, end) as a stream of PNGs: upright, at a constant
    rate, 8-bit. HDR video is brought to normal (SDR) colours first."""
    vf = []
    if clip.v.color_transfer in HDR_TRANSFERS:
        from .render import _tonemap
        vf += _tonemap(clip)
    r = frame_rate(clip)
    vf += [f"fps={r.numerator}/{r.denominator}", "format=rgb24"]
    return [ff.ffmpeg_path(), "-hide_banner", "-v", "error", "-nostdin",
            "-ss", f"{max(0.0, start):.6f}", "-t", f"{max(0.001, end - start):.6f}", "-i", str(clip.path),
            "-map", "0:v:0", "-an", "-sn", "-vf", ",".join(vf),
            "-frames:v", str(frame_count(clip, start, end)),
            "-c:v", "png", "-compression_level", "1", "-f", "image2pipe", "-"]


def upscale_cmd(exe: str, src: Path, dst: Path, model: str, factor: int) -> list[str]:
    return [exe, "-i", str(src), "-o", str(dst), "-n", MODELS[model].name, "-s", str(model_scale(model, factor)),
            "-m", str(Path(exe).parent / "models"), "-f", "png"]


def encode_cmd(clip: Clip, start: float, end: float, size: tuple[int, int], out: Path) -> list[str]:
    """FFmpeg reading the upscaled PNGs from its input and writing the new file, with the
    original sound of the same range."""
    r = frame_rate(clip)
    w, h = size
    hevc = clip.v.codec in ("hevc", "h265")
    args = [ff.ffmpeg_path(), "-hide_banner", "-v", "error", "-y",
            "-f", "image2pipe", "-framerate", f"{r.numerator}/{r.denominator}", "-c:v", "png", "-i", "-"]
    if clip.a is not None:
        args += ["-ss", f"{max(0.0, start):.6f}", "-t", f"{max(0.001, end - start):.6f}", "-vn", "-sn",
                 "-i", str(clip.path)]
    args += ["-map", "0:v:0"]
    if clip.a is not None:
        args += ["-map", "1:a:0"]
    args += ["-vf", f"scale={w}:{h}:flags=lanczos:out_color_matrix=bt709:out_range=tv,format=yuv420p,"
                    "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
             "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv"]
    if hevc:
        args += ["-c:v", "libx265", "-preset", "medium", "-crf", "17", "-tag:v", "hvc1",
                 "-x265-params", "log-level=error"]
    else:
        args += ["-c:v", "libx264", "-preset", "medium", "-crf", "15"]
    if clip.a is not None:
        args += ["-c:a", "copy"] if clip.a.codec in COPY_AUDIO else ["-c:a", "aac", "-b:a", "256k"]
    return args + ["-movflags", "+faststart", "-f", "mp4", str(out)]


# ------------------------------------------------------------------ running
def read_png(stream) -> bytes | None:
    """The next PNG of a stream of PNGs (None at its end)."""
    head = stream.read(8)
    if len(head) < 8:
        return None
    if head != PNG_SIG:
        raise MergeError("The video could not be read as pictures.")
    parts = [head]
    while True:
        h = stream.read(8)
        if len(h) < 8:
            return None
        n = int.from_bytes(h[:4], "big")
        body = stream.read(n + 4)
        if len(body) < n + 4:
            return None
        parts += [h, body]
        if h[4:] == b"IEND":
            return b"".join(parts)


def explain(log: str) -> str:
    """A readable reason for a failure of the upscaler, from what it printed."""
    low = log.lower()
    if "invalid gpu device" in low or "vkcreateinstance" in low or "no vulkan" in low or "vkenumerate" in low:
        return ("No graphics card that can run the upscaler was found. It needs a graphics card with "
                "Vulkan support and a current driver.")
    if "vkallocatememory" in low or "out of memory" in low or "vkqueuesubmit" in low or "device lost" in low:
        return ("The graphics card ran out of memory or stopped responding. Close other programs that "
                "use it (games, browsers with video), or try the 2× factor.")
    if "failed" in low and "model" in low or "fopen" in low:
        return "The upscaler's model files are missing. Install Lossless Studio again."
    tail = "\n".join(line for line in log.strip().splitlines()[-6:] if "%" not in line)
    return "The upscaler stopped with an error." + (f"\n\n{tail}" if tail else "")


def _kill(*procs):
    for p in procs:
        if p is not None and p.poll() is None:
            try:
                p.kill()
            except OSError:
                pass
    for p in procs:
        if p is not None:
            try:
                p.wait(timeout=5)
            except (subprocess.TimeoutExpired, OSError):
                pass


def _run_upscaler(cmd: list[str], cancel: threading.Event, on_frame) -> str:
    """Runs the upscaler on one group; returns what it printed. *on_frame()* is called for
    every finished picture."""
    p = subprocess.Popen(cmd + ["-v"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                         creationflags=ff.CREATE_NO_WINDOW)
    lines: list[str] = []

    def pump():
        for raw in p.stderr:
            line = ff.decode(raw).strip()
            if line.endswith(" done"):
                on_frame()
            elif line and not line.endswith("%"):
                lines.append(line)

    t = threading.Thread(target=pump, daemon=True)
    t.start()
    try:
        while p.poll() is None:
            if cancel.is_set():
                raise Cancelled()
            time.sleep(0.05)
    finally:
        _kill(p)
        t.join(timeout=5)
        p.stderr.close()
    for line in lines:                      # "[0 NVIDIA GeForce ...]  queueC=..." names the card
        if line.startswith("[") and "]" in line and "queueC" in line:
            global last_device
            last_device = line[1:line.index("]")].split(" ", 1)[-1]
            break
    return "\n".join(lines)


def upscale(clip: Clip, start: float, end: float, factor: int, model: str, out: Path,
            progress, cancel: threading.Event) -> Path:
    """Upscale [start, end) of *clip* into the new file *out*. progress(fraction, None, text).
    Raises Cancelled, or MergeError with a message a person can read."""
    exe = ff.upscaler_path()
    if exe is None:
        raise UpscalerMissing("The AI upscaler is not installed (the 'realesrgan' folder next to the app "
                              "is missing).")
    why = refusal(clip, factor)
    if why:
        raise MergeError(why)
    out = Path(out)
    if out.resolve() in {clip.path.resolve(), (clip.source or clip.path).resolve()}:
        raise MergeError("Choose a new file name: the original is never overwritten.")
    size = output_size(*clip.v.display_size, factor)
    total = frame_count(clip, start, end)
    part = out.with_name(f".{out.stem}.part.mp4")
    work = Path(tempfile.mkdtemp(prefix="ls-upscale-"))
    dec = enc = None
    enc_log = tempfile.TemporaryFile()
    dec_log = tempfile.TemporaryFile()
    done = 0
    began = time.monotonic()

    def report(extra: float = 0.0):
        n = done + extra
        took = time.monotonic() - began
        rate = f"   ·   {n / took:.1f} frames a second" if took > 3 and n >= 2 else ""
        progress(min(0.999, n / total), None, f"AI upscaling: frame {min(total, int(n))} of {total}{rate}")

    try:
        out.parent.mkdir(parents=True, exist_ok=True)
        dec = subprocess.Popen(decode_cmd(clip, start, end), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=dec_log, creationflags=ff.CREATE_NO_WINDOW)
        enc = subprocess.Popen(encode_cmd(clip, start, end, size, part), stdin=subprocess.PIPE,
                               stdout=subprocess.DEVNULL, stderr=enc_log, creationflags=ff.CREATE_NO_WINDOW)
        report()
        ended = False
        while not ended:
            if cancel.is_set():
                raise Cancelled()
            src, dst = work / "in", work / "out"
            src.mkdir()
            dst.mkdir()
            names = []
            while len(names) < GROUP:
                png = read_png(dec.stdout)
                if png is None:
                    ended = True
                    break
                name = f"{done + len(names):08d}.png"
                (src / name).write_bytes(png)
                names.append(name)
                if cancel.is_set():
                    raise Cancelled()
            if names:
                made = [0]

                def on_frame(made=made):
                    made[0] += 1
                    report(min(len(names), made[0]) * 0.9)

                log = _run_upscaler(upscale_cmd(exe, src, dst, model, factor), cancel, on_frame)
                missing = [n for n in names if not (dst / n).is_file() or (dst / n).stat().st_size == 0]
                if missing:
                    raise MergeError(explain(log))
                for n in names:
                    if cancel.is_set():
                        raise Cancelled()
                    try:
                        enc.stdin.write((dst / n).read_bytes())
                    except (BrokenPipeError, OSError):
                        raise MergeError("The new video could not be written.\n\n" + _tail(enc_log)) from None
                done += len(names)
                report()
            shutil.rmtree(src, ignore_errors=True)
            shutil.rmtree(dst, ignore_errors=True)
        if done == 0:
            raise MergeError("No picture could be read from this clip.\n\n" + _tail(dec_log))
        enc.stdin.close()
        while enc.poll() is None:
            if cancel.is_set():
                raise Cancelled()
            time.sleep(0.05)
        if enc.returncode != 0 or not part.exists() or part.stat().st_size == 0:
            raise MergeError("The new video could not be written.\n\n" + _tail(enc_log))
        os.replace(part, out)
        progress(1.0, None, "AI upscaling: done")
        return out
    finally:
        _kill(dec, enc)
        for f in (enc_log, dec_log, dec and dec.stdout, enc and enc.stdin):
            if f is None:
                continue
            try:
                f.close()
            except OSError:
                pass
        shutil.rmtree(work, ignore_errors=True)
        try:
            part.unlink()
        except OSError:
            pass


def _tail(log) -> str:
    try:
        log.seek(0)
        return ff.decode(log.read())[-800:].strip()
    except (OSError, ValueError):
        return ""
