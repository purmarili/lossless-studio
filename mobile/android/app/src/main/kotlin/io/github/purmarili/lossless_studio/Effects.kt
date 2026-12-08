@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Matrix
import android.opengl.GLES20
import androidx.media3.common.C
import androidx.media3.common.OverlaySettings
import androidx.media3.common.VideoCompositorSettings
import androidx.media3.common.VideoFrameProcessingException
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.util.GlProgram
import androidx.media3.common.util.GlUtil
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.BaseGlShaderProgram
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.GlEffect
import androidx.media3.effect.GlShaderProgram
import androidx.media3.effect.MatrixTransformation
import androidx.media3.effect.StaticOverlaySettings
import java.nio.ByteBuffer

private fun ease(p: Float): Float = p * p * (3 - 2 * p)
private fun lerp(a: Float, b: Float, p: Float) = a + (b - a) * p

// ---------------------------------------------------------------------------------------------
// Frame effect: places a clip in the output frame (fit / fill / fit over a blurred copy) and
// applies sharpen and vignette, in one GPU pass.
// ---------------------------------------------------------------------------------------------

class FrameEffect(
    val width: Int, val height: Int, val fill: Boolean, val blurBackground: Boolean,
    val sharpen: Float, val vignette: Float,
) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram = FrameProgram(this, useHdr)
}

private class FrameProgram(private val e: FrameEffect, useHdr: Boolean) :
    BaseGlShaderProgram(/* useHighPrecisionColorComponents= */ useHdr, /* texturePoolCapacity= */ 1) {

    private val program: GlProgram = try {
        GlProgram(VERTEX, FRAGMENT)
    } catch (ex: GlUtil.GlException) {
        throw VideoFrameProcessingException(ex)
    }
    private var inW = 1f
    private var inH = 1f

    init {
        program.setBufferAttribute(
            "aFramePosition", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE,
        )
    }

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        inW = inputWidth.toFloat()
        inH = inputHeight.toFloat()
        return Size(e.width, e.height)
    }

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        try {
            program.use()
            program.setSamplerTexIdUniform("uTex", inputTexId, 0)
            program.setFloatUniform("uInW", inW)
            program.setFloatUniform("uInH", inH)
            program.setFloatUniform("uOutW", e.width.toFloat())
            program.setFloatUniform("uOutH", e.height.toFloat())
            program.setFloatUniform("uFill", if (e.fill) 1f else 0f)
            program.setFloatUniform("uBlurBg", if (e.blurBackground) 1f else 0f)
            program.setFloatUniform("uSharpen", e.sharpen)
            program.setFloatUniform("uVignette", e.vignette)
            program.bindAttributesAndUniforms()
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        } catch (ex: GlUtil.GlException) {
            throw VideoFrameProcessingException(ex, presentationTimeUs)
        }
    }

    override fun release() {
        super.release()
        try { program.delete() } catch (_: GlUtil.GlException) {}
    }

    companion object {
        const val VERTEX = """
attribute vec4 aFramePosition;
varying vec2 vTexCoord;
void main() {
  gl_Position = aFramePosition;
  vTexCoord = aFramePosition.xy * 0.5 + 0.5;
}
"""
        const val FRAGMENT = """
precision highp float;
uniform sampler2D uTex;
uniform float uInW;
uniform float uInH;
uniform float uOutW;
uniform float uOutH;
uniform float uFill;
uniform float uBlurBg;
uniform float uSharpen;
uniform float uVignette;
varying vec2 vTexCoord;

vec2 mapTo(vec2 p, float k) {
  vec2 size = vec2(uInW, uInH) * k;
  vec2 off = (vec2(uOutW, uOutH) - size) * 0.5;
  return (p - off) / size;
}

vec3 blurred(vec2 uv) {
  vec3 c = vec3(0.0);
  vec2 step = vec2(0.012, 0.012 * uInW / uInH);
  for (int i = -3; i <= 3; i++) {
    for (int j = -3; j <= 3; j++) {
      c += texture2D(uTex, clamp(uv + vec2(float(i), float(j)) * step, 0.0, 1.0)).rgb;
    }
  }
  return c / 49.0 * 0.8;
}

void main() {
  vec2 p = vTexCoord * vec2(uOutW, uOutH);
  float kFit = min(uOutW / uInW, uOutH / uInH);
  float kFill = max(uOutW / uInW, uOutH / uInH);
  vec2 uv = mapTo(p, uFill > 0.5 ? kFill : kFit);
  vec3 col;
  if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
    col = uBlurBg > 0.5 ? blurred(mapTo(p, kFill)) : vec3(0.0);
  } else {
    col = texture2D(uTex, uv).rgb;
    if (uSharpen > 0.0) {
      vec2 px = 1.0 / vec2(uInW, uInH);
      vec3 n = texture2D(uTex, uv + vec2(px.x, 0.0)).rgb + texture2D(uTex, uv - vec2(px.x, 0.0)).rgb
             + texture2D(uTex, uv + vec2(0.0, px.y)).rgb + texture2D(uTex, uv - vec2(0.0, px.y)).rgb;
      col = clamp(col + uSharpen * 1.5 * (col - n * 0.25), 0.0, 1.0);
    }
  }
  if (uVignette > 0.0) {
    float aspect = uOutW / uOutH;
    vec2 d = (vTexCoord - 0.5) * vec2(aspect, 1.0);
    float r = length(d) / length(vec2(aspect, 1.0) * 0.5);
    col *= 1.0 - uVignette * smoothstep(0.4, 1.0, r);
  }
  gl_FragColor = vec4(col, 1.0);
}
"""
    }
}

