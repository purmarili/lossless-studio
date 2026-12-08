package io.github.purmarili.lossless_studio

import org.json.JSONArray
import org.json.JSONObject

// The edit as sent from Dart (lib/spec.dart). All times are milliseconds on the output timeline
// unless named in/out (source times). Keep in sync with the iOS parser (Spec.swift).

/** Piecewise-linear curve of (timeMs, value) points; constant outside the ends. */
class Curve(private val t: LongArray, private val v: FloatArray) {
    fun at(ms: Double): Float {
        if (t.isEmpty()) return 1f
        if (ms <= t[0]) return v[0]
        for (i in 1 until t.size) {
            if (ms <= t[i]) {
                val span = (t[i] - t[i - 1]).toDouble()
                val k = if (span <= 0) 1.0 else (ms - t[i - 1]) / span
                return (v[i - 1] + (v[i] - v[i - 1]) * k).toFloat()
            }
        }
        return v[v.size - 1]
    }

    companion object {
        fun parse(a: JSONArray?): Curve {
            if (a == null || a.length() == 0) return Curve(LongArray(0), FloatArray(0))
            val t = LongArray(a.length())
            val v = FloatArray(a.length())
            for (i in 0 until a.length()) {
                val p = a.getJSONArray(i)
                t[i] = p.getLong(0)
                v[i] = p.getDouble(1).toFloat()
            }
            return Curve(t, v)
        }
    }
}

data class SegSpec(
    val uri: String, val image: Boolean, val inMs: Long, val outMs: Long, val mediaMs: Long,
    val startMs: Long, val layer: Int, val speed: Float, val volume: Float, val muted: Boolean, val gain: Curve,
    val brightness: Float, val contrast: Float, val saturation: Float, val warmth: Float,
    val rotate: Int, val flip: Boolean, val fill: Boolean, val blurBackground: Boolean,
    val blur: Float, val sharpen: Float, val vignette: Float, val denoise: Float = 0f, val stab: StabData? = null,
    val view360: View360? = null,
    val pixelate: Float = 0f,   // block size in pixels of a 1080p picture, 0 = off (see pixelBlock)
    val fx: String = "none",    // style, see FxEffect
    val fxAmount: Float = 0.5f,
) {
    /** Faster than 8x (as lib/model.dart): played without the clip's own sound, at a normal frame rate. */
    val timelapse: Boolean get() = !image && speed > 8f + 1e-4f
    val lengthMs: Long get() = if (image) outMs - inMs else Math.round((outMs - inMs) / speed.toDouble())   // rounded like lib/model.dart
    val endMs: Long get() = startMs + lengthMs
    val hasLook: Boolean get() = brightness != 0f || contrast != 0f || saturation != 0f || warmth != 0f
    val hasEffects: Boolean get() = flip || blur > 0f || sharpen > 0f || vignette > 0f || pixelate > 0f || fx != "none" || blurBackground || stab != null || view360 != null
}

/** The real block size in pixels of a pixelated [w] x [h] picture (as pixelBlock in lib/model.dart). */
fun pixelBlock(pixelate: Float, w: Int, h: Int): Float = if (pixelate <= 0f) 0f else maxOf(2f, pixelate * minOf(w, h) / 1080f)

/** A 360° clip shown as a normal picture (see View360Effect). Angles in degrees. */
class View360(val mode: String, val yaw: Float, val pitch: Float, val roll: Float, val fov: Float) {
    companion object {
        fun parse(o: org.json.JSONObject?): View360? = o?.let {
            View360(it.optString("mode", "flat"), it.optDouble("yaw").toFloat(), it.optDouble("pitch").toFloat(),
                it.optDouble("roll").toFloat(), it.optDouble("fov", 100.0).toFloat())
        }
    }
}

