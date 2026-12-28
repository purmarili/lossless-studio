"""Drive the real main window: merge flows and the editor, with screenshots.

Usage: python tests/ui_smoke.py <samples-root> <screenshot-dir> [--offscreen]
Dialogs are auto-answered so the run is unattended.
"""

import os
import subprocess
import sys
import time
from pathlib import Path

if "--offscreen" in sys.argv:
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
os.environ.setdefault("QT_LOGGING_RULES", "qt.multimedia*=false")
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from PySide6.QtCore import QEventLoop, QTimer  # noqa: E402
from PySide6.QtWidgets import QApplication, QFileDialog  # noqa: E402

from lossless_studio import compat, ffmpeg_tools as ff  # noqa: E402
from lossless_studio.media import probe  # noqa: E402
from lossless_studio.ui import dialogs as mw_dialogs, main_window as mw, preview as mw_preview, theme  # noqa: E402

samples, shots = Path(sys.argv[1]), Path(sys.argv[2])
shots.mkdir(parents=True, exist_ok=True)
answers: list[str] = []
asked: list[str] = []
said: dict[str, str] = {}              # title -> text of the last dialog with that title


def fake_ask(parent, title, text, buttons, issues=None, footer=None):
    asked.append(title)
    said[title] = text
    print(f"  [dialog] {title} -> {[b[0] for b in buttons]}")
    return answers.pop(0) if answers else buttons[-1][0]


exports: list[dict] = []


gif_mode = {"on": False}
gif_seen: dict = {}


def fake_export(parent, *a, **kw):
    """The real export dialog, shown but not waited for: looks at it, picks a bit rate of its own."""
    dlg = mw_dialogs.ExportDialog(parent, *a, **kw)
    dlg.show()
    asked.append("Export edited video")
    if gif_mode["on"]:
        # Animated GIF: the quality panel gives way to size, frame rate and repeat
        assert dlg.format.count() == 2 and not dlg.is_gif() and dlg.quality_frame.isVisible()
        video_text = dlg.size.text()
        dlg.format.setCurrentIndex(dlg.format.findData("gif"))
        assert dlg.is_gif() and dlg.gif_frame.isVisible() and not dlg.quality_frame.isVisible()
        assert "256 colours" in dlg.body.text() and "without sound" in dlg.body.text()
        assert dlg.gif_width.count() >= 1 and dlg.gif_fps.count() == 4 and dlg.gif_loop.count() == 2
        assert (dlg.gif_fps.currentData(), dlg.gif_loop.currentData()) == (15, True)       # the defaults
        big = dlg.gif_size_text()
        assert "Size of the GIF: roughly " in big and big != video_text, big
        dlg.gif_width.setCurrentIndex(0)
        dlg.gif_fps.setCurrentIndex(dlg.gif_fps.findData(10))
        dlg.gif_loop.setCurrentIndex(dlg.gif_loop.findData(False))
        assert dlg.go.isEnabled(), dlg.gif_note.text()
        shot("16_export_gif", dlg)
        gif_seen.update(note=dlg.gif_note.text(), size=dlg.size.text(), width=dlg.gif_width.currentText(), big=big)
        choice = dlg.gif_choice()
        dlg.close()
        return choice
    high = dlg.size.text()
    said["Export edited video"] = dlg.text + "\n\n" + high
    assert dlg.quality.isEnabled() and dlg.quality.currentData() == "high" and not dlg.mbps.isVisible()
    dlg.quality.setCurrentIndex(dlg.quality.findData("small"))
    small = dlg.size.text()
    dlg.quality.setCurrentIndex(dlg.quality.findData("custom"))
    dlg.mbps.setValue(2.0)
    assert dlg.mbps.isVisible() and "Recommended upper limit: about " in dlg.note.text(), dlg.note.text()
    shot("15_export_quality", dlg)
    exports.append({"high": high, "small": small, "custom": dlg.size.text(), "note": dlg.note.text()})
    choice = dlg.result_choice()
    dlg.close()
    return choice


mw.ask = fake_ask
mw.ask_export = fake_export
mw.inform = lambda p, t, x: asked.append(t)

