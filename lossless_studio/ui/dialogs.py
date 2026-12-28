"""Small styled dialogs."""

from __future__ import annotations

from PySide6.QtCore import Qt
from pathlib import Path

from PySide6.QtWidgets import (QApplication, QButtonGroup, QComboBox, QDialog, QDoubleSpinBox, QFileDialog, QFrame,
                               QGridLayout, QHBoxLayout, QLabel, QPushButton, QRadioButton, QScrollArea,
                               QVBoxLayout, QWidget)

from .. import APP_NAME, APP_VERSION, compat
from ..project import QUALITIES
from . import theme


class ChoiceDialog(QDialog):
    """Title, explanation, optional list of issues and a row of choice buttons.

    ``buttons`` is a list of (key, label, style) with style in
    {"primary", "danger", "normal"}. ``exec_choice()`` returns the chosen key
    or None when the dialog was closed.
    """

    def __init__(self, parent, title: str, text: str, buttons: list[tuple[str, str, str]],
                 issues: list[compat.Issue] | None = None, footer: str | None = None):
        super().__init__(parent)
        self.setWindowTitle(title)
        self.setMinimumWidth(560)
        self.choice = None
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        t = QLabel(title)
        t.setObjectName("dialogTitle")
        t.setWordWrap(True)
        lay.addWidget(t)
        body = QLabel(text)
        body.setWordWrap(True)
        body.setObjectName("muted")
        body.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        lay.addWidget(body)

        if issues:
            box = QWidget()
            bl = QVBoxLayout(box)
            bl.setContentsMargins(0, 0, 0, 0)
            bl.setSpacing(8)
            for issue in issues:
                bl.addWidget(self._issue_card(issue))
            bl.addStretch(1)
            scroll = QScrollArea()
            scroll.setWidgetResizable(True)
            scroll.setWidget(box)
            scroll.setMinimumHeight(min(360, 120 * len(issues)))
            lay.addWidget(scroll, 1)

        if footer:
            f = QLabel(footer)
            f.setWordWrap(True)
            f.setObjectName("muted")
            lay.addWidget(f)

        row = QHBoxLayout()
        row.addStretch(1)
        for key, label, style in buttons:
            b = QPushButton(label)
            if style in ("primary", "danger"):
                b.setObjectName(style)
            b.clicked.connect(lambda _=False, k=key: self._choose(k))
            row.addWidget(b)
            if style == "primary":
                b.setDefault(True)
        lay.addSpacing(4)
        lay.addLayout(row)

    @staticmethod
    def _issue_card(issue: compat.Issue) -> QWidget:
        frame = QFrame()
        frame.setObjectName("panel")
        fl = QVBoxLayout(frame)
        fl.setContentsMargins(14, 10, 14, 12)
        fl.setSpacing(4)
        color = theme.ERROR if issue.severity == compat.BLOCKER else theme.WARN
        mark = "✕" if issue.severity == compat.BLOCKER else "!"
        head = QLabel(f"<span style='color:{color}'>{mark}</span>&nbsp;&nbsp;{issue.title}")
        head.setObjectName("issueTitle")
        fl.addWidget(head)
        detail = QLabel(issue.detail)
        detail.setObjectName("issueText")
        detail.setWordWrap(True)
        detail.setTextFormat(Qt.TextFormat.PlainText)
        detail.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        fl.addWidget(detail)
        return frame

    def _choose(self, key):
        self.choice = key
        self.accept()

    def exec_choice(self):
        self.exec()
        return self.choice