/** Shake correction for a clip: fractions of the frame at source times (see Stabilizer). */
class StabData(val zoom: Float, private val t: LongArray, private val x: FloatArray, private val y: FloatArray) {
    fun at(srcMs: Double): Pair<Float, Float> {
        if (t.isEmpty()) return 0f to 0f
        var lo = 0
        var hi = t.size - 1
        while (lo < hi) { val mid = (lo + hi + 1) / 2; if (t[mid] <= srcMs) lo = mid else hi = mid - 1 }
        if (lo >= t.size - 1 || srcMs <= t[0]) return x[lo] to y[lo]
        val k = ((srcMs - t[lo]) / (t[lo + 1] - t[lo]).coerceAtLeast(1)).toFloat().coerceIn(0f, 1f)
        return (x[lo] + (x[lo + 1] - x[lo]) * k) to (y[lo] + (y[lo + 1] - y[lo]) * k)
    }

    companion object {
        fun parse(o: org.json.JSONObject?): StabData? {
            if (o == null) return null
            val t = o.getJSONArray("t")
            val x = o.getJSONArray("x")
            val y = o.getJSONArray("y")
            return StabData(o.optDouble("zoom", 1.1).toFloat(), LongArray(t.length()) { t.getLong(it) },
                FloatArray(x.length()) { x.getDouble(it).toFloat() }, FloatArray(y.length()) { y.getDouble(it).toFloat() })
        }
    }
}

data class Window(val startMs: Long, val endMs: Long) {
    fun progress(ms: Double): Float = if (endMs <= startMs) 1f else ((ms - startMs) / (endMs - startMs)).coerceIn(0.0, 1.0).toFloat()
    fun contains(ms: Double) = ms >= startMs && ms < endMs
}

data class TransitionSpec(val window: Window, val type: String, val fromLayer: Int)
data class BlackSpec(val window: Window, val from: Float, val to: Float, val white: Boolean)
data class ZoomSpec(val window: Window, val s0: Float, val x0: Float, val y0: Float, val s1: Float, val x1: Float, val y1: Float)

data class OverlaySpec(
    val uri: String, val image: Boolean, val startMs: Long, val inMs: Long, val outMs: Long, val mediaMs: Long,
    val x: Float, val y: Float, val w: Int, val h: Int, val opacity: Float, val volume: Float,
) {
    val endMs: Long get() = startMs + (outMs - inMs)
}

data class AudioPiece(val startMs: Long, val inMs: Long, val outMs: Long, val gain: Curve)
data class AudioSpec(val uri: String, val mediaMs: Long, val pieces: List<AudioPiece>, val denoise: Float = 0f)

data class TextSpec(
    val png: String, val startMs: Long, val endMs: Long, val x: Float, val y: Float, val widthFrac: Float,
    val animIn: String, val animOut: String, val animMs: Long,
)