app = QApplication(sys.argv)
app.setStyle("Fusion")
app.setStyleSheet(theme.STYLESHEET)
win = mw.MainWindow()
kept = {k: win.settings.value(k) for k in ("export_quality", "export_mbps", "export_format", "gif_width",
                                           "gif_fps", "gif_loop")}      # put back at the end
for k in kept:
    win.settings.remove(k)
win.resize(1440, 900)
win.show()


def pump(cond, timeout=120):
    end = time.time() + timeout
    while not cond() and time.time() < end:
        app.processEvents(QEventLoop.ProcessEventsFlag.AllEvents, 50)
        time.sleep(0.01)
    assert cond(), "timed out"


def shot(name, widget=None):
    pump(lambda: True, 0.4)
    (widget or win).grab().save(str(shots / f"{name}.png"))


def load(folder, n):
    win.dirty = False
    win.load_folder(samples / folder)
    pump(lambda: win.stack.currentIndex() == 2)
    pump(lambda: len(win.thumbs) >= n, 60)


def names():
    return [s.clip.name for s in win.project.segments]


shot("01_empty")

# --- Lossless merge of a 4K folder --------------------------------------------
load("4k60", 3)
print("order:", names())
assert names()[0] == "Видео запись.mp4"
assert win.merge_btn.text() == "Merge Videos"
shot("02_loaded_4k")
out = shots / "ui_merged_ვიდეო.mp4"
out.unlink(missing_ok=True)
win._run_merge(win.ordered_clips(), out, None)
pump(lambda: win.merge_thread is None, 120)
m = probe(out)
print(f"merged: {m.duration:.2f}s {m.v.width}x{m.v.height}")
assert abs(m.duration - 9) < 0.2 and asked[-1] == "Merge complete", asked

# Overwrite protection
asked.clear()
before = out.stat().st_mtime
answers[:] = ["back"]
calls = iter([(str(out), ""), ("", "")])
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: next(calls))
assert win._ask_output(win.ordered_clips(), True) is None and "File already exists" in asked
assert out.stat().st_mtime == before
out.unlink()

# --- Cancel a re-encode ---------------------------------------------------------
load("mixed", 3)
assert win.report.blockers
out2 = shots / "cancel_test.mp4"
win._run_merge(win.ordered_clips(), out2, compat.encode_target(win.ordered_clips()))
pump(lambda: win.progress_bar.value() > 0, 60)
win.cancel_merge()
pump(lambda: win.merge_thread is None, 60)
assert not out2.exists() and not [p for p in shots.iterdir() if p.name.startswith(".")]

# --- iPhone Auto-FPS folder: convert to 60 fps through the Merge button ----------
load("iphone", 4)
mw.FrameRateDialog.exec_choice = lambda self: "duplicate"
out3 = shots / "iphone_60fps.mov"
out3.unlink(missing_ok=True)
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: (str(out3), ""))
asked.clear()
win.start_merge()
pump(lambda: win.merge_thread is None, 300)
m = probe(out3)
assert abs(float(m.v.frame_rate) - 60) < 0.1 and asked[-1] == "Merge complete", asked
win.settings.remove("fps_choice")
out3.unlink()

# --- Front-camera folder: "Re-encode only this 1" ----------------------------------
load("selfie", 3)
out4 = shots / "selfie_fit.mov"
out4.unlink(missing_ok=True)
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: (str(out4.with_suffix("")), "QuickTime movie (*.mov)"))
asked.clear()
answers[:] = ["fit"]
win.start_merge()
pump(lambda: win.merge_thread is None, 300)
assert asked[0] == "1 clip doesn’t match the others", asked
assert len(probe(out4).audio) == 2 and asked[-1] == "Merge complete", asked
out4.unlink()

# =============================== EDITOR ==========================================
load("iphone", 4)
pump(lambda: all(c in win.strips for c in win.library), 30)
tl, pv, insp = win.timeline, win.preview, win.inspector
shot("10_editor")

