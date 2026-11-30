@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.util.UnstableApi
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Native code: whisper.cpp and RNNoise (src/main/cpp). */
object Native {
    val available: Boolean = try {
        System.loadLibrary("lsnative")
        true
    } catch (_: Throwable) {
        false
    }

    @JvmStatic external fun transcribe(model: String, pcm: FloatArray, language: String, maxLen: Int): String?
    @JvmStatic external fun cancel()
    @JvmStatic external fun rnnCreate(): Long
    @JvmStatic external fun rnnDestroy(state: Long)
    @JvmStatic external fun rnnProcess(state: Long, frame: FloatArray)
}

/** Auto captions with whisper.cpp, fully on the phone (the model is downloaded once). */
object Captions {
    val models = mapOf(
        "base" to ("ggml-base-q5_1.bin" to 59_707_625L),
        "small" to ("ggml-small-q5_1.bin" to 190_085_487L),
    )

    private fun dir(ctx: Context) = File(ctx.filesDir, "models").apply { mkdirs() }

    fun modelFile(ctx: Context, name: String): File = File(dir(ctx), models[name]?.first ?: models["base"]!!.first)

    fun hasModel(ctx: Context, name: String) = modelFile(ctx, name).let { it.exists() && it.length() > 1_000_000 }

    /** Downloads the model, reporting 0..1. */
    fun download(ctx: Context, name: String, progress: (Double) -> Unit) {
        val target = modelFile(ctx, name)
        val tmp = File(target.path + ".part")
        val url = URL("https://huggingface.co/ggerganov/whisper.cpp/resolve/main/${target.name}")
        var conn = url.openConnection() as HttpURLConnection
        conn.setRequestProperty("User-Agent", "LosslessStudio")
        conn.instanceFollowRedirects = true
        conn.connectTimeout = 20_000
        conn.readTimeout = 30_000
        if (conn.responseCode in 300..399) {   // cross-host redirect to the CDN
            val next = conn.getHeaderField("Location")
            conn.disconnect()
            conn = URL(url, next).openConnection() as HttpURLConnection
            conn.setRequestProperty("User-Agent", "LosslessStudio")
        }
        if (conn.responseCode != 200) throw IllegalStateException("Download failed (HTTP ${conn.responseCode})")
        val total = conn.contentLengthLong.takeIf { it > 0 } ?: models[name]?.second ?: -1L
        conn.inputStream.use { input ->
            tmp.outputStream().use { out ->
                val buf = ByteArray(1 shl 16)
                var done = 0L
                var last = 0L
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    out.write(buf, 0, n)
                    done += n
                    if (total > 0 && done - last > 1_000_000) {
                        last = done
                        progress(done.toDouble() / total)
                    }
                }
            }
        }
        if (!tmp.renameTo(target)) throw IllegalStateException("Could not save the speech model")
    }

    /** Decodes [inMs, outMs] of a file's sound to 16 kHz mono floats. */
    fun decode16k(ctx: Context, uri: Uri, inMs: Long, outMs: Long): FloatArray {
        val ex = MediaExtractor()
        ex.setDataSource(ctx, uri, null)
        var track = -1
        for (i in 0 until ex.trackCount) {
            if (ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true) { track = i; break }
        }
        if (track < 0) { ex.release(); return FloatArray(0) }
        ex.selectTrack(track)
        val format = ex.getTrackFormat(track)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec.configure(format, null, null, 0)
        codec.start()
        ex.seekTo(inMs * 1000, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        var rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        // A plain FloatArray: boxed floats would need about five times the memory on long clips.
        var mono = FloatArray(((outMs - inMs) * 16 + 1600).coerceIn(16_000L, 64_000_000L).toInt())
        var count = 0
        val info = MediaCodec.BufferInfo()
        var inputDone = false
        var pos = 0.0          // output position in source samples, for resampling
        var resampleT = 0.0    // next 16 kHz sample time (s) relative to inMs
        var prev = 0f
        var firstUs = -1L
        try {
            while (true) {
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val buf = codec.getInputBuffer(i)!!
                        val size = ex.readSampleData(buf, 0)
                        if (size < 0 || ex.sampleTime > outMs * 1000) {
                            codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(i, 0, size, ex.sampleTime, 0)
                            ex.advance()
                        }
                    }
                }
                val o = codec.dequeueOutputBuffer(info, 10_000)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    rate = codec.outputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    channels = codec.outputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                } else if (o >= 0) {
                    val buf = codec.getOutputBuffer(o)!!.order(ByteOrder.nativeOrder())
                    val shorts = buf.asShortBuffer()
                    val frames = shorts.remaining() / channels
                    if (firstUs < 0) firstUs = info.presentationTimeUs
                    for (f in 0 until frames) {
                        var s = 0f
                        for (c in 0 until channels) s += shorts.get(f * channels + c)
                        val v = s / channels / 32768f
                        // Source time of this sample relative to inMs.
                        val t = (info.presentationTimeUs - inMs * 1000) / 1e6 + f.toDouble() / rate
                        if (t >= 0 && t * 1000 <= outMs - inMs) {
                            while (resampleT <= t) {   // linear interpolation onto the 16 kHz grid
                                val span = 1.0 / rate
                                val k = ((resampleT - (t - span)) / span).toFloat().coerceIn(0f, 1f)
                                if (count == mono.size) mono = mono.copyOf(count * 2)
                                mono[count++] = prev + (v - prev) * k
                                resampleT += 1.0 / 16000
                            }
                        }
                        prev = v
                    }
                    pos += frames
                    codec.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
        } finally {
            try { codec.stop() } catch (_: Exception) {}
            codec.release()
            ex.release()
        }
        return if (count == mono.size) mono else mono.copyOf(count)
    }

    /**
     * Transcribes each source ({uri, in, out, start, speed}) and returns captions on the output
     * timeline: [{start, end, text}] as JSON.
     */
    fun run(ctx: Context, sources: JSONArray, model: String, language: String, progress: (Double) -> Unit): String {
        if (!Native.available) throw IllegalStateException("Speech recognition is not available on this device")
        val file = modelFile(ctx, model)
        val out = JSONArray()
        for (i in 0 until sources.length()) {
            val s = sources.getJSONObject(i)
            val start = s.getLong("start")
            val speed = s.optDouble("speed", 1.0)
            val pcm = decode16k(ctx, Uri.parse(s.getString("uri")), s.getLong("in"), s.getLong("out"))
            if (pcm.size < 16000 / 2) { progress((i + 1.0) / sources.length()); continue }
            val json = Native.transcribe(file.absolutePath, pcm, language, 42)
                ?: throw IllegalStateException("Speech recognition stopped")
            val segs = JSONArray(json)
            for (k in 0 until segs.length()) {
                val g = segs.getJSONObject(k)
                val text = g.getString("text").trim()
                if (text.isEmpty()) continue
                out.put(JSONObject().apply {
                    put("start", start + (g.getLong("t0") / speed).toLong())
                    put("end", start + (g.getLong("t1") / speed).toLong())
                    put("text", text)
                })
            }
            progress((i + 1.0) / sources.length())
        }
        return out.toString()
    }
}

