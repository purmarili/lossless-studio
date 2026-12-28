@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.SpeedProvider
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Brightness
import androidx.media3.effect.Contrast
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.GaussianBlur
import androidx.media3.effect.HslAdjustment
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.RgbAdjustment
import androidx.media3.effect.ScaleAndRotateTransformation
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
import java.io.File

// ---------------------------------------------------------------------------------------------
// Composition building (shared by the preview player and the exporter, so they always agree)
//
// Video sequences, top to bottom: overlays (picture-in-picture), then the main track. When clips
// overlap in transitions the main track is split into two layers (even / odd clips). Every video
// sequence spans the whole timeline (gaps fill the rest), so any of them can lead. Audio-only
// sequences (music, voice-overs) come last.
// ---------------------------------------------------------------------------------------------

private class ConstantSpeed(private val speed: Float) : SpeedProvider {
    override fun getSpeed(timeUs: Long) = speed
    override fun getNextSpeedChangeTimeUs(timeUs: Long) = C.TIME_UNSET
}

object Compositions {
    private const val TIMELAPSE_FPS = 30f
    private val AV = setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO)

    private fun clipped(uri: String, image: Boolean, inMs: Long, outMs: Long): MediaItem {
        val b = MediaItem.Builder().setUri(Uri.parse(uri))
        if (image) {
            b.setImageDurationMs(outMs - inMs)
        } else {
            b.setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder().setStartPositionMs(inMs).setEndPositionMs(outMs).build(),
            )
        }
        return b.build()
    }

    private fun lookEffects(s: SegSpec): List<Effect> {
        val video = mutableListOf<Effect>()
        val rot = (360 - s.rotate % 360) % 360   // Media3 rotates counter-clockwise; the app's rotation is clockwise
        if (rot != 0 || s.flip) {
            video += ScaleAndRotateTransformation.Builder()
                .setScale(if (s.flip) -1f else 1f, 1f).setRotationDegrees(rot.toFloat()).build()
        }
        if (s.brightness != 0f) video += Brightness(s.brightness.coerceIn(-1f, 1f))
        if (s.contrast != 0f) video += Contrast(s.contrast.coerceIn(-1f, 1f))
        if (s.saturation != 0f) video += HslAdjustment.Builder().adjustSaturation((s.saturation * 100).coerceIn(-100f, 100f)).build()
        if (s.warmth != 0f) {
            val k = s.warmth.coerceIn(-1f, 1f) * 0.15f
            video += RgbAdjustment.Builder().setRedScale(1 + k).setBlueScale(1 - k).build()
        }
        return video
    }

    private fun mainItem(s: SegSpec, w: Int, h: Int): EditedMediaItem {
        val video = mutableListOf<Effect>()
        // A time-lapse (16x, 100x ...) would otherwise hand every decoded frame on, at hundreds of
        // frames a second. The speed change is applied before these effects, so this keeps 30.
        if (s.timelapse) video += FrameDropEffect.createDefaultFrameDropEffect(TIMELAPSE_FPS)
        s.view360?.let { video += View360Effect(it, w, h) }   // first: the rest sees a normal picture
        video += lookEffects(s)
        video += FrameEffect(w, h, s.fill, s.blurBackground, s.sharpen.coerceIn(0f, 1f), s.vignette.coerceIn(0f, 1f))
        FxEffect.kind(s.fx)?.let { video += FxEffect(it, s.fxAmount.coerceIn(0f, 1f)) }
        if (s.blur > 0f) video += GaussianBlur(1f + 24f * s.blur.coerceIn(0f, 1f))
        if (s.pixelated) video += PixelateEffect(s.pixCols, s.pixRows)   // last: the pixels stay sharp
        val audio = mutableListOf<AudioProcessor>()
        if (s.denoise > 0f) audio += DenoiseProcessor(s.denoise.coerceIn(0f, 1f))
        audio += GainProcessor(s.startMs, if (s.image) 1f else s.speed, s.gain)
        val b = EditedMediaItem.Builder(clipped(s.uri, s.image, s.inMs, s.outMs)).setEffects(Effects(audio, video))
        if (s.image) {
            b.setDurationUs((s.outMs - s.inMs) * 1000).setFrameRate(30)
        } else {
            b.setDurationUs(maxOf(s.mediaMs, s.outMs) * 1000)
            if (s.speed != 1f) b.setSpeed(ConstantSpeed(s.speed))
            // No sound of its own (silence fills the gap): the player stalls on sound sped up this much.
            if (s.timelapse) b.setRemoveAudio(true)
        }
        return b.build()
    }

    private fun overlayItem(o: OverlaySpec): EditedMediaItem {
        val video = listOf<Effect>(Presentation.createForWidthAndHeight(o.w, o.h, Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP))
        val audio = listOf<AudioProcessor>(GainProcessor(o.startMs, 1f, Curve(longArrayOf(0), floatArrayOf(o.volume))))
        val b = EditedMediaItem.Builder(clipped(o.uri, o.image, o.inMs, o.outMs)).setEffects(Effects(audio, video))
        if (o.image) b.setDurationUs((o.outMs - o.inMs) * 1000).setFrameRate(30)
        else b.setDurationUs(maxOf(o.mediaMs, o.outMs) * 1000)
        return b.build()
    }

    /** A sequence of [items] placed at their start times, padded with gaps to [totalMs]. */
    private fun placed(
        ctx: Context, types: Set<Int>, items: List<Pair<Long, Pair<Long, EditedMediaItem>>>, totalMs: Long, w: Int, h: Int,
    ): EditedMediaItemSequence {
        val video = types.contains(C.TRACK_TYPE_VIDEO)
        val b = EditedMediaItemSequence.Builder(types)
        var cursor = 0L
        for ((start, lenAndItem) in items) {
            val (len, item) = lenAndItem
            if (start > cursor) b.addGap((start - cursor) * 1000)
            b.addItem(item)
            cursor = maxOf(cursor, start) + len
        }
        if (totalMs > cursor && video) b.addGap((totalMs - cursor) * 1000)
        return b.build()
    }

    /**
     * The full edit. [texts] are drawn by the engine (export); the preview draws them in Flutter
     * instead so they follow edits instantly.
     */
    fun build(ctx: Context, p: ProjectSpec, w: Int, h: Int, texts: Boolean, hdrMode: Int = Composition.HDR_MODE_KEEP_HDR): Composition {
        val total = maxOf(p.durationMs, p.segments.lastOrNull()?.endMs ?: 0L)
        val sequences = mutableListOf<EditedMediaItemSequence>()
        val layers = mutableListOf<Layer>()

        for (o in p.overlays) {
            sequences += placed(ctx, AV, listOf(o.startMs to ((o.outMs - o.inMs) to overlayItem(o))), total, o.w, o.h)
            layers += Layer.Overlay(o)
        }
        val mainLayers = if (p.layered) listOf(0, 1) else listOf(0)
        for (layer in mainLayers) {
            val segs = p.segments.filter { it.layer == layer }
            if (segs.isEmpty()) continue
            sequences += placed(ctx, AV, segs.map { it.startMs to (it.lengthMs to mainItem(it, w, h)) }, total, w, h)
            layers += Layer.Main(layer, segs, p.transitions)
        }
        val videoCount = sequences.size
        for (a in p.audios) {
            val items = a.pieces.map { pc ->
                val item = EditedMediaItem.Builder(clipped(a.uri, false, pc.inMs, pc.outMs))
                    .setRemoveVideo(true)
                    .setDurationUs(maxOf(a.mediaMs, pc.outMs) * 1000)
                    .setEffects(Effects(listOfNotNull<AudioProcessor>(
                        if (a.denoise > 0f) DenoiseProcessor(a.denoise.coerceIn(0f, 1f)) else null,
                        GainProcessor(pc.startMs, 1f, pc.gain),
                    ), emptyList()))
                    .build()
                pc.startMs to ((pc.outMs - pc.inMs) to item)
            }
            if (items.isNotEmpty()) sequences += placed(ctx, setOf(C.TRACK_TYPE_AUDIO), items, total, w, h)
        }

        val b = Composition.Builder(sequences)
        if (videoCount > 1) {
            b.setVideoCompositorSettings(LayerSettings(w, h, layers))
            b.setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)   // layering is SDR-only
        } else {
            b.setHdrMode(hdrMode)
        }

        val whole = mutableListOf<Effect>()
        if (p.segments.any { it.stab != null }) whole += StabTransform(p.segments.filter { it.stab != null })
        if (p.zooms.isNotEmpty()) whole += ZoomTransform(p.zooms)
        val overlays = mutableListOf<TextureOverlay>()
        if (p.blacks.any { !it.white }) overlays += FadeOverlay(p.blacks, white = false, width = w, height = h)
        if (p.blacks.any { it.white }) overlays += FadeOverlay(p.blacks, white = true, width = w, height = h)
        if (texts) {
            for (t in p.texts) {
                val bmp = BitmapFactory.decodeFile(t.png) ?: continue
                overlays += TextOverlayEffect(bmp, t, t.widthFrac * w / bmp.width)
            }
        }
        // Media3 draws at most 15 overlays per OverlayEffect (a project with captions has many more).
        overlays.chunked(15).forEach { whole += OverlayEffect(it) }
        if (whole.isNotEmpty()) b.setEffects(Effects(emptyList(), whole))
        return b.build()
    }

    /** Untouched clips, for a stream copy (no effects at all, so Media3 can transmux). */
    fun buildCopy(p: ProjectSpec, transmux: Boolean = true): Composition {
        val items = p.segments.map { s ->
            EditedMediaItem.Builder(clipped(s.uri, false, s.inMs, s.outMs)).setDurationUs(maxOf(s.mediaMs, s.outMs) * 1000).build()
        }
        val seq = EditedMediaItemSequence.Builder(AV).addItems(items).build()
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
        if (p.audios.isNotEmpty()) return enc("Music or voice-over is mixed into the sound")
        if (p.overlays.isNotEmpty()) return enc("Picture-in-picture layers are drawn into the picture")
        if (p.transitions.isNotEmpty()) return enc("Transitions blend clips together")
        if (p.blacks.isNotEmpty() || p.zooms.isNotEmpty()) return enc("Fades or zoom change the picture")
        if (!p.original) return enc("The frame size or resolution changes")
        val segs = p.segments
        if (segs.any { it.image }) return enc("Photos are turned into video")
        if (segs.any { it.speed != 1f }) return enc("Speed changes")
        if (segs.any { it.gain.at(it.startMs.toDouble()) != 1f || it.gain.at(it.endMs - 1.0) != 1f || it.volume != 1f || it.muted }) {
            return enc("Volume changes")
        }
        if (segs.any { it.denoise > 0f }) return enc("Noise reduction changes the sound")
        if (segs.any { it.hasLook || it.hasEffects || it.rotate % 360 != 0 }) return enc("Colour, effects or rotation change the picture")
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
    /** Always standard range and H.264: for a video that a GIF is made from. */
    private val forceSdr: Boolean = false,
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
            main.post { if (!cancelled) run(plan.mode, keepHdr = !forceSdr) }
        }.start()
    }

    fun cancel() {
        cancelled = true
        transformer?.cancel()
        out?.delete()
    }

    private fun encodeBitrate(): Int {
        if (spec.bitrate > 0) return spec.bitrate.coerceIn(500_000, 120_000_000)   // the quality chosen in the export sheet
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
                builder.setVideoMimeType(if ((firstHevc || firstHdr) && !forceSdr) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264)
                builder.setEncoderFactory(
                    DefaultEncoderFactory.Builder(ctx).setRequestedVideoEncoderSettings(
                        VideoEncoderSettings.Builder().setBitrate(encodeBitrate()).build(),
                    ).setEnableFallback(true).build(),
                )
                builder.setPortraitEncodingEnabled(false)
                Compositions.build(
                    ctx, spec, spec.width, spec.height, texts = true,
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
                    outOfSpace(exportException) -> onError(NO_SPACE)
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

const val NO_SPACE = "Not enough free storage on this phone for the video. Free up some space and export again."

/** True when [e], or an error it wraps, says the storage is full. */
fun outOfSpace(e: Throwable?): Boolean {
    var x = e
    var depth = 0
    while (x != null && depth++ < 8) {
        val m = x.message ?: ""
        if (m.contains("ENOSPC") || m.contains("No space left", ignoreCase = true)) return true
        x = x.cause
    }
    return false
}
