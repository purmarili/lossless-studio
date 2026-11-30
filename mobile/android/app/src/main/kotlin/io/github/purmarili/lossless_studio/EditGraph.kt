@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.OverlaySettings
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.audio.SpeedProvider
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.Brightness
import androidx.media3.effect.Contrast
import androidx.media3.effect.HslAdjustment
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.RgbAdjustment
import androidx.media3.effect.ScaleAndRotateTransformation
import androidx.media3.effect.StaticOverlaySettings
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import org.json.JSONObject
import java.io.File

// ---------------------------------------------------------------------------------------------
// The edit, as sent from Dart (JSON). Times are milliseconds.
// ---------------------------------------------------------------------------------------------

data class SegSpec(
    val uri: String, val image: Boolean, val inMs: Long, val outMs: Long, val mediaMs: Long,
    val speed: Float, val volume: Float, val muted: Boolean,
    val brightness: Float, val contrast: Float, val saturation: Float, val warmth: Float,
    val rotate: Int, val fill: Boolean,
) {
    val lengthMs: Long get() = ((outMs - inMs) / speed).toLong()
    val hasLook: Boolean get() = brightness != 0f || contrast != 0f || saturation != 0f || warmth != 0f
}

data class TextSpec(val png: String, val startMs: Long, val endMs: Long, val x: Float, val y: Float, val widthFrac: Float)

data class MusicSpec(val uri: String, val inMs: Long, val outMs: Long, val mediaMs: Long, val volume: Float, val loop: Boolean)