class FrameRateDialog(QDialog):
    """Clips have different frame rates: keep them (lossless) or convert the slow ones."""

    KEEP = "keep"

    def __init__(self, parent, clips, plan, other_issues, default: str, can_convert: bool):
        super().__init__(parent)
        from ..media import fmt_duration, fmt_fps
        self.setWindowTitle("Different frame rates")
        self.setMinimumWidth(600)
        self.choice = None
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        t = QLabel("Your clips have different frame rates")
        t.setObjectName("dialogTitle")
        lay.addWidget(t)
        groups = compat.frame_rate_groups(clips)
        summary = "   ·   ".join(f"{fmt_fps(r)}: {len(m)} clip{'s' if len(m) != 1 else ''}"
                                for r, m in sorted(groups.items(), reverse=True))
        s = QLabel(summary)
        s.setObjectName("issueTitle")
        lay.addWidget(s)
        why = QLabel(
            "Why? iPhones (and many Android phones) lower the frame rate automatically in dim "
            "light when “Auto FPS” is on (Settings › Camera › Record Video). Fewer frames per "
            "second let each frame collect more light, so the video is brighter and less "
            "noisy. Turn Auto FPS off if you always want the full 60 fps.")
        why.setWordWrap(True)
        why.setObjectName("muted")
        lay.addWidget(why)

        conv_dur = sum(c.duration for c in plan.convert)
        n = len(plan.convert)
        target = fmt_fps(plan.fps)
        options = [
            (self.KEEP, "Keep original frame rates — lossless (recommended)",
             "Every clip is copied untouched. Slower clips simply play at their own rate; "
             "modern players and phones handle this without any problem."),
            (DUPLICATE_KEY, f"Convert to {target} — repeat frames",
             f"Only {n} clip{'s' if n != 1 else ''} ({fmt_duration(conv_dur)}) "
             f"{'are' if n != 1 else 'is'} re-encoded, at very high quality, matching your {target} clips "
             "(same codec, bit depth and HDR). Frames are shown twice/three times, so motion "
             "looks exactly like the original. Your other clips stay bit-exact."),
            (BLEND_KEY, f"Convert to {target} — blend frames",
             "Same as above, but the in-between frames are blended from their neighbours. "
             "Motion looks smoother; fast movement can show slight ghosting."),
        ]
        self.buttons = {}
        group = QButtonGroup(self)
        for key, label, desc in options:
            card = QFrame()
            card.setObjectName("panel")
            cl = QVBoxLayout(card)
            cl.setContentsMargins(14, 10, 14, 12)
            cl.setSpacing(4)
            rb = QRadioButton(label)
            rb.setObjectName("issueTitle")
            d = QLabel(desc)
            d.setWordWrap(True)
            d.setObjectName("issueText")
            d.setContentsMargins(26, 0, 0, 0)
            cl.addWidget(rb)
            cl.addWidget(d)
            enabled = key == self.KEEP or can_convert
            rb.setEnabled(enabled)
            d.setEnabled(enabled)
            group.addButton(rb)
            self.buttons[key] = rb
            lay.addWidget(card)
        (self.buttons.get(default) if self.buttons[default].isEnabled() else self.buttons[self.KEEP]).setChecked(True)

        notes = []
        if not can_convert:
            notes.append("Conversion is available for H.264 and HEVC footage only.")
        else:
            notes.append("Converting is not lossless for the converted clips and is slow for 4K "
                         "(usually slower than real time on the CPU). Audio is never re-encoded.")
        if other_issues:
            notes.append("Also note: " + "; ".join(i.title.lower() for i in other_issues) + ".")
        foot = QLabel("\n".join(notes))
        foot.setWordWrap(True)
        foot.setObjectName("muted")
        lay.addWidget(foot)

        row = QHBoxLayout()
        row.addStretch(1)
        cancel = QPushButton("Cancel")
        cancel.clicked.connect(self.reject)
        go = QPushButton("Continue")
        go.setObjectName("primary")
        go.setDefault(True)
        go.clicked.connect(self._accept)
        row.addWidget(cancel)
        row.addWidget(go)
        lay.addLayout(row)

    def _accept(self):
        self.choice = next(k for k, b in self.buttons.items() if b.isChecked())
        self.accept()

    def exec_choice(self):
        self.exec()
        return self.choice