# split clip 2 in the middle, select & speed up the first half, reverse the second
st = win.project.starts()
win._seek(st[1] + 1.0)
win.split_here()
assert len(win.project.segments) == 5, names()
first_half = win.project.segments[1]
win._select("segment", first_half.id)
next(b for b in insp.segment_page.speed_group.buttons() if b.property("speed") == 2.0).click()
assert first_half.edit.speed == 2.0
# time-lapse speeds: a chip, then a typed value; the note about the sound shows only then
page = insp.segment_page
assert not page.speed_note.isVisible()
total = win.project.duration
next(b for b in page.speed_group.buttons() if b.property("speed") == 100.0).click()
assert first_half.edit.speed == 100.0 and first_half.timelapse
assert page.speed_spin.value() == 100.0 and page.speed_note.isVisible()
assert win.project.duration < total, "the timeline gets shorter"
shot("10b_timelapse")
page.speed_spin.setValue(12.5)
assert first_half.edit.speed == 12.5
assert not any(b.isChecked() for b in page.speed_group.buttons()), "no chip matches 12.5x"
# the preview plays through a time-lapse (by jumping) without stalling
win._seek(win.project.starts()[1])
pv.play()
pump(lambda: pv.position() > win.project.starts()[2], 20)
pv.pause()
next(b for b in page.speed_group.buttons() if b.property("speed") == 2.0).click()
assert first_half.edit.speed == 2.0 and not page.speed_note.isVisible()
assert page.speed_spin.value() == 2.0
win._select("segment", win.project.segments[2].id)
insp.segment_page.reverse.setChecked(True)
assert win.project.segments[2].edit.reverse

# full screen: the preview moves to its own window with a position slider, and comes back
assert win.fs_window is None and not pv.scrub.isVisible()
win.toggle_fullscreen()
pump(lambda: win.fs_window is not None and win.fs_window.isFullScreen(), 5)
assert pv.window() is win.fs_window and pv.scrub.isVisible()
pv.seek_requested.emit(win.project.duration / 2)
assert abs(pv.position() - win.project.duration / 2) < 0.05
pump(lambda: abs(pv.scrub.value() - 5000) <= 50, 5)
shot("10c_fullscreen", win.fs_window)
pv.fullscreen_requested.emit()
assert win.fs_window is None and pv.window() is win and not pv.scrub.isVisible()

# info: the properties of the selected clip's file, with its use on the timeline
mw.InfoDialog.exec = lambda self: (self.show(), shot("10d_info", self), self.close())[-1]
fast = next(x for x in win.project.segments if x.edit.speed == 2.0)
win._select("segment", fast.id)
win.show_info()
info = dict(win.info_dialog.rows)
print("info:", {k: v for k, v in info.items() if k != "Folder"})
assert info["File"] == fast.clip.name and info["Kind"] == "Video"
assert "×" in info["Resolution"] and "fps" in info["Frame rate"] and "Size" in info and "Bit rate" in info
assert "On the timeline" in info and info["Speed"].startswith("2×")
assert "Resolution:" in win.info_dialog.text()
win.timeline.request_info.emit("segment", win.project.segments[1].id)
assert dict(win.info_dialog.rows)["File"] == win.project.segments[1].clip.name

# trim the start of clip 1 with I at 0.5 s, freeze frame at 1.5 s
win._seek(0.5)
win.set_in_here()
assert abs(win.project.segments[0].src_in - 0.5) < 0.05
win._seek(1.0)
win.freeze_here()
assert any(s.kind == "freeze" for s in win.project.segments)

# Ken Burns + look on the last clip
last = win.project.segments[-1]
win._select("segment", last.id)
insp.segment_page.tabs.setCurrentIndex(3)
insp.segment_page._kb_preset(*[__import__("lossless_studio.project", fromlist=["Transform"]).Transform(1.0),
                               __import__("lossless_studio.project", fromlist=["Transform"]).Transform(1.3)])
insp.segment_page._look_preset("warm")
assert last.edit.tf_end is not None and last.edit.look == "warm"