data class ProjectSpec(
    val width: Int, val height: Int, val original: Boolean,
    val segments: List<SegSpec>, val texts: List<TextSpec>, val music: MusicSpec?,
) {
    companion object {
        fun parse(json: String): ProjectSpec {
            val o = JSONObject(json)
            val segs = o.getJSONArray("segments").let { a ->
                (0 until a.length()).map { i ->
                    val s = a.getJSONObject(i)
                    SegSpec(
                        s.getString("uri"), s.optBoolean("image"), s.getLong("in"), s.getLong("out"),
                        s.optLong("media", s.getLong("out")), s.optDouble("speed", 1.0).toFloat(),
                        s.optDouble("volume", 1.0).toFloat(), s.optBoolean("muted"),
                        s.optDouble("brightness", 0.0).toFloat(), s.optDouble("contrast", 0.0).toFloat(),
                        s.optDouble("saturation", 0.0).toFloat(), s.optDouble("warmth", 0.0).toFloat(),
                        s.optInt("rotate", 0), s.optBoolean("fill"),
                    )
                }
            }
            val texts = o.optJSONArray("texts")?.let { a ->
                (0 until a.length()).map { i ->
                    val t = a.getJSONObject(i)
                    TextSpec(
                        t.getString("png"), t.getLong("start"), t.getLong("end"),
                        t.getDouble("x").toFloat(), t.getDouble("y").toFloat(), t.getDouble("wf").toFloat(),
                    )
                }
            } ?: emptyList()
            val music = o.optJSONObject("music")?.let { m ->
                MusicSpec(
                    m.getString("uri"), m.optLong("in"), m.getLong("out"), m.getLong("media"),
                    m.optDouble("volume", 1.0).toFloat(), m.optBoolean("loop"),
                )
            }
            return ProjectSpec(o.getInt("w"), o.getInt("h"), o.optBoolean("original"), segs, texts, music)
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Composition building (shared by the preview player and the exporter, so they always agree)
// ---------------------------------------------------------------------------------------------

private class ConstantSpeed(private val speed: Float) : SpeedProvider {
    override fun getSpeed(timeUs: Long) = speed
    override fun getNextSpeedChangeTimeUs(timeUs: Long) = C.TIME_UNSET
}

/** A text PNG shown between two output times, centred on (x, y) of the frame. */
private class TimedOverlay(
    private val bitmap: Bitmap, private val startUs: Long, private val endUs: Long,
    x: Float, y: Float, scale: Float,
) : BitmapOverlay() {
    private val shown = StaticOverlaySettings.Builder()
        .setBackgroundFrameAnchor(x * 2 - 1, 1 - y * 2).setScale(scale, scale).build()
    private val hidden = StaticOverlaySettings.Builder()
        .setBackgroundFrameAnchor(x * 2 - 1, 1 - y * 2).setScale(scale, scale).setAlphaScale(0f).build()

    override fun getBitmap(presentationTimeUs: Long) = bitmap
    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings =
        if (presentationTimeUs in startUs until endUs) shown else hidden
}

object Compositions {

    private fun volumeProcessor(volume: Float): AudioProcessor {
        val p = ChannelMixingAudioProcessor()
        for (n in 1..8) p.putChannelMixingMatrix(ChannelMixingMatrix.createForConstantGain(n, n).scaleBy(volume))
        return p
    }

    private fun mediaItem(s: SegSpec): MediaItem {
        val b = MediaItem.Builder().setUri(Uri.parse(s.uri))
        if (s.image) {
            b.setImageDurationMs(s.outMs - s.inMs)
        } else {
            b.setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder().setStartPositionMs(s.inMs).setEndPositionMs(s.outMs).build(),
            )
        }
        return b.build()
    }

    private fun item(s: SegSpec, w: Int, h: Int): EditedMediaItem {
        val video = mutableListOf<Effect>()
        if (s.rotate % 360 != 0) {
            // Media3 rotates counter-clockwise; the app's rotation is clockwise.
            video += ScaleAndRotateTransformation.Builder().setRotationDegrees((360 - s.rotate % 360).toFloat()).build()
        }
        if (s.brightness != 0f) video += Brightness(s.brightness.coerceIn(-1f, 1f))
        if (s.contrast != 0f) video += Contrast(s.contrast.coerceIn(-1f, 1f))
        if (s.saturation != 0f) video += HslAdjustment.Builder().adjustSaturation((s.saturation * 100).coerceIn(-100f, 100f)).build()
        if (s.warmth != 0f) {
            val k = s.warmth.coerceIn(-1f, 1f) * 0.15f
            video += RgbAdjustment.Builder().setRedScale(1 + k).setBlueScale(1 - k).build()
        }
        video += Presentation.createForWidthAndHeight(
            w, h, if (s.fill) Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP else Presentation.LAYOUT_SCALE_TO_FIT,
        )
        val audio = mutableListOf<AudioProcessor>()
        val vol = if (s.muted) 0f else s.volume
        if (vol != 1f) audio += volumeProcessor(vol)

        val b = EditedMediaItem.Builder(mediaItem(s)).setEffects(Effects(audio, video))
        if (s.image) {
            b.setDurationUs((s.outMs - s.inMs) * 1000).setFrameRate(30)
        } else {
            b.setDurationUs(maxOf(s.mediaMs, s.outMs) * 1000)
            if (s.speed != 1f) b.setSpeed(ConstantSpeed(s.speed))
        }
        return b.build()
    }

    private fun musicSequence(m: MusicSpec): EditedMediaItemSequence {
        val mi = MediaItem.Builder().setUri(Uri.parse(m.uri)).setClippingConfiguration(
            MediaItem.ClippingConfiguration.Builder().setStartPositionMs(m.inMs).setEndPositionMs(m.outMs).build(),
        ).build()
        val audio = if (m.volume != 1f) listOf(volumeProcessor(m.volume)) else emptyList()
        val item = EditedMediaItem.Builder(mi).setRemoveVideo(true).setDurationUs(m.mediaMs * 1000)
            .setEffects(Effects(audio, emptyList())).build()
        return EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO)).addItem(item).setIsLooping(m.loop).build()
    }

    /**
     * The full edit. [texts] are drawn by the engine (export); the preview draws them in Flutter
     * instead so they follow edits instantly.
     */
    fun build(p: ProjectSpec, w: Int, h: Int, texts: Boolean, hdrMode: Int = Composition.HDR_MODE_KEEP_HDR): Composition {
        val main = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO))
            .addItems(p.segments.map { item(it, w, h) }).build()
        val seqs = mutableListOf(main)
        p.music?.let { seqs += musicSequence(it) }
        val b = Composition.Builder(seqs).setHdrMode(hdrMode)
        if (texts && p.texts.isNotEmpty()) {
            val overlays = p.texts.mapNotNull { t ->
                val bmp = BitmapFactory.decodeFile(t.png) ?: return@mapNotNull null
                val scale = t.widthFrac * w / bmp.width
                TimedOverlay(bmp, t.startMs * 1000, t.endMs * 1000, t.x, t.y, scale) as TextureOverlay
            }
            if (overlays.isNotEmpty()) b.setEffects(Effects(emptyList(), listOf(OverlayEffect(overlays))))
        }
        return b.build()
    }

    /** Untouched clips, for a stream copy (no effects at all, so Media3 can transmux). */
    fun buildCopy(p: ProjectSpec, transmux: Boolean = true): Composition {
        val items = p.segments.map { s ->
            EditedMediaItem.Builder(mediaItem(s)).setDurationUs(maxOf(s.mediaMs, s.outMs) * 1000).build()
        }
        val seq = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO)).addItems(items).build()
        return Composition.Builder(seq).setTransmuxAudio(transmux).setTransmuxVideo(transmux).build()
    }
}