// ---------------------------------------------------------------------------------------------
// Styles: glitch, VHS, film grain, poster, sketch, negative, mirror (one per clip, with a
// strength). The iPhone engine (Compositor.swift) and the desktop app draw the same looks.
// ---------------------------------------------------------------------------------------------

class FxEffect(val kind: Int, val amount: Float) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram = FxProgram(this, useHdr)

    companion object {
        private val KINDS = listOf("glitch", "vhs", "grain", "poster", "sketch", "negative", "mirror")

        /** The shader's number for a style name, or null for "none" and unknown names. */
        fun kind(name: String): Int? = KINDS.indexOf(name).takeIf { it >= 0 }?.plus(1)
    }
}

private class FxProgram(private val e: FxEffect, useHdr: Boolean) :
    BaseGlShaderProgram(/* useHighPrecisionColorComponents= */ useHdr, /* texturePoolCapacity= */ 1) {

    private val program: GlProgram = try {
        GlProgram(FrameProgram.VERTEX, FRAGMENT)
    } catch (ex: GlUtil.GlException) {
        throw VideoFrameProcessingException(ex)
    }
    private var w = 1f
    private var h = 1f

    init {
        program.setBufferAttribute(
            "aFramePosition", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE,
        )
    }

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        w = inputWidth.toFloat()
        h = inputHeight.toFloat()
        return Size(inputWidth, inputHeight)
    }

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        try {
            program.use()
            program.setSamplerTexIdUniform("uTex", inputTexId, 0)
            program.setFloatUniform("uW", w)
            program.setFloatUniform("uH", h)
            program.setFloatUniform("uFx", e.kind.toFloat())
            program.setFloatUniform("uAmount", e.amount)
            // A different number for every frame (the grain moves); kept small for float precision.
            program.setFloatUniform("uSeed", ((presentationTimeUs / 1000) % 10007).toFloat() / 10007f)
            program.bindAttributesAndUniforms()
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        } catch (ex: GlUtil.GlException) {
            throw VideoFrameProcessingException(ex, presentationTimeUs)
        }
    }

    override fun release() {
        super.release()
        try { program.delete() } catch (_: GlUtil.GlException) {}
    }

    companion object {
        const val FRAGMENT = """
precision highp float;
uniform sampler2D uTex;
uniform float uW;
uniform float uH;
uniform float uFx;      // 1 glitch, 2 VHS, 3 grain, 4 poster, 5 sketch, 6 negative, 7 mirror
uniform float uAmount;  // 0..1
uniform float uSeed;
varying vec2 vTexCoord;

vec3 tex(vec2 uv) { return texture2D(uTex, clamp(uv, 0.0, 1.0)).rgb; }
float luma(vec3 c) { return dot(c, vec3(0.299, 0.587, 0.114)); }
float hash(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
float noise(vec2 uv, float cell) { return hash(floor(uv * vec2(uW, uH) / cell) + uSeed * vec2(37.0, 91.0)); }

// Red moved left and blue moved right by d (a fraction of the width).
vec3 split(vec2 uv, float d) {
  return vec3(tex(uv + vec2(d, 0.0)).r, tex(uv).g, tex(uv - vec2(d, 0.0)).b);
}

void main() {
  vec2 uv = vTexCoord;
  vec3 col;
  if (uFx < 1.5) {
    col = split(uv, max(1.0 / uW, uAmount * 0.02));
  } else if (uFx < 2.5) {
    col = split(uv, max(1.0 / uW, 0.003));
    col = mix(vec3(luma(col)), col, 0.8);
    // Scan lines, counted from the top: the first half of every period is darker.
    float period = max(2.0, 2.0 * floor(2.0 * min(uW, uH) / 1080.0 + 0.5));
    float row = floor((1.0 - uv.y) * uH);
    if (mod(row, period) < period * 0.5) col *= 1.0 - (0.15 + 0.3 * uAmount);
    col = mix(col, vec3(noise(uv, 2.0)), 0.06);
  } else if (uFx < 3.5) {
    col = mix(tex(uv), vec3(noise(uv, max(1.0, min(uW, uH) / 720.0))), uAmount * 0.35);
  } else if (uFx < 4.5) {
    float n = floor(8.0 - 5.0 * uAmount + 0.5);
    col = clamp(floor(tex(uv) * n) / (n - 1.0), 0.0, 1.0);
  } else if (uFx < 5.5) {
    vec2 px = max(1.0, min(uW, uH) / 720.0) / vec2(uW, uH);
    float tl = luma(tex(uv + vec2(-px.x, px.y))), tc = luma(tex(uv + vec2(0.0, px.y))), tr = luma(tex(uv + px));
    float ml = luma(tex(uv - vec2(px.x, 0.0))), mr = luma(tex(uv + vec2(px.x, 0.0)));
    float bl = luma(tex(uv - px)), bc = luma(tex(uv - vec2(0.0, px.y))), br = luma(tex(uv + vec2(px.x, -px.y)));
    float gx = (tr + 2.0 * mr + br) - (tl + 2.0 * ml + bl);
    float gy = (tl + 2.0 * tc + tr) - (bl + 2.0 * bc + br);
    col = vec3(1.0 - clamp(length(vec2(gx, gy)) * (1.0 + 4.0 * uAmount), 0.0, 1.0));
  } else if (uFx < 6.5) {
    col = 1.0 - tex(uv);
  } else {
    col = tex(vec2(uv.x > 0.5 ? 1.0 - uv.x : uv.x, uv.y));
  }
  gl_FragColor = vec4(col, 1.0);
}
"""
    }
}

