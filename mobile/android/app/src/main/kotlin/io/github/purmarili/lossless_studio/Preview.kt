@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.transformer.Composition
import androidx.media3.transformer.CompositionPlayer
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import io.flutter.view.TextureRegistry
import java.io.File
import java.security.MessageDigest

/**
 * Plays the edit with Media3's CompositionPlayer into a Flutter texture (text is drawn by Flutter
 * on top).
 *
 * Simple edits play live from the same Composition the exporter writes. Layered edits
 * (transitions, picture-in-picture) and time-lapses are previewed from a quick low-resolution render made with the
 * exporter itself, because the player's multi-layer mode is not reliable yet. Until that render is
 * ready, a single-layer version (straight cuts, no overlays) is shown so editing stays instant.
 */
class Preview(
    private val ctx: Context,
    registry: TextureRegistry,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    private val producer = registry.createSurfaceProducer()
    private val main = Handler(Looper.getMainLooper())
    private var player: CompositionPlayer? = null
    private var size = Size(1280, 720)
    private var hasComposition = false
    private var lastJson: String? = null
    private var lastSpec: ProjectSpec? = null
    private var recoveries = 0
    private var volume = 1f

    // Layered-edit preview renders, by edit hash.
    private val proxies = LinkedHashMap<String, File>()
    private var proxyKey: String? = null
    private var proxyTransformer: Transformer? = null
    private var wantedKey: String? = null

    val textureId: Long get() = producer.id()

    private val ticker = object : Runnable {
        override fun run() {
            val p = player ?: return
            emit(mapOf("type" to "position", "ms" to p.currentPosition, "playing" to p.isPlaying))
            if (p.isPlaying) main.postDelayed(this, 33)
        }
    }

    init {
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                if (hasComposition) player?.setVideoSurface(producer.surface, size)
            }

            override fun onSurfaceCleanup() {}
        })
    }

    private fun create(): CompositionPlayer {
        val p = CompositionPlayer.Builder(ctx).build()
        p.volume = volume
        p.addListener(object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) {
                main.removeCallbacks(ticker)
                main.post(ticker)
            }

            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_ENDED) emit(mapOf("type" to "ended"))
                if (state == Player.STATE_READY) {
                    recoveries = 0
                    emit(mapOf("type" to "ready", "durationMs" to p.duration))
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                // A player can fail transiently (e.g. a decoder that is slow to release when the
                // edit changes). Rebuild it and carry on; only report repeated failures.
                val json = lastJson
                val spec = lastSpec
                if (json != null && spec != null && recoveries < 2) {
                    recoveries++
                    val pos = p.currentPosition
                    main.post {
                        player?.let { try { it.release() } catch (_: Exception) {} }
                        player = null
                        setProject(json, spec, size.width, size.height, pos, false)
                    }
                } else {
                    emit(mapOf("type" to "error", "message" to describe(error)))
                }
            }
        })
        player = p
        return p
    }

    private fun describe(e: Throwable): String {
        var c: Throwable? = e
        var msg = e.message ?: e.toString()
        while (c != null) {
            c.message?.let { msg = it }
            c = c.cause
        }
        return msg
    }

    private fun show(composition: Composition, w: Int, h: Int, positionMs: Long, play: Boolean) {
        val p = player ?: create()
        size = Size(w, h)
        producer.setSize(w, h)
        p.setComposition(composition, positionMs.coerceAtLeast(0))
        p.setVideoSurface(producer.surface, size)
        hasComposition = true
        p.prepare()
        p.playWhenReady = play
        main.post(ticker)
    }

    /** Shows the edit [json] (parsed: [spec]) at [positionMs]; [w] x [h] is the preview size. */
    fun setProject(json: String, spec: ProjectSpec, w: Int, h: Int, positionMs: Long, play: Boolean) {
        lastJson = json
        lastSpec = spec
        if (spec.segments.isEmpty()) {
            player?.pause()
            return
        }
        // A time-lapse goes the same way: the player stands still on a clip sped up 8x or more.
        val layered = spec.layered || spec.overlays.isNotEmpty() || spec.segments.any { it.timelapse }
        if (!layered) {
            wantedKey = null
            cancelProxy()
            show(Compositions.build(ctx, spec, w, h, texts = false), w, h, positionMs, play)
            return
        }
        val key = hash("$json|$w|$h")
        wantedKey = key
        val ready = proxies[key]?.takeIf { it.exists() }
        if (ready != null) {
            cancelProxy()
            show(proxyComposition(ready, spec.durationMs), w, h, positionMs, play)
            emit(mapOf("type" to "proxyReady"))
            return
        }
        show(Compositions.build(ctx, flattened(spec), w, h, texts = false), w, h, positionMs, play)
        renderProxy(key, spec, w, h)
    }

    /** The edit on one layer: overlapping clips cut straight, overlays left out. */
    private fun flattened(spec: ProjectSpec): ProjectSpec {
        // A time-lapse stands in as the start of its clip at 2x, for the same length on the timeline.
        val segs = spec.segments.sortedBy { it.startMs }.map {
            if (it.timelapse) it.copy(speed = 2f, outMs = minOf(it.outMs, it.inMs + it.lengthMs * 2)) else it
        }
        val cut = segs.mapIndexed { i, s ->
            val next = segs.getOrNull(i + 1) ?: return@mapIndexed s.copy(layer = 0)
            val overlap = s.endMs - next.startMs
            if (overlap <= 0) return@mapIndexed s.copy(layer = 0)
            val srcOverlap = if (s.image) overlap else (overlap * s.speed).toLong()
            s.copy(layer = 0, outMs = maxOf(s.inMs + 1, s.outMs - srcOverlap))
        }
        return spec.copy(segments = cut, transitions = emptyList(), overlays = emptyList())
    }

    private fun proxyComposition(file: File, durationMs: Long): Composition {
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(file)))
            .setDurationUs(maxOf(1L, durationMs) * 1000).build()
        val seq = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO)).addItem(item).build()
        return Composition.Builder(seq).build()
    }

    private fun renderProxy(key: String, spec: ProjectSpec, w: Int, h: Int) {
        if (proxyKey == key && proxyTransformer != null) return
        cancelProxy()
        // Short side 540 is plenty for a phone preview and renders quickly.
        val k = minOf(1.0, 540.0 / minOf(w, h))
        val pw = maxOf(2, ((w * k) / 2).toInt() * 2)
        val ph = maxOf(2, ((h * k) / 2).toInt() * 2)
        val scaled = spec.copy(width = pw, height = ph, overlays = spec.overlays.map {
            it.copy(w = maxOf(2, ((it.w * k) / 2).toInt() * 2), h = maxOf(2, ((it.h * k) / 2).toInt() * 2))
        })
        val dir = File(ctx.cacheDir, "preview").apply { mkdirs() }
        val file = File(dir, "$key.mp4")
        val composition = Compositions.build(ctx, scaled, pw, ph, texts = false)
        val t = Transformer.Builder(ctx)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setEncoderFactory(
                DefaultEncoderFactory.Builder(ctx).setRequestedVideoEncoderSettings(
                    VideoEncoderSettings.Builder().setBitrate((pw.toLong() * ph * 30 * 0.12).toInt().coerceAtLeast(1_000_000)).build(),
                ).setEnableFallback(true).build(),
            )
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    proxyTransformer = null
                    proxyKey = null
                    proxies[key] = file
                    while (proxies.size > 6) {
                        val old = proxies.keys.first()
                        proxies.remove(old)?.delete()
                    }
                    emit(mapOf("type" to "proxyReady"))
                    if (wantedKey == key) {
                        val p = player
                        val pos = p?.currentPosition ?: 0L
                        val playing = p?.isPlaying == true
                        show(proxyComposition(file, spec.durationMs), w, h, pos, playing)
                    }
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    proxyTransformer = null
                    proxyKey = null
                    file.delete()
                    emit(mapOf("type" to "proxyFailed", "message" to describe(exportException)))
                }
            })
            .build()
        proxyTransformer = t
        proxyKey = key
        t.start(composition, file.absolutePath)
        val holder = ProgressHolder()
        val tick = object : Runnable {
            override fun run() {
                if (proxyTransformer !== t) return
                if (t.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    emit(mapOf("type" to "proxyProgress", "progress" to holder.progress / 100.0))
                }
                main.postDelayed(this, 300)
            }
        }
        main.post(tick)
    }

    private fun cancelProxy() {
        proxyTransformer?.cancel()
        // The half-written file would otherwise stay in the cache for good.
        if (proxyTransformer != null) proxyKey?.let { File(File(ctx.cacheDir, "preview"), "$it.mp4").delete() }
        proxyTransformer = null
        proxyKey = null
    }

    private fun hash(s: String): String =
        MessageDigest.getInstance("SHA-1").digest(s.toByteArray()).joinToString("") { "%02x".format(it) }.take(20)

    fun play() {
        val p = player ?: return
        if (p.playbackState == Player.STATE_ENDED) p.seekTo(0)
        p.play()
    }

    fun pause() {
        player?.pause()
        main.post(ticker)
    }

    fun seek(ms: Long) {
        player?.seekTo(ms.coerceAtLeast(0))
        main.post(ticker)
    }

    fun setVolume(v: Float) {
        volume = v
        player?.volume = v
    }

    fun setScrubbing(on: Boolean) {
        player?.isScrubbingModeEnabled = on
    }

    fun release() {
        main.removeCallbacks(ticker)
        cancelProxy()
        player?.release()
        player = null
        producer.release()
    }
}
