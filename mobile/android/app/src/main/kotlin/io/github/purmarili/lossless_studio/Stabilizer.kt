package io.github.purmarili.lossless_studio

import android.content.Context
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Camera-shake analysis. Decodes the clip once, keeps a small greyscale copy of each frame,
 * measures how the picture moved since the previous frame (block matching, coarse then fine),
 * smooths that path and returns the per-frame correction that puts the picture back on the smooth
 * path. Corrections are fractions of the display frame (x right, y down) at source times.
 */
object Stabilizer {
    private const val W = 160          // analysis width
    const val ZOOM = 1.1f              // crop that hides the moving edges
    private const val SMOOTH = 15      // frames each side

    fun analyze(ctx: Context, uri: Uri, progress: (Double) -> Unit): JSONObject {
        val info = Media.probe(ctx, uri)
        val ex = MediaExtractor()
        ex.setDataSource(ctx, uri, null)
        var track = -1
        for (i in 0 until ex.trackCount) {
            if (ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true) { track = i; break }
        }
        if (track < 0) { ex.release(); throw IllegalStateException("This clip has no picture") }
        ex.selectTrack(track)
        val format = ex.getTrackFormat(track)
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
        val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec.configure(format, null, null, 0)
        codec.start()

        val times = ArrayList<Long>()
        val dxs = ArrayList<Float>()
        val dys = ArrayList<Float>()
        var prev: Pair<FloatArray, IntArray>? = null   // small frame + (w, h)
        val bufInfo = MediaCodec.BufferInfo()
        var inputDone = false
        val durUs = max(1L, info.durationMs * 1000)
        try {
            while (true) {
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val size = ex.readSampleData(codec.getInputBuffer(i)!!, 0)
                        if (size < 0) {
                            codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(i, 0, size, ex.sampleTime, 0)
                            ex.advance()
                        }
                    }
                }
                val o = codec.dequeueOutputBuffer(bufInfo, 10_000)
                if (o >= 0) {
                    val image = codec.getOutputImage(o)
                    if (image != null && bufInfo.size > 0) {
                        val y = image.planes[0]
                        val iw = image.width
                        val ih = image.height
                        val w = W
                        val h = max(8, (W.toLong() * ih / iw).toInt())
                        val small = FloatArray(w * h)
                        val buf = y.buffer
                        for (r in 0 until h) {
                            val sy = r * ih / h
                            for (c in 0 until w) {
                                small[r * w + c] = (buf.get(sy * y.rowStride + (c * iw / w) * y.pixelStride).toInt() and 255).toFloat()
                            }
                        }
                        image.close()
                        val p = prev
                        val (mx, my) = if (p == null) 0f to 0f else motion(p.first, small, w, h)
                        // Coded orientation -> display orientation, as fractions of the frame.
                        val fx = mx / w
                        val fy = my / h
                        val (dx, dy) = when (info.rotation) {
                            90 -> -fy to fx
                            180 -> -fx to -fy
                            270 -> fy to -fx
                            else -> fx to fy
                        }
                        times += bufInfo.presentationTimeUs / 1000
                        dxs += dx
                        dys += dy
                        prev = small to intArrayOf(w, h)
                        if (times.size % 15 == 0) progress(min(1.0, bufInfo.presentationTimeUs.toDouble() / durUs))
                    } else {
                        image?.close()
                    }
                    codec.releaseOutputBuffer(o, false)
                    if (bufInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
        } finally {
            try { codec.stop() } catch (_: Exception) {}
            codec.release()
            ex.release()
        }

        // Path of the picture, smoothed; correction = smooth - actual, limited to the crop margin.
        val n = times.size
        val px = FloatArray(n)
        val py = FloatArray(n)
        for (i in 1 until n) { px[i] = px[i - 1] + dxs[i]; py[i] = py[i - 1] + dys[i] }
        val margin = (ZOOM - 1f) / (2f * ZOOM)   // largest shift the zoom still hides
        val outT = JSONArray()
        val outX = JSONArray()
        val outY = JSONArray()
        for (i in 0 until n) {
            var sx = 0f
            var sy = 0f
            var cnt = 0
            for (k in max(0, i - SMOOTH)..min(n - 1, i + SMOOTH)) { sx += px[k]; sy += py[k]; cnt++ }
            val cx = (sx / cnt - px[i]).coerceIn(-margin, margin)
            val cy = (sy / cnt - py[i]).coerceIn(-margin, margin)
            outT.put(times[i])
            outX.put(Math.round(cx * 10000) / 10000.0)
            outY.put(Math.round(cy * 10000) / 10000.0)
        }
        progress(1.0)
        return JSONObject().put("zoom", ZOOM.toDouble()).put("t", outT).put("x", outX).put("y", outY)
    }

    /** Translation (pixels) of [cur] relative to [prev]: coarse search at half size, then refine. */
    private fun motion(prev: FloatArray, cur: FloatArray, w: Int, h: Int): Pair<Float, Float> {
        fun sad(dx: Int, dy: Int, step: Int): Float {
            var s = 0f
            var cnt = 0
            val m = 12
            var y = m
            while (y < h - m) {
                var x = m
                while (x < w - m) {
                    val a = prev[y * w + x]
                    val yy = y + dy
                    val xx = x + dx
                    if (yy in 0 until h && xx in 0 until w) { s += abs(cur[yy * w + xx] - a); cnt++ }
                    x += step
                }
                y += step
            }
            return if (cnt == 0) Float.MAX_VALUE else s / cnt
        }
        var best = 0 to 0
        var bestS = Float.MAX_VALUE
        for (dy in -10..10 step 2) for (dx in -10..10 step 2) {
            val s = sad(dx, dy, 4)
            if (s < bestS) { bestS = s; best = dx to dy }
        }
        val (cx, cy) = best
        for (dy in cy - 1..cy + 1) for (dx in cx - 1..cx + 1) {
            val s = sad(dx, dy, 2)
            if (s < bestS) { bestS = s; best = dx to dy }
        }
        return best.first.toFloat() to best.second.toFloat()
    }
}