// ---------------------------------------------------------------------------------------------
// Pixelate: the picture in square blocks of [block] pixels. Each block shows the average of four
// points inside it, which keeps the blocks steady from frame to frame.
// ---------------------------------------------------------------------------------------------

class PixelateEffect(val block: Float) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram = PixelateProgram(this, useHdr)
}

private class PixelateProgram(private val e: PixelateEffect, useHdr: Boolean) :
    BaseGlShaderProgram(/* useHighPrecisionColorComponents= */ useHdr, /* texturePoolCapacity= */ 1) {

    private val program: GlProgram = try {
        GlProgram(FrameProgram.VERTEX, FRAGMENT)
    } catch (ex: GlUtil.GlException) {
        throw VideoFrameProcessingException(ex)
    }
    private var w = 1f
    private var h = 1f

    init {
        program.setBufferAttribute(
            "aFramePosition", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE,
        )
    }

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        w = inputWidth.toFloat()
        h = inputHeight.toFloat()
        return Size(inputWidth, inputHeight)
    }

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        try {
            program.use()
            program.setSamplerTexIdUniform("uTex", inputTexId, 0)
            program.setFloatUniform("uW", w)
            program.setFloatUniform("uH", h)
            program.setFloatUniform("uBlock", maxOf(1f, e.block))
            program.bindAttributesAndUniforms()
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        } catch (ex: GlUtil.GlException) {
            throw VideoFrameProcessingException(ex, presentationTimeUs)
        }
    }

    override fun release() {
        super.release()
        try { program.delete() } catch (_: GlUtil.GlException) {}
    }

    companion object {
        const val FRAGMENT = """
precision highp float;
uniform sampler2D uTex;
uniform float uW;
uniform float uH;
uniform float uBlock;
varying vec2 vTexCoord;

void main() {
  vec2 size = vec2(uW, uH);
  // Blocks are counted from the top left corner, like the other apps do.
  vec2 p = vec2(vTexCoord.x, 1.0 - vTexCoord.y) * size;
  vec2 c = (floor(p / uBlock) + 0.5) * uBlock;
  float q = uBlock * 0.25;
  vec3 col = vec3(0.0);
  for (int i = 0; i < 2; i++) {
    for (int j = 0; j < 2; j++) {
      vec2 s = c + vec2(i == 0 ? -q : q, j == 0 ? -q : q);
      s = clamp(s, vec2(0.5), size - 0.5) / size;
      col += texture2D(uTex, vec2(s.x, 1.0 - s.y)).rgb;
    }
  }
  gl_FragColor = vec4(col * 0.25, 1.0);
}
"""
    }
}