// ---------------------------------------------------------------------------------------------
// Lossless planning: can this edit be saved without re-encoding?
// ---------------------------------------------------------------------------------------------

enum class ExportMode { COPY, SMART_TRIM, ENCODE }

data class Plan(val mode: ExportMode, val reason: String)

object Planner {
    fun plan(ctx: Context, p: ProjectSpec): Plan {
        fun enc(reason: String) = Plan(ExportMode.ENCODE, reason)
        if (p.texts.isNotEmpty()) return enc("Text is drawn into the picture")
        if (p.music != null) return enc("Music is mixed into the sound")
        if (!p.original) return enc("The frame size or resolution changes")
        val segs = p.segments
        if (segs.any { it.image }) return enc("Photos are turned into video")
        if (segs.any { it.speed != 1f }) return enc("Speed changes")
        if (segs.any { it.volume != 1f || it.muted }) return enc("Volume changes")
        if (segs.any { it.hasLook || it.rotate % 360 != 0 }) return enc("Colour or rotation changes")
        val infos = segs.map { it.uri }.distinct().associateWith {
            try { Media.probe(ctx, Uri.parse(it)) } catch (_: Exception) { null }
        }
        if (infos.values.any { it == null }) return enc("A clip could not be read")
        val keys = segs.map { s ->
            val i = infos[s.uri]!!
            listOf(i.videoMime, i.width, i.height, i.rotation, i.audioMime, i.sampleRate, i.channels, i.hasAudio)
        }.distinct()
        if (keys.size > 1) return enc("Clips come from different cameras or settings")
        if (segs.size == 1) return Plan(ExportMode.SMART_TRIM, "")
        val bad = segs.indexOfFirst { !Media.isKeyframe(ctx, Uri.parse(it.uri), it.inMs) }
        if (bad >= 0) return enc("Clip ${bad + 1} starts between keyframes")
        return Plan(ExportMode.COPY, "")
    }
}

// ---------------------------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------------------------