# pixelate: a chip, a typed number of pixels, then the same for every clip (one undo step)
insp.segment_page.tabs.setCurrentIndex(2)
page = insp.segment_page
next(b for b in page.pixel_group.buttons() if b.property("pixels") == 16).click()
assert last.edit.pixels == 16 and last.edit.has_visual and page.pixel_spin.value() == 16
assert page.pixel_info.text().startswith("16 pixels: "), page.pixel_info.text()
win._seek(win.project.starts()[-1] + 0.5)
assert isinstance(pv.decks[pv.cur].item.graphicsEffect(), mw_preview.PixelateEffect)
pump(lambda: pv.still.isVisible(), 60)                 # the exact picture, made by FFmpeg
shot("13b_pixelate")
page.pixel_spin.setValue(10)
assert last.edit.pixels == 10 and not any(b.isChecked() for b in page.pixel_group.buttons())
page.pixel_all.click()
assert all(x.edit.pixels == 10 for x in win.project.segments)
win.undo()
last = win.project.segments[-1]                         # undo puts a copy of the project back
assert [x.edit.pixels for x in win.project.segments].count(10) == 1 and last.edit.pixels == 10
next(b for b in page.pixel_group.buttons() if b.property("pixels") == 0).click()
assert last.edit.pixels == 0 and page.pixel_info.text() == ""
next(b for b in page.pixel_group.buttons() if b.property("pixels") == 1).click()
assert last.edit.pixels == 1 and page.pixel_info.text() == "1 pixel: 1 × 1", page.pixel_info.text()
next(b for b in page.pixel_group.buttons() if b.property("pixels") == 256).click()
assert last.edit.pixels == 256

# styles: a chip and its amount, then the same for every clip (one undo step)
fx_chip = lambda key: next(b for b in page.fx_group.buttons() if b.property("fx") == key)  # noqa: E731
assert [b.property("fx") for b in page.fx_group.buttons()] == ["none", "glitch", "vhs", "grain", "poster",
                                                               "sketch", "negative", "mirror"]
assert fx_chip("none").isChecked() and not page.fx_amount.isEnabled()
last.edit.pixels = 0
fx_chip("sketch").click()
assert last.edit.fx == "sketch" and last.edit.has_visual and page.fx_amount.isEnabled()
page.fx_amount.slider.setValue(80)
assert abs(last.edit.fx_amount - 0.8) < 1e-6
win._seek(win.project.starts()[-1] + 0.5)
live = pv.decks[pv.cur].item.graphicsEffect()          # the style is also drawn while playing
assert isinstance(live, mw_preview.PixelateEffect) and (live.fx, live.grid) == ("sketch", (0, 0))
assert abs(live.amount - 0.8) < 1e-6
pump(lambda: pv.still.isVisible(), 60)                 # the exact picture, made by FFmpeg
shot("13c_style")
fx_chip("mirror").click()
assert last.edit.fx == "mirror" and not page.fx_amount.isEnabled()
win._seek(win.project.starts()[-1] + 0.2)
pv.play()
live = pv.decks[pv.cur].item.graphicsEffect()
live.last_ms = 0.0
pump(lambda: pv.is_playing() and not pv.still.isVisible() and live.fx == "mirror" and live.last_ms > 0, 20)
shot("13d_style_playing")
assert live.last_ms < 100, f"a live style frame took {live.last_ms:.0f} ms"
pv.pause()

# the live styles themselves, on a picture with a gradient, colours and fine detail
from PySide6.QtGui import QColor as _C, QLinearGradient as _G, QPainter as _P, QPixmap as _PM   # noqa: E402
_src = _PM(640, 360)
_p = _P(_src)
_g = _G(0, 0, 640, 0)
_g.setColorAt(0, _C(200, 40, 40))
_g.setColorAt(0.5, _C(40, 180, 60))
_g.setColorAt(1, _C(30, 60, 220))
_p.fillRect(0, 0, 640, 360, _g)
_p.fillRect(100, 60, 120, 90, _C(250, 250, 250))
_p.fillRect(420, 200, 90, 120, _C(10, 10, 10))
_p.end()


def _px(pm, x, y):
    c = (pm if hasattr(pm, "pixelColor") else pm.toImage()).pixelColor(x, y)
    return c.red(), c.green(), c.blue()


def _differs(a, b):
    ia, ib = a.toImage(), b.toImage()
    return sum(abs(u - v) for x in range(8, 632, 16) for y in range(8, 352, 16)
               for u, v in zip(_px(ia, x, y), _px(ib, x, y))) / (39 * 22 * 3)