class InfoDialog(QDialog):
    """Properties of one file: a title and rows of label and value. The values can be
    selected, and "Copy" puts everything on the clipboard."""

    def __init__(self, parent, title: str, rows: list[tuple[str, str]]):
        super().__init__(parent)
        self.setWindowTitle("Info")
        self.setMinimumWidth(520)
        self.rows = list(rows)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)
        t = QLabel(title)
        t.setObjectName("dialogTitle")
        t.setWordWrap(True)
        t.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(t)

        frame = QFrame()
        frame.setObjectName("panel")
        grid = QGridLayout(frame)
        grid.setContentsMargins(14, 12, 14, 12)
        grid.setHorizontalSpacing(18)
        grid.setVerticalSpacing(7)
        grid.setColumnStretch(1, 1)
        for i, (label, value) in enumerate(self.rows):
            k = QLabel(label)
            k.setObjectName("muted")
            k.setAlignment(Qt.AlignmentFlag.AlignTop | Qt.AlignmentFlag.AlignLeft)
            v = QLabel(value)
            v.setTextFormat(Qt.TextFormat.PlainText)
            v.setWordWrap(True)
            v.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
            grid.addWidget(k, i, 0)
            grid.addWidget(v, i, 1)
        lay.addWidget(frame)

        row = QHBoxLayout()
        self.copy_btn = QPushButton("Copy")
        self.copy_btn.clicked.connect(self._copy)
        row.addWidget(self.copy_btn)
        row.addStretch(1)
        ok = QPushButton("Close")
        ok.setObjectName("primary")
        ok.setDefault(True)
        ok.clicked.connect(self.accept)
        row.addWidget(ok)
        lay.addSpacing(4)
        lay.addLayout(row)

    def text(self) -> str:
        return "\n".join(f"{k}: {v}" for k, v in self.rows)

    def _copy(self):
        QApplication.clipboard().setText(self.text())
        self.copy_btn.setText("Copied")


AUTHOR = "Jemali Vashakmadze"
HOMEPAGE = "https://github.com/purmarili/lossless-studio"


class AboutDialog(QDialog):
    """The app's name and version, who made it and where it lives."""

    def __init__(self, parent):
        super().__init__(parent)
        self.setWindowTitle(f"About {APP_NAME}")
        self.setMinimumWidth(460)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(10)
        t = QLabel(APP_NAME)
        t.setObjectName("dialogTitle")
        lay.addWidget(t)
        self.version = QLabel(f"Version {APP_VERSION}")
        self.version.setObjectName("muted")
        lay.addWidget(self.version)
        self.author = QLabel(f"Made by {AUTHOR}")
        self.author.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        lay.addWidget(self.author)
        self.link = QLabel(f'<a href="{HOMEPAGE}" style="color:#7aa7ff">{HOMEPAGE.removeprefix("https://")}</a>')
        self.link.setTextFormat(Qt.TextFormat.RichText)
        self.link.setOpenExternalLinks(True)
        self.link.setToolTip("Source code, new versions and the place to report a problem")
        lay.addWidget(self.link)
        note = QLabel("Free and open source (MIT License). The download also contains FFmpeg, whisper.cpp, "
                      "Real-ESRGAN and Qt: see THIRD_PARTY_NOTICES.md next to the app.")
        note.setObjectName("muted")
        note.setWordWrap(True)
        lay.addWidget(note)
        row = QHBoxLayout()
        row.addStretch(1)
        ok = QPushButton("Close")
        ok.setObjectName("primary")
        ok.setDefault(True)
        ok.clicked.connect(self.accept)
        row.addWidget(ok)
        lay.addSpacing(4)
        lay.addLayout(row)


def fmt_mbps(v: float) -> str:
    """12.34 -> "12", 3.14 -> "3.1": megabits per second as people say them."""
    return f"{v:.0f}" if v >= 9.95 else f"{v:.1f}"


