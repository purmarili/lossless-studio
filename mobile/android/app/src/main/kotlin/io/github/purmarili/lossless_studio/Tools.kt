package io.github.purmarili.lossless_studio

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Matrix
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.net.Uri
import java.io.File
import java.util.UUID
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Files the app makes itself (reversed clips, freeze frames, voice-overs). */
object Generated {
    fun dir(ctx: Context, name: String): File = File(ctx.filesDir, name).apply { mkdirs() }
    fun file(ctx: Context, dirName: String, ext: String) = File(dir(ctx, dirName), "${UUID.randomUUID()}.$ext")
}

private fun upright(b: Bitmap, rotation: Int, wantPortrait: Boolean): Bitmap {
    // Some devices return frames already rotated, others raw: rotate only when needed.
    val isPortrait = b.height > b.width
    if (rotation % 180 == 0 || isPortrait == wantPortrait) return b
    return Bitmap.createBitmap(b, 0, 0, b.width, b.height, Matrix().apply { postRotate(rotation.toFloat()) }, true)
}

object FreezeFrame {
    /** Saves the exact frame at [timeMs] as a JPEG and returns it as a photo clip. */
    fun capture(ctx: Context, uri: Uri, timeMs: Long): MediaInfo {
        val info = Media.probe(ctx, uri)
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(ctx, uri)
            val frame = r.getFrameAtTime(timeMs * 1000, MediaMetadataRetriever.OPTION_CLOSEST)
                ?: throw IllegalStateException("Could not read that frame")
            val img = upright(frame, info.rotation, info.height > info.width)
            val out = Generated.file(ctx, "frames", "jpg")
            out.outputStream().use { img.compress(Bitmap.CompressFormat.JPEG, 95, it) }
            return Media.probe(ctx, Uri.fromFile(out)).copy(name = "Freeze frame.jpg")
        } finally {
            r.release()
        }
    }
}

/**
 * Writes pictures as an H.264 video file (no sound): [add] for each frame with its time, then
 * [finish], and always [release].
 */
class FrameWriter(out: File, private val w: Int, private val h: Int, fps: Double) {
    private val enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    private val muxer = MediaMuxer(out.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private var track = -1
    private var muxing = false
    private val bufInfo = MediaCodec.BufferInfo()
    private val argb = IntArray(w * h)

    init {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_BIT_RATE, (w.toLong() * h * fps * 0.2).toInt().coerceIn(2_000_000, 40_000_000))
            setInteger(MediaFormat.KEY_FRAME_RATE, fps.roundToInt().coerceAtLeast(1))
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        enc.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        enc.start()
    }

    private fun drain(endOfStream: Boolean) {
        while (true) {
            val idx = enc.dequeueOutputBuffer(bufInfo, if (endOfStream) 10_000 else 0)
            when {
                idx == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!endOfStream) return
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    track = muxer.addTrack(enc.outputFormat)
                    muxer.start()
                    muxing = true
                }
                idx >= 0 -> {
                    val buf = enc.getOutputBuffer(idx)!!
                    if (bufInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) bufInfo.size = 0
                    if (bufInfo.size > 0 && muxing) muxer.writeSampleData(track, buf, bufInfo)
                    enc.releaseOutputBuffer(idx, false)
                    if (bufInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        }
    }

    /** Adds [frame] (scaled to the video size if needed) at [ptsUs] microseconds. */
    fun add(frame: Bitmap, ptsUs: Long) {
        var inIdx = enc.dequeueInputBuffer(100_000)
        if (inIdx < 0) {
            drain(false)   // the encoder is full: make room and try once more
            inIdx = enc.dequeueInputBuffer(1_000_000)
            if (inIdx < 0) return
        }
        val scaled = if (frame.width == w && frame.height == h) frame else Bitmap.createScaledBitmap(frame, w, h, true)
        scaled.getPixels(argb, 0, w, 0, 0, w, h)
        val image = enc.getInputImage(inIdx)!!
        val (yP, uP, vP) = image.planes
        val yb = yP.buffer
        val ub = uP.buffer
        val vb = vP.buffer
        for (y in 0 until h) {
            for (x in 0 until w) {
                val c = argb[y * w + x]
                val rr = (c shr 16) and 255
                val gg = (c shr 8) and 255
                val bb = c and 255
                yb.put(y * yP.rowStride + x * yP.pixelStride, (((66 * rr + 129 * gg + 25 * bb + 128) shr 8) + 16).toByte())
                if (y % 2 == 0 && x % 2 == 0) {
                    val u = ((-38 * rr - 74 * gg + 112 * bb + 128) shr 8) + 128
                    val v = ((112 * rr - 94 * gg - 18 * bb + 128) shr 8) + 128
                    ub.put((y / 2) * uP.rowStride + (x / 2) * uP.pixelStride, u.toByte())
                    vb.put((y / 2) * vP.rowStride + (x / 2) * vP.pixelStride, v.toByte())
                }
            }
        }
        enc.queueInputBuffer(inIdx, 0, w * h * 3 / 2, ptsUs, 0)
        drain(false)
    }

    /** Ends the video at [endUs]. */
    fun finish(endUs: Long) {
        val inIdx = enc.dequeueInputBuffer(1_000_000)
        if (inIdx >= 0) enc.queueInputBuffer(inIdx, 0, 0, endUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        drain(true)
    }

    fun release() {
        try { enc.stop() } catch (_: Exception) {}
        enc.release()
        try { if (muxing) muxer.stop() } catch (_: Exception) {}
        muxer.release()
    }
}

/**
 * Renders [inMs, outMs] of a clip backwards into a new H.264 file (picture only: reversed sound
 * is rarely wanted, and the clip keeps its own volume controls for any added audio).
 */
object Reverser {
    fun reverse(ctx: Context, uri: Uri, inMs: Long, outMs: Long, onProgress: (Double) -> Unit): MediaInfo {
        val info = Media.probe(ctx, uri)
        val r = MediaMetadataRetriever()
        r.setDataSource(ctx, uri)
        val count = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT)?.toIntOrNull() ?: 0
        val durMs = max(1L, info.durationMs)
        if (count <= 0) {
            r.release()
            throw IllegalStateException("This clip cannot be reversed")
        }
        val fps = count * 1000.0 / durMs
        val first = floor(inMs * fps / 1000).toInt().coerceIn(0, count - 1)
        val last = (ceil(outMs * fps / 1000).toInt() - 1).coerceIn(first, count - 1)

        // Output size: the clip's display size, at most 1920 on the long side, even numbers.
        val k = min(1.0, 1920.0 / max(info.width, info.height))
        val w = ((info.width * k / 2).roundToInt() * 2).coerceAtLeast(2)
        val h = ((info.height * k / 2).roundToInt() * 2).coerceAtLeast(2)
        val out = Generated.file(ctx, "reversed", "mp4")
        val writer = FrameWriter(out, w, h, fps)
        val total = last - first + 1
        var written = 0

        try {
            // Decode forwards in small chunks (cheap), write each chunk backwards.
            val chunk = max(1, (48_000_000 / (info.width.toLong() * info.height * 4)).toInt()).coerceAtMost(12)
            var end = last
            while (end >= first) {
                val start = max(first, end - chunk + 1)
                val frames = r.getFramesAtIndex(start, end - start + 1)
                for (f in frames.asReversed()) {
                    writer.add(upright(f, info.rotation, info.height > info.width), (written++ * 1_000_000.0 / fps).toLong())
                }
                frames.forEach { it.recycle() }
                onProgress(written.toDouble() / total)
                end = start - 1
            }
            writer.finish((written * 1_000_000.0 / fps).toLong())
        } finally {
            r.release()
            writer.release()
        }
        return Media.probe(ctx, Uri.fromFile(out)).copy(name = "Reversed ${info.name}")
    }
}

/** Voice-over recorder (AAC in MP4). */
class VoiceRecorder(private val ctx: Context) {
    private var recorder: MediaRecorder? = null
    private var file: File? = null