// ---------------------------------------------------------------------------------------------
// 360° reframe: equirectangular picture -> a normal view (rectilinear), a fisheye look or a tiny
// planet (stereographic, looking down), at the output size. Same maths as the iPhone engine.
// ---------------------------------------------------------------------------------------------

class View360Effect(val view: View360, val width: Int, val height: Int) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram = View360Program(this, useHdr)
}

private class View360Program(private val e: View360Effect, useHdr: Boolean) :
    BaseGlShaderProgram(/* useHighPrecisionColorComponents= */ useHdr, /* texturePoolCapacity= */ 1) {

    private val program: GlProgram = try {
        GlProgram(FrameProgram.VERTEX, FRAGMENT)
    } catch (ex: GlUtil.GlException) {
        throw VideoFrameProcessingException(ex)
    }

    init {
        program.setBufferAttribute(
            "aFramePosition", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE,
        )
    }

    override fun configure(inputWidth: Int, inputHeight: Int): Size = Size(e.width, e.height)

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        try {
            val v = e.view
            val planet = v.mode == "planet"
            val mode = when (v.mode) { "wide" -> 1f; "planet" -> 2f; else -> 0f }
            val hfov = if (v.mode == "wide") minOf(170f, v.fov * 1.5f) else minOf(170f, v.fov)
            program.use()
            program.setSamplerTexIdUniform("uTex", inputTexId, 0)
            program.setFloatUniform("uAspect", e.width.toFloat() / e.height)
            program.setFloatUniform("uMode", mode)
            program.setFloatUniform("uHalfFov", Math.toRadians(hfov / 2.0).toFloat())
            program.setFloatUniform("uYaw", Math.toRadians(v.yaw.toDouble()).toFloat())
            program.setFloatUniform("uPitch", Math.toRadians((if (planet) v.pitch - 90f else v.pitch).toDouble()).toFloat())
            program.setFloatUniform("uRoll", Math.toRadians(v.roll.toDouble()).toFloat())
            program.bindAttributesAndUniforms()
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        } catch (ex: GlUtil.GlException) {
            throw VideoFrameProcessingException(ex, presentationTimeUs)
        }
    }

    override fun release() {
        super.release()
        try { program.delete() } catch (_: GlUtil.GlException) {}
    }

    companion object {
        const val FRAGMENT = """
precision highp float;
uniform sampler2D uTex;
uniform float uAspect;
uniform float uMode;     // 0 normal view, 1 fisheye look, 2 tiny planet
uniform float uHalfFov;  // half the horizontal field of view (radians)
uniform float uYaw;
uniform float uPitch;
uniform float uRoll;
varying vec2 vTexCoord;
const float PI = 3.14159265;

void main() {
  vec2 p = vTexCoord * 2.0 - 1.0;          // -1..1, y up
  vec3 d;
  if (uMode < 0.5) {
    float k = tan(uHalfFov);
    d = normalize(vec3(p.x * k, p.y * k / uAspect, 1.0));
  } else {
    vec2 q = uMode > 1.5 ? p * vec2(max(uAspect, 1.0), max(1.0 / uAspect, 1.0)) : vec2(p.x, p.y / uAspect);
    float r = length(q);
    // Fisheye: angle grows with the distance from the centre. Planet: stereographic, 300 degrees across.
    float th = uMode > 1.5 ? 2.0 * atan(r * tan(radians(75.0))) : r * uHalfFov;
    vec2 dir = r > 1e-6 ? q / r : vec2(0.0);
    d = vec3(sin(th) * dir, cos(th));
  }
  // Tilt, then look up / down, then left / right.
  float cr = cos(uRoll), sr = sin(uRoll);
  d = vec3(d.x * cr - d.y * sr, d.x * sr + d.y * cr, d.z);
  float cp = cos(uPitch), sp = sin(uPitch);
  d = vec3(d.x, d.y * cp + d.z * sp, -d.y * sp + d.z * cp);
  float cy = cos(uYaw), sy = sin(uYaw);
  d = vec3(d.x * cy + d.z * sy, d.y, -d.x * sy + d.z * cy);
  float lon = atan(d.x, d.z);
  float lat = asin(clamp(d.y, -1.0, 1.0));
  vec2 uv = vec2(fract(0.5 + lon / (2.0 * PI)), clamp(0.5 + lat / PI, 0.0, 1.0));
  gl_FragColor = vec4(texture2D(uTex, uv).rgb, 1.0);
}
"""
    }
}