class ExportDialog(QDialog):
    """What the export will do, with the Quality choice and the size that follows from it.

    *size_text(quality, mbps)* returns the lines about the size of the video and the free
    space. *limit* is the recommended upper limit and *source* the bit rate of the originals,
    both in megabits per second (0 = unknown). *applies* is False when the picture is only
    copied, *partly* when just some parts are re-encoded."""

    HINTS = {
        "small": "About half the data of High. Good for sharing; fine detail and fast motion get a little softer.",
        "balanced": "About 70 % of the data of High. Hard to tell apart when watching normally.",
        "high": "Tuned for this export format: it looks like the original.",
    }

    GIF_TEXT = ("The edit is turned into an animated GIF: cuts, speed, colour, text, effects and "
                "transitions exactly as in the video, without sound.\n\n"
                "A GIF has at most 256 colours. They are chosen from your video, and colours in "
                "between are mixed with a fine pattern. Only what changes between frames is stored.")

    def __init__(self, parent, text: str, quality: str, mbps: float, limit: float, source: float,
                 what: str, applies: bool, partly: bool, size_text, gif: dict | None = None):
        """*gif*: offers "Animated GIF" as a format. Keys: canvas (w, h), duration (seconds),
        width, fps, loop and format ("video" | "gif") as chosen last time, and space, a
        function that turns a size in bytes into the lines about size and free space."""
        super().__init__(parent)
        self.gif = gif
        self._shown_gif = False
        self.setWindowTitle("Export edited video")
        self.setMinimumWidth(580)
        self.limit, self.source, self.what = limit, source, what
        self.applies, self.partly, self.size_text = applies, partly, size_text
        self.choice = None
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)
        t = QLabel("Export edited video")
        t.setObjectName("dialogTitle")
        lay.addWidget(t)
        self.text = text
        self.format = QComboBox()
        self.format.addItem("Video", "video")
        if gif:
            self.format.addItem("Animated GIF", "gif")
            row = QHBoxLayout()
            head = QLabel("Format")
            head.setObjectName("issueTitle")
            row.addWidget(head)
            row.addWidget(self.format)
            row.addStretch(1)
            lay.addLayout(row)
            self.format.setCurrentIndex(max(0, self.format.findData(gif.get("format", "video"))))
        body = self.body = QLabel(text)
        body.setWordWrap(True)
        body.setObjectName("muted")
        body.setTextFormat(Qt.TextFormat.PlainText)
        body.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        lay.addWidget(body)

        self.gif_frame = QFrame()
        self.gif_frame.setObjectName("panel")
        gl = QVBoxLayout(self.gif_frame)
        gl.setContentsMargins(14, 10, 14, 12)
        gl.setSpacing(8)
        row = QHBoxLayout()
        self.gif_width, self.gif_fps, self.gif_loop = QComboBox(), QComboBox(), QComboBox()
        if gif:
            from .. import render
            cw, ch = gif["canvas"]
            choices = render.gif_width_choices(cw)
            for w in choices:
                gw, gh = render.gif_size(w, cw, ch)
                self.gif_width.addItem(f"{gw} × {gh}", w)
            nearest = min(choices, key=lambda w: abs(w - int(gif.get("width", 480))))
            self.gif_width.setCurrentIndex(self.gif_width.findData(nearest))
            for r in render.GIF_RATES:
                self.gif_fps.addItem(f"{r} frames per second", r)
            self.gif_fps.setCurrentIndex(max(0, self.gif_fps.findData(int(gif.get("fps", 15)))))
            self.gif_loop.addItem("Repeats forever", True)
            self.gif_loop.addItem("Plays once", False)
            self.gif_loop.setCurrentIndex(0 if gif.get("loop", True) else 1)
        for label, box in (("Size", self.gif_width), ("", self.gif_fps), ("", self.gif_loop)):
            if label:
                head = QLabel(label)
                head.setObjectName("issueTitle")
                row.addWidget(head)
            row.addWidget(box)
            box.currentIndexChanged.connect(self._show)
        row.addStretch(1)
        gl.addLayout(row)
        self.gif_note = QLabel("")
        self.gif_note.setWordWrap(True)
        self.gif_note.setObjectName("issueText")
        self.gif_note.setTextFormat(Qt.TextFormat.PlainText)
        gl.addWidget(self.gif_note)
        lay.addWidget(self.gif_frame)

        frame = self.quality_frame = QFrame()
        frame.setObjectName("panel")
        fl = QVBoxLayout(frame)
        fl.setContentsMargins(14, 10, 14, 12)
        fl.setSpacing(6)
        row = QHBoxLayout()
        head = QLabel("Quality")
        head.setObjectName("issueTitle")
        row.addWidget(head)
        self.quality = QComboBox()
        for key, (label, _) in QUALITIES.items():
            self.quality.addItem(label, key)
        self.quality.setCurrentIndex(max(0, self.quality.findData(quality if applies else "high")))
        row.addWidget(self.quality)
        self.mbps = QDoubleSpinBox()
        self.mbps.setRange(0.2, 400.0)
        self.mbps.setDecimals(1)
        self.mbps.setSingleStep(1.0)
        self.mbps.setSuffix(" Mbps")
        self.mbps.setToolTip("Megabits per second of the picture")
        self.mbps.setValue(mbps if mbps > 0 else max(0.2, limit))
        row.addWidget(self.mbps)
        row.addStretch(1)
        fl.addLayout(row)
        self.note = QLabel("")
        self.note.setWordWrap(True)
        self.note.setObjectName("issueText")
        self.note.setTextFormat(Qt.TextFormat.PlainText)
        self.note.setAlignment(Qt.AlignmentFlag.AlignTop | Qt.AlignmentFlag.AlignLeft)
        # room for the longest note, so the dialog doesn't jump while choosing
        self.note.setMinimumHeight(self.note.fontMetrics().lineSpacing() * 5 + 4)
        fl.addWidget(self.note)
        lay.addWidget(frame)
        self.quality.setEnabled(applies)

        self.size = QLabel("")
        self.size.setWordWrap(True)
        self.size.setObjectName("muted")
        self.size.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(self.size)

        row = QHBoxLayout()
        row.addStretch(1)
        cancel = QPushButton("Cancel")
        cancel.clicked.connect(self.reject)
        go = self.go = QPushButton("Choose file and export…")
        go.setObjectName("primary")
        go.setDefault(True)
        go.clicked.connect(self._accept)
        row.addWidget(cancel)
        row.addWidget(go)
        lay.addSpacing(4)
        lay.addLayout(row)
        self.quality.currentIndexChanged.connect(self._show)
        self.mbps.valueChanged.connect(self._show)
        self.format.currentIndexChanged.connect(self._show)
        self._show()

    def is_gif(self) -> bool:
        return bool(self.gif) and self.format.currentData() == "gif"

    def gif_choice(self) -> dict:
        """{"gif": True, width, fps, loop} as chosen in the GIF panel."""
        return {"gif": True, "width": int(self.gif_width.currentData()), "fps": int(self.gif_fps.currentData()),
                "loop": bool(self.gif_loop.currentData())}

    def gif_frames(self) -> int:
        from .. import render
        return render.gif_frame_count(self.gif["duration"], self.gif_choice()["fps"])

    def gif_bytes(self) -> int:
        from .. import render
        c = self.gif_choice()
        w, h = render.gif_size(c["width"], *self.gif["canvas"])
        return render.estimate_gif_bytes(w, h, self.gif_frames())

    def gif_note_text(self) -> str:
        from .. import render
        frames, size = self.gif_frames(), self.gif_bytes()
        if frames > render.GIF_MAX_FRAMES:
            return (f"⚠ Too long for a GIF: {frames:,} frames, and {render.GIF_MAX_FRAMES:,} is the most. "
                    "Shorten the video, choose fewer frames per second, or export a video.")
        text = f"{frames:,} frames."
        if frames > 450 or size > 40_000_000:
            text += (" ⚠ GIFs get big quickly. For a video this long, a smaller size, fewer frames per "
                     "second or a normal video is the better choice.")
        return text

    def gif_size_text(self) -> str:
        size = self.gif_bytes()
        space = self.gif.get("space")
        text = space(size) if space else ""
        return ("The size of a GIF can only be guessed: a calm picture gives a much smaller file, "
                "a busy one a bigger one.\n" + text.replace("Size of the video: about", "Size of the GIF: roughly"))

    def result_choice(self) -> tuple[str, float]:
        key = self.quality.currentData() if self.applies else "high"
        return key, float(self.mbps.value())

    def note_text(self) -> str:
        key, mbps = self.result_choice()
        if not self.applies:
            return ("Nothing is re-encoded in this export: the picture is copied exactly as it is, "
                    "so there is no quality to choose.")
        if key != "custom":
            text = self.HINTS[key]
        else:
            text = (f"Recommended upper limit: about {fmt_mbps(self.limit)} Mbps for {self.what}. "
                    "More than that makes the file bigger without a visible gain.")
            if self.source > 0 and (mbps > self.source or self.source < self.limit):
                text += (f" Your originals have about {fmt_mbps(self.source)} Mbps: going above that "
                         "cannot add quality.")
        if self.partly:
            text += " This applies to the parts that are re-encoded; copied parts keep their original quality."
        return text

    def _show(self, *_):
        gif = self.is_gif()
        self.gif_frame.setVisible(gif)
        self.quality_frame.setVisible(not gif)
        self.body.setText(self.GIF_TEXT if gif else self.text)
        if gif:
            from .. import render
            self.gif_note.setText(self.gif_note_text())
            self.size.setText(self.gif_size_text())
            self.go.setEnabled(self.gif_frames() <= render.GIF_MAX_FRAMES)
        else:
            self.go.setEnabled(True)
            key, mbps = self.result_choice()
            self.mbps.setVisible(self.applies and key == "custom")
            self.note.setText(self.note_text())
            self.size.setText(self.size_text(key, mbps))
        if self.gif and gif != self._shown_gif:       # the other panel: the dialog takes its size again
            self._shown_gif = gif
            self.layout().activate()
            self.adjustSize()

    def _accept(self):
        self.choice = self.gif_choice() if self.is_gif() else self.result_choice()
        self.accept()

    def exec_choice(self):
        self.exec()
        return self.choice