_live = {fx: mw_preview.live_style(_src, fx, 0.6, 1920, 1080, 640 / 1920)
         for fx in ("glitch", "vhs", "grain", "poster", "sketch", "negative", "mirror")}
for fx, pm in _live.items():
    assert pm.size() == _src.size(), fx
    assert _differs(pm, _src) > 1.0, f"{fx} looks like the original"
    pm.save(str(shots / f"13e_live_{fx}.png"))
assert all(abs(a + b - 255) <= 2 for a, b in zip(_px(_live["negative"], 50, 300), _px(_src, 50, 300)))
assert all(abs(a - b) <= 2 for x in (20, 160, 300) for a, b in
           zip(_px(_live["mirror"], x, 100), _px(_live["mirror"], 639 - x, 100)))        # two equal halves
assert _px(_live["mirror"], 160, 100) == _px(_src, 160, 100)                              # the left half stays
assert min(_px(_live["sketch"], 320, 20)) > 200 and max(_px(_live["sketch"], 100, 100)) < 120   # black lines on white
assert _px(_live["glitch"], 96, 100)[0] > _px(_src, 96, 100)[0] + 60                     # red moved to the left
assert _px(_live["glitch"], 222, 100)[2] > _px(_src, 222, 100)[2] + 100                   # blue moved to the right
_dark, _bright = _px(_live["vhs"], 300, 180), _px(_live["vhs"], 300, 181)                 # scan lines
assert abs(sum(_dark) - sum(_bright)) > 30, (_dark, _bright)
assert len({_px(_live["poster"], x, 300)[0] for x in range(0, 640, 4)}) <= 6              # few colour levels
assert _differs(mw_preview.live_style(_src, "grain", 0.6, 1920, 1080, 1 / 3), _live["grain"]) > 1.0   # it moves
assert mw_preview.live_style(_src, "none", 0.5, 1920, 1080, 1 / 3) is _src

# About: version, the author and where the app lives
about = mw.AboutDialog(win)
assert about.author.text() == "Made by Jemali Vashakmadze" and "github.com/purmarili/lossless-studio" in about.link.text()
assert win.about_btn.isVisible()
about.show()
shot("13f_about", about)
about.close()
page.fx_all.click()
assert all(x.edit.fx == "mirror" for x in win.project.segments)
win.undo()
last = win.project.segments[-1]
assert [x.edit.fx for x in win.project.segments].count("mirror") == 1 and last.edit.fx == "mirror"
fx_chip("none").click()
assert last.edit.fx == "none"
last.edit.pixels = 256

# transition between the first two clips
win._select("transition", win.project.segments[0].id)
next(b for b in insp.transition_page.group.buttons() if b.property("key") == "fade").click()
assert win.project.transition_after(0) > 0

# text with pop animation
win._seek(0.2)
win.add_text()
insp.text_page.edit.setPlainText("საქართველო · Тбилиси")
next(b for b in insp.text_page.style_group.buttons() if b.property("key") == "neon").click()
text = win.project.texts[0]
assert text.text.startswith("საქართველო") and text.style == "neon"

# photo from "Import" -> timeline (Ken Burns by default), and as picture-in-picture
photo = shots / "photo_test.jpg"
ff.run([ff.ffmpeg_path(), "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=900x1200", "-frames:v", "1",
        str(photo)])
music = shots / "music_test.m4a"
ff.run([ff.ffmpeg_path(), "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=330:duration=3",
        "-ac", "2", str(music)])
QFileDialog.getOpenFileNames = staticmethod(lambda *a, **k: ([str(photo), str(music)], ""))
win.add_media("library")
pump(lambda: not win._batches, 30)
assert any(c.is_image for c in win.clips.values()) and win.project.audios
win.list.setCurrentRow(win.list.count() - 1)
win._seek(win.project.duration)
win.add_selected_to_timeline()
assert win.project.segments[-1].kind == "image"
win._seek(1.0)
win.list.setCurrentRow(0)
win.add_selected_as_overlay()
assert win.project.overlays
pump(lambda: True, 1.0)
win._select("", "")
win._seek(1.5)
pump(lambda: True, 2.0)
shot("11_editor_layers")
win._select("text", text.id)
shot("12_editor_text")
win._select("segment", last.id)
insp.segment_page.tabs.setCurrentIndex(1)
shot("13_editor_look")
win._select("", "")
shot("14_editor_project")