/**
 * Speech noise reduction with RNNoise (48 kHz). Other sample rates pass through unchanged.
 * [amount] blends the cleaned signal with the original (1 = fully cleaned).
 */
class DenoiseProcessor(private val amount: Float) : BaseAudioProcessor() {
    private var states = LongArray(0)
    private var pending = Array(0) { FloatArray(480) }
    private var fill = 0
    private var active = false

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) {
            throw AudioProcessor.UnhandledAudioFormatException(inputAudioFormat)
        }
        active = Native.available && amount > 0f && inputAudioFormat.sampleRate == 48000
        return inputAudioFormat
    }

    private fun ensure(channels: Int) {
        if (states.size == channels) return
        release()
        states = LongArray(channels) { Native.rnnCreate() }
        pending = Array(channels) { FloatArray(480) }
        fill = 0
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val fmt = inputAudioFormat
        if (!active) {
            val out = replaceOutputBuffer(inputBuffer.remaining())
            out.put(inputBuffer)
            out.flip()
            return
        }
        val ch = fmt.channelCount
        ensure(ch)
        val float = fmt.encoding == C.ENCODING_PCM_FLOAT
        val frames = inputBuffer.remaining() / fmt.bytesPerFrame
        // Output exactly as many frames as came in (delayed by one 10 ms frame) to keep sync.
        val out = replaceOutputBuffer(frames * fmt.bytesPerFrame)
        for (f in 0 until frames) {
            for (c in 0 until ch) {
                val v = if (float) inputBuffer.float * 32768f else inputBuffer.short.toFloat()
                // Emit the processed sample sitting in this slot, then store the new input.
                val prevOut = pending[c][fill]
                pending[c][fill] = v
                if (float) out.putFloat(prevOut / 32768f) else out.putShort(prevOut.toInt().coerceIn(-32768, 32767).toShort())
            }
            fill++
            if (fill == 480) {
                for (c in 0 until ch) {
                    val raw = pending[c].copyOf()
                    val frame = raw.copyOf()
                    Native.rnnProcess(states[c], frame)
                    for (k in 0 until 480) pending[c][k] = frame[k] * amount + raw[k] * (1 - amount)
                }
                fill = 0
            }
        }
        out.flip()
    }

    private fun release() {
        for (s in states) if (s != 0L) Native.rnnDestroy(s)
        states = LongArray(0)
    }

    override fun onFlush(streamMetadata: AudioProcessor.StreamMetadata) {
        for (p in pending) p.fill(0f)
        fill = 0
    }

    override fun onReset() {
        release()
    }
}