def ask_export(parent, *args, **kw):
    """(quality, megabits per second) as chosen in the export dialog, a dict {"gif": True,
    width, fps, loop} when an animated GIF was chosen, or None when cancelled."""
    return ExportDialog(parent, *args, **kw).exec_choice()


class UpscaleDialog(QDialog):
    """AI upscaling of one clip: how much, which model, where the new file goes.

    *start*..*end* is the part of the file the clip uses (seconds). ``exec_choice()`` returns
    (factor, model key, output path) or None."""

    # megapixels of source picture a current high-end card handles per second (measured on an
    # RTX 5070 Ti with the bundled build); only used for the rough time before the start
    SPEED = {("fast", 2): 6.4, ("fast", 4): 2.0, ("detailed", 2): 0.62, ("detailed", 4): 0.62}

    def __init__(self, parent, clip, start: float, end: float):
        from .. import upscale
        from ..media import fmt_duration
        super().__init__(parent)
        self.upscale, self.fmt_duration = upscale, fmt_duration
        self.clip, self.start, self.end = clip, start, end
        self.choice = None
        self.custom_out: Path | None = None
        self.setWindowTitle("AI upscale")
        self.setMinimumWidth(600)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)
        t = QLabel("AI upscale")
        t.setObjectName("dialogTitle")
        lay.addWidget(t)
        w, h = clip.v.display_size
        whole = abs((end - start) - clip.duration) < 0.05
        body = QLabel(f"{clip.name}   ·   {w} × {h}   ·   {fmt_duration(end - start)}"
                      + ("" if whole else " (only the part of the file this clip uses)")
                      + "\nA new, larger video file is made and the clip on the timeline then uses it. "
                        "The original file is not changed.")
        body.setWordWrap(True)
        body.setObjectName("muted")
        body.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(body)

        frame = QFrame()
        frame.setObjectName("panel")
        fl = QVBoxLayout(frame)
        fl.setContentsMargins(14, 10, 14, 12)
        fl.setSpacing(6)
        head = QLabel("Size")
        head.setObjectName("issueTitle")
        fl.addWidget(head)
        self.factors = QButtonGroup(self)
        for f in upscale.FACTORS:
            ow, oh = upscale.output_size(w, h, f)
            why = upscale.refusal(clip, f)
            b = QRadioButton(f"{f}×   →   {ow} × {oh}" + ("   (larger than 8K: not possible)" if why else ""))
            b.setProperty("factor", f)
            b.setEnabled(why is None)
            self.factors.addButton(b)
            fl.addWidget(b)
        head = QLabel("Method")
        head.setObjectName("issueTitle")
        fl.addSpacing(6)
        fl.addWidget(head)
        self.models = QButtonGroup(self)
        for m in upscale.MODELS.values():
            b = QRadioButton(f"{m.label}: {m.hint}")
            b.setProperty("model", m.key)
            self.models.addButton(b)
            fl.addWidget(b)
        lay.addWidget(frame)
        ok = [b for b in self.factors.buttons() if b.isEnabled()]
        if ok:
            ok[0].setChecked(True)
        self.models.buttons()[0].setChecked(True)

        self.time = QLabel("")
        self.time.setWordWrap(True)
        self.time.setObjectName("muted")
        self.time.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(self.time)
        hdr = clip.v.color_transfer in upscale.HDR_TRANSFERS
        note = QLabel(upscale.NOTE + ("\n\nThis clip is HDR. The upscaled copy has normal (SDR) colours."
                                      if hdr else ""))
        note.setWordWrap(True)
        note.setObjectName("muted")
        note.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(note)

        row = QHBoxLayout()
        self.out_label = QLabel("")
        self.out_label.setObjectName("muted")
        self.out_label.setTextFormat(Qt.TextFormat.PlainText)
        self.out_label.setWordWrap(True)
        row.addWidget(self.out_label, 1)
        change = QPushButton("Save as…")
        change.clicked.connect(self._choose_out)
        row.addWidget(change)
        lay.addLayout(row)

        row = QHBoxLayout()
        row.addStretch(1)
        cancel = QPushButton("Cancel")
        cancel.clicked.connect(self.reject)
        row.addWidget(cancel)
        self.go = QPushButton("Upscale")
        self.go.setObjectName("primary")
        self.go.setDefault(True)
        self.go.setEnabled(bool(ok))
        self.go.clicked.connect(self._accept)
        row.addWidget(self.go)
        lay.addSpacing(4)
        lay.addLayout(row)
        self.factors.buttonClicked.connect(lambda _b: self._refresh())
        self.models.buttonClicked.connect(lambda _b: self._refresh())
        self._refresh()

    def factor(self) -> int:
        b = self.factors.checkedButton()
        return int(b.property("factor")) if b else self.upscale.FACTORS[0]

    def model(self) -> str:
        return self.models.checkedButton().property("model")

    def output(self) -> Path:
        return self.custom_out or self.upscale.default_output(self.clip, self.factor())

    def estimate(self) -> float:
        """Rough seconds on a current high-end graphics card."""
        w, h = self.clip.v.display_size
        frames = self.upscale.frame_count(self.clip, self.start, self.end)
        return frames * (w * h / 1e6) / self.SPEED[(self.model(), self.factor())]

    def _refresh(self):
        self.time.setText(f"Time: roughly {self.fmt_duration(max(1.0, self.estimate()))} on a current high-end "
                          "graphics card, several times longer on older or built-in ones. "
                          "The real speed and the time left are shown once it runs; you can cancel at any time.")
        self.out_label.setText(f"New file: {self.output()}")

    def _choose_out(self):
        path, _ = QFileDialog.getSaveFileName(self, "Save the upscaled video as", str(self.output()),
                                              "MP4 video (*.mp4)")
        if path:
            p = Path(path)
            self.custom_out = p if p.suffix.lower() == ".mp4" else p.with_suffix(".mp4")
            self._refresh()

    def _accept(self):
        self.choice = (self.factor(), self.model(), self.output())
        self.accept()

    def exec_choice(self):
        self.exec()
        return self.choice


def ask_upscale(parent, clip, start: float, end: float):
    """(factor, model, output path) as chosen in the AI upscale dialog, or None."""
    return UpscaleDialog(parent, clip, start, end).exec_choice()


DUPLICATE_KEY = "duplicate"
BLEND_KEY = "blend"


def ask(parent, title, text, buttons, issues=None, footer=None):
    return ChoiceDialog(parent, title, text, buttons, issues, footer).exec_choice()


def inform(parent, title, text):
    ask(parent, title, text, [("ok", "OK", "primary")])