class Exporter(
    private val ctx: Context,
    private val spec: ProjectSpec,
    private val onProgress: (Double) -> Unit,
    private val onDone: (File, String) -> Unit,   // file, mode description
    private val onError: (String) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private var transformer: Transformer? = null
    private var cancelled = false
    private var out: File? = null
    private var firstHdr = false
    private var firstHevc = false
    private var sourceBitrate = 0

    /** Runs the plan on a background thread, then exports on the main thread. */
    fun start() {
        Thread {
            val plan = Planner.plan(ctx, spec)
            val first = spec.segments.firstOrNull { !it.image }?.let {
                try { Media.probe(ctx, Uri.parse(it.uri)) } catch (_: Exception) { null }
            }
            firstHdr = first?.hdr == true
            firstHevc = first?.videoMime == MimeTypes.VIDEO_H265
            sourceBitrate = first?.bitrate ?: 0
            main.post { if (!cancelled) run(plan.mode, keepHdr = true) }
        }.start()
    }

    fun cancel() {
        cancelled = true
        transformer?.cancel()
        out?.delete()
    }

    private fun encodeBitrate(): Int {
        val pixelsPerSec = spec.width.toLong() * spec.height * 30
        val bitsPerPixel = if (firstHevc) 0.10 else 0.14
        val target = (pixelsPerSec * bitsPerPixel).toLong()
        return maxOf(target, minOf(sourceBitrate.toLong(), target * 2)).coerceIn(2_000_000L, 120_000_000L).toInt()
    }

    private fun run(mode: ExportMode, keepHdr: Boolean) {
        val dir = File(ctx.cacheDir, "export").apply { mkdirs() }
        dir.listFiles()?.forEach { it.delete() }
        val file = File(dir, "LosslessStudio_${System.currentTimeMillis()}.mp4")
        out = file
        val builder = Transformer.Builder(ctx)
        val composition: Composition = when (mode) {
            ExportMode.COPY -> Compositions.buildCopy(spec)
            ExportMode.SMART_TRIM -> {
                builder.experimentalSetTrimOptimizationEnabled(true)
                Compositions.buildCopy(spec, transmux = false)
            }
            ExportMode.ENCODE -> {
                builder.setVideoMimeType(if (firstHevc || firstHdr) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264)
                builder.setEncoderFactory(
                    DefaultEncoderFactory.Builder(ctx).setRequestedVideoEncoderSettings(
                        VideoEncoderSettings.Builder().setBitrate(encodeBitrate()).build(),
                    ).setEnableFallback(true).build(),
                )
                builder.setPortraitEncodingEnabled(false)
                Compositions.build(
                    spec, spec.width, spec.height, texts = true,
                    hdrMode = if (keepHdr) Composition.HDR_MODE_KEEP_HDR else Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL,
                )
            }
        }
        builder.addListener(object : Transformer.Listener {
            override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                if (cancelled) return
                val how = when (mode) {
                    ExportMode.COPY -> "lossless"
                    ExportMode.SMART_TRIM -> when (exportResult.optimizationResult) {
                        ExportResult.OPTIMIZATION_SUCCEEDED -> "smart"
                        ExportResult.OPTIMIZATION_ABANDONED_KEYFRAME_PLACEMENT_OPTIMAL_FOR_TRIM,
                        ExportResult.OPTIMIZATION_NONE -> if (exportResult.videoEncoderName == null) "lossless" else "encoded"
                        else -> "encoded"
                    }
                    ExportMode.ENCODE -> if (keepHdr) "encoded" else "encoded-sdr"
                }
                onDone(file, how)
            }

            override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                if (cancelled) return
                file.delete()
                when {
                    mode != ExportMode.ENCODE -> run(ExportMode.ENCODE, keepHdr = true)       // copy failed: re-encode
                    keepHdr && firstHdr -> run(ExportMode.ENCODE, keepHdr = false)             // no HDR encoder: tone-map
                    else -> onError(exportException.message ?: exportException.errorCodeName)
                }
            }
        })
        val t = builder.build()
        transformer = t
        t.start(composition, file.absolutePath)
        val holder = ProgressHolder()
        val tick = object : Runnable {
            override fun run() {
                if (transformer !== t || cancelled) return
                if (t.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) onProgress(holder.progress / 100.0)
                main.postDelayed(this, 250)
            }
        }
        main.post(tick)
    }
}
