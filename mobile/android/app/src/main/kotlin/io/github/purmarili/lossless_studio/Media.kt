package io.github.purmarili.lossless_studio

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.exifinterface.media.ExifInterface
import java.io.ByteArrayOutputStream
import java.io.File

/** What the app needs to know about one picked file. Sent to Dart as a map. */
data class MediaInfo(
    val uri: String,
    val name: String,
    val kind: String,              // "video" | "image" | "audio"
    val durationMs: Long,
    val width: Int,                // display size (rotation applied)
    val height: Int,
    val rotation: Int,
    val hasAudio: Boolean,
    val videoMime: String?,
    val audioMime: String?,
    val sampleRate: Int,
    val channels: Int,
    val fps: Float,
    val hdr: Boolean,
    val bitrate: Int,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "uri" to uri, "name" to name, "kind" to kind, "durationMs" to durationMs,
        "width" to width, "height" to height, "rotation" to rotation, "hasAudio" to hasAudio,
        "videoMime" to videoMime, "audioMime" to audioMime, "sampleRate" to sampleRate,
        "channels" to channels, "fps" to fps.toDouble(), "hdr" to hdr, "bitrate" to bitrate,
    )
}

object Media {

    fun displayName(ctx: Context, uri: Uri): String {
        try {
            ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst() && !c.isNull(0)) return c.getString(0)
            }
        } catch (_: Exception) {
        }
        return uri.lastPathSegment ?: "media"
    }

    /**
     * What the pickers return for [uri]: its properties, or for an animated GIF the video clip
     * it is turned into (see [GifVideo]).
     */
    fun import(ctx: Context, uri: Uri): MediaInfo {
        val name = displayName(ctx, uri)
        if (ctx.contentResolver.getType(uri) == "image/gif" || name.lowercase().endsWith(".gif")) {
            GifVideo.convert(ctx, uri, name)?.let { return it }
        }
        return probe(ctx, uri)
    }

    fun probe(ctx: Context, uri: Uri): MediaInfo {
        val type = ctx.contentResolver.getType(uri) ?: ""
        val name = displayName(ctx, uri)
        val lower = name.lowercase()
        val isImage = type.startsWith("image/") ||
            listOf(".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp", ".gif").any { lower.endsWith(it) }
        if (isImage) return probeImage(ctx, uri, name)

        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(ctx, uri)
            fun meta(key: Int) = r.extractMetadata(key)
            val duration = meta(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val hasVideo = meta(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) == "yes"
            val hasAudio = meta(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) == "yes"
            val w = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val h = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rot = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            val bitrate = meta(MediaMetadataRetriever.METADATA_KEY_BITRATE)?.toIntOrNull() ?: 0
            var vMime: String? = null
            var aMime: String? = null
            var rate = 0
            var ch = 0
            var fps = 0f
            var hdr = false
            val ex = MediaExtractor()
            try {
                ex.setDataSource(ctx, uri, null)
                for (i in 0 until ex.trackCount) {
                    val f = ex.getTrackFormat(i)
                    val m = f.getString(MediaFormat.KEY_MIME) ?: continue
                    if (m.startsWith("video/") && vMime == null) {
                        vMime = m
                        if (f.containsKey(MediaFormat.KEY_FRAME_RATE)) {
                            fps = try { f.getInteger(MediaFormat.KEY_FRAME_RATE).toFloat() } catch (_: Exception) { f.getFloat(MediaFormat.KEY_FRAME_RATE) }
                        }
                        if (f.containsKey(MediaFormat.KEY_COLOR_TRANSFER)) {
                            val t = f.getInteger(MediaFormat.KEY_COLOR_TRANSFER)
                            hdr = t == MediaFormat.COLOR_TRANSFER_ST2084 || t == MediaFormat.COLOR_TRANSFER_HLG
                        }
                    } else if (m.startsWith("audio/") && aMime == null) {
                        aMime = m
                        rate = f.getIntOrZero(MediaFormat.KEY_SAMPLE_RATE)
                        ch = f.getIntOrZero(MediaFormat.KEY_CHANNEL_COUNT)
                    }
                }
            } catch (_: Exception) {
            } finally {
                ex.release()
            }
            val swap = rot == 90 || rot == 270
            return MediaInfo(
                uri.toString(), name, if (hasVideo) "video" else "audio", duration,
                if (swap) h else w, if (swap) w else h, rot, hasAudio, vMime, aMime, rate, ch, fps, hdr, bitrate,
            )
        } finally {
            r.release()
        }
    }

    private fun MediaFormat.getIntOrZero(key: String) = if (containsKey(key)) getInteger(key) else 0

    private fun exifRotation(ctx: Context, uri: Uri): Int = try {
        ctx.contentResolver.openInputStream(uri)?.use { ExifInterface(it).rotationDegrees } ?: 0
    } catch (_: Exception) {
        0
    }

    private fun probeImage(ctx: Context, uri: Uri, name: String): MediaInfo {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        ctx.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, o) }
        val rot = exifRotation(ctx, uri)
        val swap = rot == 90 || rot == 270
        val w = if (swap) o.outHeight else o.outWidth
        val h = if (swap) o.outWidth else o.outHeight
        return MediaInfo(uri.toString(), name, "image", 0, w, h, 0, false, null, null, 0, 0, 30f, false, 0)
    }

    /** Upright image scaled so its longer side is at most [maxSide]. */
    fun loadImage(ctx: Context, uri: Uri, maxSide: Int): Bitmap? {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        ctx.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, o) }
        var sample = 1
        while (maxOf(o.outWidth, o.outHeight) / (sample * 2) >= maxSide) sample *= 2
        val bmp = ctx.contentResolver.openInputStream(uri)?.use {
            BitmapFactory.decodeStream(it, null, BitmapFactory.Options().apply { inSampleSize = sample })
        } ?: return null
        val rot = exifRotation(ctx, uri)
        val scale = minOf(1f, maxSide.toFloat() / maxOf(bmp.width, bmp.height))
        if (rot == 0 && scale >= 1f) return bmp
        val m = Matrix().apply { postScale(scale, scale); postRotate(rot.toFloat()) }
        return Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, m, true)
    }

    /** JPEG thumbnails at the given times (one per entry), each fitting [maxW] x [maxH]. */
    fun thumbnails(ctx: Context, uri: Uri, image: Boolean, timesMs: List<Long>, maxW: Int, maxH: Int): List<ByteArray?> {
        if (image) {
            val bmp = loadImage(ctx, uri, maxOf(maxW, maxH)) ?: return timesMs.map { null }
            val jpg = jpeg(bmp)
            return timesMs.map { jpg }
        }
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(ctx, uri)
            return timesMs.map { t ->
                try {
                    r.getScaledFrameAtTime(t * 1000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, maxW, maxH)?.let { jpeg(it) }
                } catch (_: Exception) {
                    null
                }
            }
        } catch (_: Exception) {
            return timesMs.map { null }
        } finally {
            r.release()
        }
    }

    private fun jpeg(b: Bitmap): ByteArray = ByteArrayOutputStream().use {
        b.compress(Bitmap.CompressFormat.JPEG, 80, it)
        it.toByteArray()
    }

    /** True when [timeMs] is a keyframe, so a copy can start there without re-encoding. */
    fun isKeyframe(ctx: Context, uri: Uri, timeMs: Long): Boolean {
        if (timeMs <= 0) return true
        val ex = MediaExtractor()
        try {
            ex.setDataSource(ctx, uri, null)
            for (i in 0 until ex.trackCount) {
                if (ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true) {
                    ex.selectTrack(i)
                    ex.seekTo(timeMs * 1000, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
                    return kotlin.math.abs(ex.sampleTime - timeMs * 1000) < 1000
                }
            }
            return false
        } catch (_: Exception) {
            return false
        } finally {
            ex.release()
        }
    }

    /** Size of the file behind [uri] in bytes, 0 when it cannot be told. */
    fun fileSize(ctx: Context, uri: Uri): Long {
        try {
            if (uri.scheme == "file") return File(uri.path ?: return 0).length()
            ctx.contentResolver.openAssetFileDescriptor(uri, "r")?.use { if (it.length > 0) return it.length }
            ctx.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst() && !c.isNull(0)) return c.getLong(0)
            }
        } catch (_: Exception) {
        }
        return 0
    }

    /** Free bytes where the app keeps its files (exports are written there before they are saved). */
    fun freeBytes(ctx: Context): Long = try {
        android.os.StatFs(ctx.filesDir.path).availableBytes
    } catch (_: Exception) {
        -1L
    }

    /** Copies [file] into Movies/Lossless Studio and returns its gallery URI. */
    fun saveToGallery(ctx: Context, file: File, displayName: String): Uri {
        val resolver = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Video.Media.DISPLAY_NAME, displayName)
            put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
            put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/Lossless Studio")
            put(MediaStore.Video.Media.IS_PENDING, 1)
        }
        val collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values) ?: throw IllegalStateException("Could not create the gallery file")
        try {
            resolver.openOutputStream(uri)?.use { out -> file.inputStream().use { it.copyTo(out, 1 shl 20) } }
                ?: throw IllegalStateException("Could not write the gallery file")
            values.clear()
            values.put(MediaStore.Video.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return uri
    }

    /** Copies a picture [file] (a GIF) into Pictures/Lossless Studio and returns its gallery URI. */
    fun saveImageToGallery(ctx: Context, file: File, displayName: String, mime: String): Uri {
        val resolver = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/Lossless Studio")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values) ?: throw IllegalStateException("Could not create the gallery file")
        try {
            resolver.openOutputStream(uri)?.use { out -> file.inputStream().use { it.copyTo(out, 1 shl 20) } }
                ?: throw IllegalStateException("Could not write the gallery file")
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return uri
    }
}