    fun start() {
        cancel()
        val f = Generated.file(ctx, "voice", "m4a")
        // MediaRecorder(Context) only exists from Android 12.
        @Suppress("DEPRECATION")
        val r = if (android.os.Build.VERSION.SDK_INT >= 31) MediaRecorder(ctx) else MediaRecorder()
        r.setAudioSource(MediaRecorder.AudioSource.MIC)
        r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
        r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
        r.setAudioSamplingRate(48000)
        r.setAudioEncodingBitRate(128_000)
        r.setAudioChannels(1)
        r.setOutputFile(f.absolutePath)
        r.prepare()
        r.start()
        recorder = r
        file = f
    }

    fun stop(): MediaInfo? {
        val r = recorder ?: return null
        val f = file
        recorder = null
        file = null
        try {
            r.stop()
        } catch (_: RuntimeException) {
            f?.delete()   // stopped too early: nothing was recorded
            r.release()
            return null
        }
        r.release()
        return f?.let { Media.probe(ctx, Uri.fromFile(it)).copy(name = "Voice-over", kind = "audio") }
    }

    fun cancel() {
        recorder?.let { try { it.stop() } catch (_: RuntimeException) {}; it.release() }
        recorder = null
        file?.delete()
        file = null
    }
}

/**
 * Reads single frames of a video as raw RGBA, scaled to the size asked for (used to turn an
 * exported video into a GIF). The file stays open between calls; [close] lets go of it.
 */
class FrameReader {
    private var retriever: MediaMetadataRetriever? = null
    private var open: Uri? = null

    @Synchronized
    fun rgba(ctx: Context, uri: Uri, timeMs: Long, w: Int, h: Int): ByteArray {
        if (open != uri) {
            close()
            retriever = MediaMetadataRetriever().apply { setDataSource(ctx, uri) }
            open = uri
        }
        val params = MediaMetadataRetriever.BitmapParams().apply { preferredConfig = Bitmap.Config.ARGB_8888 }
        val frame = retriever!!.getFrameAtTime(timeMs * 1000, MediaMetadataRetriever.OPTION_CLOSEST, params)
            ?: throw IllegalStateException("Could not read the frame at $timeMs ms")
        var b = if (frame.config == Bitmap.Config.ARGB_8888) frame else frame.copy(Bitmap.Config.ARGB_8888, false).also { frame.recycle() }
        // Halve while the frame is more than twice too big, then scale the rest: a single big
        // step would skip pixels and make edges crawl from frame to frame.
        while (b.width >= w * 2 && b.height >= h * 2 && b.width % 2 == 0 && b.height % 2 == 0) {
            val half = Bitmap.createScaledBitmap(b, b.width / 2, b.height / 2, true)
            b.recycle()
            b = half
        }
        if (b.width != w || b.height != h) {
            val exact = Bitmap.createScaledBitmap(b, w, h, true)
            if (exact !== b) b.recycle()
            b = exact
        }
        val out = java.nio.ByteBuffer.allocate(w * h * 4)
        b.copyPixelsToBuffer(out)   // ARGB_8888 is stored as R, G, B, A
        b.recycle()
        return out.array()
    }

    @Synchronized
    fun close() {
        try { retriever?.release() } catch (_: Exception) { }
        retriever = null
        open = null
    }
}