# undo / redo
n_texts = len(win.project.texts)
win.delete_selected()            # nothing selected -> no-op
win._select("text", text.id)
win.delete_selected()
assert len(win.project.texts) == n_texts - 1
win.undo()
assert len(win.project.texts) == n_texts, "undo restores the text"
win.redo()
assert len(win.project.texts) == n_texts - 1
win.undo()

# play a little
pv.play()
pump(lambda: pv.position() > 1.2, 20)
pv.pause()
print("played to", round(pv.position(), 2))

# save + reopen the project
proj = shots / "smoke.lsproj"
proj.unlink(missing_ok=True)
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: (str(proj), ""))
win.project_path = None
assert win.save_project() and proj.exists()
dur_before, n_before = win.project.duration, len(win.project.segments)
win.dirty = False
win.load_project(proj)
assert abs(win.project.duration - dur_before) < 1e-6 and len(win.project.segments) == n_before
assert win.project.texts and win.project.texts[0].style == "neon"

# export
out5 = shots / "edited.mov"
out5.unlink(missing_ok=True)
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: (str(out5), ""))
asked.clear()
win.start_merge()
pump(lambda: win.merge_thread is None, 900)
assert asked[0] == "Export edited video" and asked[-1] == "Export complete", asked
assert "Size of the video: about " in said["Export edited video"], said["Export edited video"]
assert "Free space on " in said["Export edited video"]
print("  " + said["Export edited video"].splitlines()[-2])
ex = exports[-1]
print("  quality:", {k: v.splitlines()[0] for k, v in ex.items() if k != "note"}, "|", ex["note"])
assert ex["high"] != ex["small"] != ex["custom"], ex
assert win.settings.value("export_quality") == "custom" and float(win.settings.value("export_mbps")) == 2.0
m = probe(out5)
print(f"edited export: {m.duration:.2f}s (project {win.project.duration:.2f}s) {m.v.codec} "
      f"{m.v.width}x{m.v.height} rot={m.v.rotation} audio={[a.codec for a in m.audio]}")
assert abs(m.duration - win.project.duration) < 0.2

# the same edit as an animated GIF
gif_out = shots / "edited.gif"
gif_out.unlink(missing_ok=True)
QFileDialog.getSaveFileName = staticmethod(lambda *a, **k: (str(gif_out.with_suffix("")), ""))   # no extension typed
asked.clear()
gif_mode["on"] = True
win.start_merge()
pump(lambda: win.merge_thread is None, 900)
gif_mode["on"] = False
assert asked[0] == "Export edited video" and asked[-1] == "Export complete", asked
assert "Animated GIF" in said["Export complete"] and "plays once" in said["Export complete"], said["Export complete"]
data = gif_out.read_bytes()
assert data[:6] == b"GIF89a" and data[-1] == 0x3B and b"NETSCAPE2.0" not in data
g = probe(gif_out)
print(f"gif export: {g.duration:.2f}s {g.v.width}x{g.v.height} {len(data) / 1e6:.1f} MB | "
      f"{gif_seen['width']} | {gif_seen['note']} | {gif_seen['size'].splitlines()[1]}")
assert abs(g.duration - win.project.duration) < 0.3, (g.duration, win.project.duration)
assert not [p for p in shots.iterdir() if p.name.startswith(".")], "temp files left"
assert (win.settings.value("export_format"), int(win.settings.value("gif_fps"))) == ("gif", 10)
assert win.settings.value("export_quality") == "custom"      # the video choices are kept
win.settings.setValue("export_format", "video")
win.preview.shutdown()                       # release the preview's open files
pump(lambda: True, 0.5)

