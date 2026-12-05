package io.github.purmarili.lossless_studio

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Movie
import android.net.Uri
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Turns an animated GIF into a normal video clip (H.264, no sound) when it is added, so the
 * editor can trim it, change its speed or use it as picture-in-picture like any other clip.
 * The frames keep their own timing. Transparent areas become black.
 */
object GifVideo {
    /** The shortest clip that is made: a shorter animation is repeated until it is this long. */
    private const val MIN_MS = 1000

    fun isGif(bytes: ByteArray) =
        bytes.size > 13 && bytes[0] == 'G'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[2] == 'F'.code.toByte()

    /** How long each frame is shown, in ms as written in the file (0 = "no delay"). */
    fun delays(b: ByteArray): List<Int> {
        if (!isGif(b)) return emptyList()
        fun u(i: Int) = b[i].toInt() and 255
        var p = 13
        val flags = u(10)
        if (flags and 0x80 != 0) p += 3 * (1 shl ((flags and 7) + 1))
        val out = ArrayList<Int>()
        var pending = 0
        fun skipBlocks() {
            while (p < b.size) {
                val n = u(p)
                p += 1 + n
                if (n == 0) break
            }
        }
        while (p + 1 < b.size) {
            when (u(p)) {
                0x21 -> {   // extension; F9 holds the delay of the next picture
                    if (u(p + 1) == 0xF9 && p + 5 < b.size) pending = (u(p + 4) or (u(p + 5) shl 8)) * 10
                    p += 2
                    skipBlocks()
                }
                0x2C -> {   // a picture
                    if (p + 10 >= b.size) return out
                    val f = u(p + 9)
                    p += 10
                    if (f and 0x80 != 0) p += 3 * (1 shl ((f and 7) + 1))
                    p += 1
                    skipBlocks()
                    out += pending
                    pending = 0
                }
                else -> return out
            }
        }
        return out
    }

    /**
     * Output size for a GIF of [w] x [h]: the same size with even numbers. Very small GIFs are
     * enlarged by a whole factor (video encoders refuse tiny pictures), huge ones are reduced.
     */
    fun outputSize(w: Int, h: Int): Pair<Int, Int> {
        var k = 1.0
        val long = max(w, h).toDouble()
        val short = max(1, min(w, h)).toDouble()
        if (long > 1920) k = 1920 / long
        else if (short < 240) k = min(ceil(240 / short), max(1.0, floor(1920 / long)))
        fun even(v: Double) = max(2, (v / 2).roundToInt() * 2)
        return even(w * k) to even(h * k)
    }

    /** The GIF at [uri] as a video clip, or null when it is not an animated GIF. */
    fun convert(ctx: Context, uri: Uri, name: String): MediaInfo? {
        val bytes = ctx.contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: return null
        val raw = delays(bytes)
        if (raw.size < 2) return null
        @Suppress("DEPRECATION")
        val movie = Movie.decodeByteArray(bytes, 0, bytes.size) ?: return null
        if (movie.width() <= 0 || movie.height() <= 0 || movie.duration() <= 0) return null
        // As browsers do: "no delay" means a tenth of a second.
        val shown = raw.map { if (it < 20) 100 else it }
        val length = shown.sum()
        val loops = if (length >= MIN_MS) 1 else ceil(MIN_MS.toDouble() / length).toInt()
        val (w, h) = outputSize(movie.width(), movie.height())
        val out = Generated.file(ctx, "gifs", "mp4")
        val writer = FrameWriter(out, w, h, min(30.0, raw.size * 1000.0 / length))
        val frame = Bitmap.createBitmap(movie.width(), movie.height(), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(frame)
        val enlarged = w > movie.width()
        var last: Bitmap? = null
        try {
            var timeMs = 0L
            repeat(loops) {
                var at = 0   // position in the GIF's own timing
                for (i in raw.indices) {
                    canvas.drawColor(Color.BLACK)
                    movie.setTime(min(movie.duration() - 1, at + raw[i] / 2))
                    movie.draw(canvas, 0f, 0f)
                    val sized = if (w == frame.width && h == frame.height) frame else Bitmap.createScaledBitmap(frame, w, h, !enlarged)
                    writer.add(sized, timeMs * 1000)
                    if (last !== frame && last !== sized) last?.recycle()
                    last = sized
                    at += raw[i]
                    timeMs += shown[i]
                }
            }
            // The file gives its last frame the length of the one before it. So the last picture
            // is written twice, half its time apart: the video then ends exactly when the GIF does.
            last?.let { writer.add(it, (timeMs - shown.last() / 2) * 1000) }
            writer.finish(timeMs * 1000)
        } catch (e: Exception) {
            out.delete()
            throw e
        } finally {
            writer.release()
        }
        return Media.probe(ctx, Uri.fromFile(out)).copy(name = name)
    }
}