// ---------------------------------------------------------------------------------------------
// Audio: gain from a curve on the output timeline (volume, fades, crossfades, ducking).
// ---------------------------------------------------------------------------------------------

class GainProcessor(private val startMs: Long, private val speed: Float, private val curve: Curve) : BaseAudioProcessor() {
    private var frames = 0L
    private var offsetUs = 0L

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) {
            throw AudioProcessor.UnhandledAudioFormatException(inputAudioFormat)
        }
        return inputAudioFormat
    }

    override fun onFlush(streamMetadata: AudioProcessor.StreamMetadata) {
        frames = 0
        offsetUs = streamMetadata.positionOffsetUs
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val fmt = inputAudioFormat
        val frameBytes = fmt.bytesPerFrame
        val count = inputBuffer.remaining() / frameBytes
        if (count == 0) return
        val out = replaceOutputBuffer(count * frameBytes)
        val float = fmt.encoding == C.ENCODING_PCM_FLOAT
        val base = startMs + offsetUs / 1000.0 / speed
        for (i in 0 until count) {
            val g = curve.at(base + (frames + i) * 1000.0 / fmt.sampleRate)
            for (c in 0 until fmt.channelCount) {
                if (float) {
                    out.putFloat(inputBuffer.float * g)
                } else {
                    out.putShort((inputBuffer.short * g).toInt().coerceIn(-32768, 32767).toShort())
                }
            }
        }
        frames += count
        out.flip()
    }
}

// ---------------------------------------------------------------------------------------------
// Whole-frame effects on the output timeline.
// ---------------------------------------------------------------------------------------------

/** Zoom / pan windows (Ken Burns, crop). */
class ZoomTransform(private val zooms: List<ZoomSpec>) : MatrixTransformation {
    override fun getMatrix(presentationTimeUs: Long): Matrix {
        val ms = presentationTimeUs / 1000.0
        val z = zooms.firstOrNull { it.window.contains(ms) } ?: return Matrix()
        val p = ease(z.window.progress(ms))
        val s = maxOf(1f, lerp(z.s0, z.s1, p))
        val x = lerp(z.x0, z.x1, p)
        val y = lerp(z.y0, z.y1, p)
        return Matrix().apply {
            postScale(s, s)
            postTranslate(-x * (s - 1), y * (s - 1))   // normalised device coordinates (y up)
        }
    }
}

/** Shake correction for stabilized clips, on the output timeline. */
class StabTransform(private val segments: List<SegSpec>) : MatrixTransformation {
    override fun getMatrix(presentationTimeUs: Long): Matrix {
        val ms = presentationTimeUs / 1000.0
        val s = segments.firstOrNull { ms >= it.startMs && ms < it.endMs } ?: return Matrix()
        val stab = s.stab ?: return Matrix()
        val src = s.inMs + (ms - s.startMs) * (if (s.image) 1f else s.speed)
        val (cx, cy) = stab.at(src)
        val z = stab.zoom
        return Matrix().apply {
            postScale(z, z)
            postTranslate(2 * cx * z, -2 * cy * z)   // normalised device coordinates (y up)
        }
    }
}