# ========================== ADDING CLIPS ONE BY ONE ===============================
win.preview.set_project(win.project)
win.dirty = False
win.start_empty(add=False)
assert win.stack.currentIndex() == 2 and not win.project.segments
shot("20_empty_timeline")
iph = sorted((samples / "iphone").glob("*.MOV"))           # IMG_0101..0104, recorded in that order
# pick two in reverse order: with "recording order" on they are sorted by date
QFileDialog.getOpenFileNames = staticmethod(lambda *a, **k: ([str(iph[2]), str(iph[0])], ""))
win.add_media("end")
pump(lambda: not win._batches and len(win.project.segments) == 2, 30)
assert names() == ["IMG_0101.MOV", "IMG_0103.MOV"], names()
# one more at the end via Ctrl+I path
QFileDialog.getOpenFileNames = staticmethod(lambda *a, **k: ([str(iph[3])], ""))
win.add_media("end")
pump(lambda: len(win.project.segments) == 3, 30)
assert names()[-1] == "IMG_0104.MOV"
# drop a file from Explorer between the first two clips
win._on_media_dropped([str(iph[1])], "paths", ("index", 1))
pump(lambda: len(win.project.segments) == 4, 30)
assert names() == ["IMG_0101.MOV", "IMG_0102.MOV", "IMG_0103.MOV", "IMG_0104.MOV"], names()
# drag a tile from the media panel onto the overlay track at 2 s
win._on_media_dropped([win.clips[str(iph[0])].id], "ids", ("overlay", 2.0))
assert win.project.overlays and abs(win.project.overlays[-1].start - 2.0) < 1e-6
# insert at the playhead (in the first half of clip 3 -> before it)
win._seek(win.project.starts()[2] + 0.3)
win.list.clearSelection()
win._select_in_bin([str(iph[3])])
win.add_selected_to_timeline("playhead")
assert names()[2] == "IMG_0104.MOV", names()
pump(lambda: all(c in win.strips for c in win.library if not win.clips[c].is_image), 30)
shot("21_added_one_by_one")
# an animated GIF dropped on the media panel becomes a video clip
gif = shots / "anim.gif"
subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                "-i", "testsrc2=size=320x240:rate=10:duration=2", str(gif)], check=True)
win.add_paths([gif], ("library",))
pump(lambda: not win._batches, 60)
g = next(c for c in win.clips.values() if c.source == gif)
assert not g.is_image and not g.error and g.name == "anim.gif" and abs(g.duration - 2) < 0.1, g
assert g.id in win.library
# remove from the media panel (used -> only from panel)
answers[:] = ["keep"]
win.list.clearSelection()
win._select_in_bin([str(iph[3])])
win.remove_from_library()
assert str(iph[3]) not in win.library and "IMG_0104.MOV" in names()
# delete every clip -> empty timeline is fine, undo brings them back
while win.project.segments:
    win._select("segment", win.project.segments[0].id)
    win.delete_selected()
assert not win.project.segments and win.project.duration == 0
win.undo()
assert len(win.project.segments) == 1
win.dirty = False

# --- 360° video: dropped on the timeline -> choose a view -> converted & inserted ------
fmt_root = samples.parent / "formats"
insv = fmt_root / "insta360" / "VID_20251003_130500_00_002.insv"
if insv.exists():
    from lossless_studio.ui import reframe_dialog
    from lossless_studio import reframe as rf
    reframe_dialog.ReframeDialog.result_view = lambda self: (rf.View360(yaw=45), False)
    n0 = len(win.project.segments)
    win._on_media_dropped([str(insv)], "paths", ("index", 0))
    pump(lambda: len(win.project.segments) == n0 + 1, 120)
    first = win.project.segments[0].clip
    assert "_view" in first.name and first.name.endswith(".mp4") and not first.is_360, first.name
    print("360 converted:", first.name, first.v.width, "x", first.v.height)
    shot("22_360_converted")
    win.dirty = False
    win.preview.shutdown()
    pump(lambda: True, 0.5)
    try:
        first.path.unlink(missing_ok=True)
    except PermissionError:
        pass

