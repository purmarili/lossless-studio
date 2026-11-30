@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.transformer.CompositionPlayer
import io.flutter.view.TextureRegistry

/**
 * Plays the edit with Media3's CompositionPlayer into a Flutter texture. It plays the same
 * Composition the exporter writes (minus text, which Flutter draws on top), so what you see is
 * what you get.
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
    private var lastSpec: ProjectSpec? = null
    private var recoveries = 0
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
                val spec = lastSpec
                if (spec != null && recoveries < 2) {
                    recoveries++
                    val pos = p.currentPosition
                    main.post { rebuild(spec, pos) }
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

    private fun rebuild(spec: ProjectSpec, positionMs: Long) {
        val old = player ?: return
        player = null
        try { old.release() } catch (_: Exception) {}
        setProject(spec, size.width, size.height, positionMs, false)
    }

    /** Shows [spec] at [positionMs]; [w] x [h] is the preview frame size. */
    fun setProject(spec: ProjectSpec, w: Int, h: Int, positionMs: Long, play: Boolean) {
        lastSpec = spec
        val p = player ?: create()
        if (spec.segments.isEmpty()) {
            p.pause()
            return
        }
        size = Size(w, h)
        producer.setSize(w, h)
        p.setComposition(Compositions.build(spec, w, h, texts = false), positionMs.coerceAtLeast(0))
        p.setVideoSurface(producer.surface, size)
        hasComposition = true
        p.prepare()
        p.playWhenReady = play
        main.post(ticker)
    }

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

    fun setScrubbing(on: Boolean) {
        player?.isScrubbingModeEnabled = on
    }

    fun release() {
        main.removeCallbacks(ticker)
        player?.release()
        player = null
        producer.release()
    }
}