data class ProjectSpec(
    val width: Int, val height: Int, val original: Boolean, val durationMs: Long,
    val segments: List<SegSpec>, val transitions: List<TransitionSpec>, val blacks: List<BlackSpec>,
    val zooms: List<ZoomSpec>, val overlays: List<OverlaySpec>, val audios: List<AudioSpec>, val texts: List<TextSpec>,
    val bitrate: Int = 0,   // video bits per second for a re-encoded export, 0 = chosen by the exporter
) {
    val layered: Boolean get() = segments.any { it.layer != 0 }

    companion object {
        private fun JSONObject.f(k: String, def: Double = 0.0) = optDouble(k, def).toFloat()
        private fun <T> JSONArray?.map(f: (JSONObject) -> T): List<T> =
            if (this == null) emptyList() else (0 until length()).map { f(getJSONObject(it)) }
        private fun JSONObject.window() = Window(getLong("start"), getLong("end"))

        fun parse(json: String): ProjectSpec {
            val o = JSONObject(json)
            val segs = o.optJSONArray("segments").map { s ->
                SegSpec(
                    s.getString("uri"), s.optBoolean("image"), s.getLong("in"), s.getLong("out"),
                    s.optLong("media", s.getLong("out")), s.optLong("start"), s.optInt("layer"),
                    s.f("speed", 1.0), s.f("volume", 1.0), s.optBoolean("muted"), Curve.parse(s.optJSONArray("gain")),
                    s.f("brightness"), s.f("contrast"), s.f("saturation"), s.f("warmth"),
                    s.optInt("rotate"), s.optBoolean("flip"), s.optBoolean("fill"), s.optString("bg") == "blur",
                    s.f("blur"), s.f("sharpen"), s.f("vignette"), s.f("denoise"), StabData.parse(s.optJSONObject("stab")),
                    View360.parse(s.optJSONObject("view360")), s.f("pixelate"),
                    s.optString("fx", "none"), s.f("fxAmount", 0.5),
                )
            }
            return ProjectSpec(
                o.getInt("w"), o.getInt("h"), o.optBoolean("original"), o.optLong("duration"), segs,
                o.optJSONArray("transitions").map { TransitionSpec(it.window(), it.getString("type"), it.optInt("from")) },
                o.optJSONArray("blacks").map { BlackSpec(it.window(), it.f("from"), it.f("to"), it.optBoolean("white")) },
                o.optJSONArray("zooms").map {
                    ZoomSpec(it.window(), it.f("s0", 1.0), it.f("x0"), it.f("y0"), it.f("s1", 1.0), it.f("x1"), it.f("y1"))
                },
                o.optJSONArray("overlays").map {
                    OverlaySpec(
                        it.getString("uri"), it.optBoolean("image"), it.getLong("start"), it.getLong("in"), it.getLong("out"),
                        it.optLong("media"), it.f("x", 0.5), it.f("y", 0.5), it.getInt("w"), it.getInt("h"),
                        it.f("opacity", 1.0), it.f("volume", 1.0),
                    )
                },
                o.optJSONArray("audios").map { a ->
                    AudioSpec(a.getString("uri"), a.optLong("media"), a.optJSONArray("pieces").map {
                        AudioPiece(it.getLong("start"), it.getLong("in"), it.getLong("out"), Curve.parse(it.optJSONArray("gain")))
                    }, a.f("denoise"))
                },
                o.optJSONArray("texts").map {
                    TextSpec(
                        it.getString("png"), it.getLong("start"), it.getLong("end"), it.f("x"), it.f("y"), it.f("wf"),
                        it.optString("animIn", "none"), it.optString("animOut", "none"), it.optLong("animMs", 400),
                    )
                },
                o.optInt("bitrate"),
            )
        }
    }
}

/** Text animation (same maths as textAnimAt in lib/model.dart). */
data class AnimState(val opacity: Float, val scale: Float, val dx: Float, val dy: Float)

fun textAnimAt(t: TextSpec, ms: Double): AnimState {
    var opacity = 1f
    var scale = 1f
    var dx = 0f
    var dy = 0f
    val len = maxOf(1L, t.endMs - t.startMs)
    val d = minOf(t.animMs, len / 2).toDouble()
    fun apply(kind: String, p: Double) {
        val pc = p.coerceIn(0.0, 1.0)
        val e = (1 - Math.pow(1 - pc, 3.0)).toFloat()
        when (kind) {
            "fade" -> opacity *= e
            "pop" -> {
                opacity *= minOf(1f, (p * 3).toFloat())
                scale *= if (p >= 1) 1f else (0.4f + 0.6f * e + 0.12f * Math.sin(Math.PI * e).toFloat())
            }
            "zoom" -> { opacity *= e; scale *= 1.6f - 0.6f * e }
            "slideUp" -> { opacity *= e; dy += 0.12f * (1 - e) }
            "slideDown" -> { opacity *= e; dy -= 0.12f * (1 - e) }
            "slideLeft" -> { opacity *= e; dx += 0.15f * (1 - e) }
            "slideRight" -> { opacity *= e; dx -= 0.15f * (1 - e) }
        }
    }
    if (d > 0) {
        if (t.animIn != "none") apply(t.animIn, (ms - t.startMs) / d)
        if (t.animOut != "none") apply(t.animOut, (t.endMs - ms) / d)
    }
    return AnimState(opacity, scale, dx, dy)
}