# --- a few clips shown the other way round than the rest: one note, rotate them all at once ---
win.preview.set_project(win.project)
win.dirty = False
win.start_empty(add=False)
assert not win.orient_bar.isVisible()
odd = []
for i, size in enumerate(("640x360", "640x360", "360x640", "640x360")):
    f = shots / f"orient_{i}.mp4"
    subprocess.run([ff.ffmpeg_path(), "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                    "-i", f"testsrc2=size={size}:rate=30:duration=1", "-c:v", "libx264", "-preset", "veryfast",
                    "-pix_fmt", "yuv420p", str(f)], check=True)
    odd.append(f)
win.add_paths(odd, ("end",), sort=False)
pump(lambda: not win._batches and len(win.project.segments) == 4, 60)
assert win.orient_bar.isVisible(), "the note about the portrait clip"
print("  " + win.orient_label.text())
assert "1 of 4 clips is portrait while the rest are landscape: orient_2.mp4" in win.orient_label.text()
shot("23_rotation_note")
tall = win.project.segments[2]
win.orient_show_next()
assert win.sel == ("segment", tall.id)
win.orient_rotate(90)
assert tall.edit.rotate == 90 and [x.edit.rotate for x in win.project.segments].count(0) == 3
win.undo()
assert win.project.segments[2].edit.rotate == 0
win.orient_rotate(-90)
assert win.project.segments[2].edit.rotate == 270
win.orient_dismiss()
assert not win.orient_bar.isVisible()
win._check_orientation()                      # already turned upright: nothing more to say
assert not win.orient_bar.isVisible()

# ----------------------------------------------------------- AI upscale
from lossless_studio import upscale  # noqa: E402

seg = win.project.segments[0]
dlg = mw_dialogs.UpscaleDialog(win, seg.clip, seg.src_in, seg.src_out)
dlg.show()
w0, h0 = seg.clip.v.display_size
labels = [b.text() for b in dlg.factors.buttons()]
assert f"{w0 * 2} × {h0 * 2}" in labels[0] and f"{w0 * 4} × {h0 * 4}" in labels[1], labels
assert dlg.factor() == 2 and dlg.model() == "fast" and dlg.go.isEnabled()
assert dlg.output().name == "orient_0_upscaled_2x.mp4" and str(dlg.output()) in dlg.out_label.text()
fast = dlg.estimate()
dlg.models.buttons()[1].click()
dlg.factors.buttons()[1].click()
assert dlg.model() == "detailed" and dlg.factor() == 4 and dlg.estimate() > fast * 5
assert dlg.output().name == "orient_0_upscaled_4x.mp4" and "roughly" in dlg.time.text()
shot("24_ai_upscale", dlg)
dlg.close()
assert win.upscale_btn.isVisible()
up_out = shots / "orient_0_upscaled_2x.mp4"
up_out.unlink(missing_ok=True)
if upscale.available():
    mw.ask_upscale = lambda parent, clip, a, b: (2, "fast", up_out)
    before, n_lib = seg.clip.path, len(win.library)
    win.upscale_selected(seg.id)
    assert win.merge_thread is not None, "the upscale runs in the background"
    pump(lambda: win.merge_thread is None and win.project.segments[0].clip.path == up_out, 180)
    seg = win.project.segments[0]
    assert seg.clip.v.display_size == (w0 * 2, h0 * 2), seg.clip.v.display_size
    assert abs(seg.length - 1.0) < 0.15 and not seg.trimmed and len(win.library) == n_lib + 1
    assert before.exists() and "Upscaled 2×" in win.preview.message.text()
    print(f"  upscaled {before.name} to {seg.clip.v.width}x{seg.clip.v.height} on {upscale.last_device}")
    win.undo()                                # one step back: the original clip again
    assert win.project.segments[0].clip.path == before
    odd.append(up_out)
else:
    print("  (no upscaler here: only the dialog was checked)")
win.dirty = False
win.preview.shutdown()
pump(lambda: True, 0.5)
for k, v in kept.items():
    win.settings.remove(k) if v is None else win.settings.setValue(k, v)

for f in (out5, gif_out, photo, music, proj, *odd):
    try:
        f.unlink(missing_ok=True)
    except PermissionError:
        pass
win.dirty = False
print("UI SMOKE TEST PASSED")
QTimer.singleShot(0, app.quit)
win.close()