/** Fade to / from black (or white) windows. */
class FadeOverlay(private val fades: List<BlackSpec>, private val white: Boolean, width: Int, height: Int) : BitmapOverlay() {
    private val bitmap = Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888).apply {
        eraseColor(if (white) Color.WHITE else Color.BLACK)
    }
    private val sx = width / 16f + 1
    private val sy = height / 16f + 1

    override fun getBitmap(presentationTimeUs: Long) = bitmap

    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val ms = presentationTimeUs / 1000.0
        var a = 0f
        for (f in fades) if (f.white == white && f.window.contains(ms)) a = maxOf(a, lerp(f.from, f.to, f.window.progress(ms)))
        return StaticOverlaySettings.Builder().setScale(sx, sy).setAlphaScale(a.coerceIn(0f, 1f)).build()
    }
}

/** A text PNG with its timing and animation, centred on (x, y). */
class TextOverlayEffect(private val bitmap: Bitmap, private val t: TextSpec, private val baseScale: Float) : BitmapOverlay() {
    private val hidden = StaticOverlaySettings.Builder().setAlphaScale(0f).build()

    override fun getBitmap(presentationTimeUs: Long) = bitmap

    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val ms = presentationTimeUs / 1000.0
        if (ms < t.startMs || ms >= t.endMs) return hidden
        val a = textAnimAt(t, ms)
        val x = t.x + a.dx
        val y = t.y + a.dy
        return StaticOverlaySettings.Builder()
            .setBackgroundFrameAnchor(x * 2 - 1, 1 - y * 2)
            .setScale(baseScale * a.scale, baseScale * a.scale)
            .setAlphaScale(a.opacity.coerceIn(0f, 1f))
            .build()
    }
}

// ---------------------------------------------------------------------------------------------
// Layers: how each video sequence is drawn over time. Input 0 is drawn on top.
// ---------------------------------------------------------------------------------------------

sealed class Layer {
    abstract fun at(ms: Double): OverlaySettings

    protected val hidden: OverlaySettings = StaticOverlaySettings.Builder().setAlphaScale(0f).build()

    class Overlay(private val o: OverlaySpec) : Layer() {
        private val shown = StaticOverlaySettings.Builder()
            .setBackgroundFrameAnchor(o.x * 2 - 1, 1 - o.y * 2)
            .setAlphaScale(o.opacity.coerceIn(0f, 1f))
            .build()

        override fun at(ms: Double) = if (ms >= o.startMs && ms < o.endMs) shown else hidden
    }

    /** One of the two main-track layers used when clips overlap in transitions. */
    class Main(private val index: Int, private val segments: List<SegSpec>, private val transitions: List<TransitionSpec>) : Layer() {
        private val full = StaticOverlaySettings.Builder().build()

        override fun at(ms: Double): OverlaySettings {
            if (segments.none { ms >= it.startMs && ms < it.endMs }) return hidden
            if (index != 0) return full   // the lower layer just shows; the top layer animates
            val tr = transitions.firstOrNull { it.window.contains(ms) } ?: return full
            val p = ease(tr.window.progress(ms))
            val outgoing = tr.fromLayer == 0
            val b = StaticOverlaySettings.Builder()
            when (tr.type) {
                "slideLeft" -> b.setBackgroundFrameAnchor(if (outgoing) -2 * p else 2 * (1 - p), 0f)
                "slideRight" -> b.setBackgroundFrameAnchor(if (outgoing) 2 * p else -2 * (1 - p), 0f)
                "slideUp" -> b.setBackgroundFrameAnchor(0f, if (outgoing) 2 * p else -2 * (1 - p))
                "zoom" -> {
                    val s = if (outgoing) 1 + 0.6f * p else 0.6f + 0.4f * p
                    b.setScale(s, s).setAlphaScale(if (outgoing) 1 - p else p)
                }
                "black", "white" -> b.setAlphaScale(if (outgoing == (p < 0.5f)) 1f else 0f)
                else -> b.setAlphaScale(if (outgoing) 1 - p else p)   // dissolve
            }
            return b.build()
        }
    }
}

class LayerSettings(private val width: Int, private val height: Int, private val layers: List<Layer>) : VideoCompositorSettings {
    override fun getOutputSize(inputSizes: List<Size>) = Size(width, height)
    override fun getOverlaySettings(inputId: Int, presentationTimeUs: Long): OverlaySettings =
        layers.getOrNull(inputId)?.at(presentationTimeUs / 1000.0) ?: StaticOverlaySettings.Builder().build()
}
