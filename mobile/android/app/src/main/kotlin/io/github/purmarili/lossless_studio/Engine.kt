@file:OptIn(UnstableApi::class)

package io.github.purmarili.lossless_studio

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** The bridge between the Flutter UI and the native video engine. */
class Engine(private val activity: FlutterFragmentActivity, flutterEngine: FlutterEngine) :
    MethodChannel.MethodCallHandler {

    private val ctx = activity.applicationContext
    private val messenger = flutterEngine.dartExecutor.binaryMessenger
    private val channel = MethodChannel(messenger, "lossless_studio/engine")
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newFixedThreadPool(3)
    private var sink: EventChannel.EventSink? = null
    private val preview = Preview(ctx, flutterEngine.renderer) { emit(it) }
    private var exporter: Exporter? = null
    private var pendingPick: MethodChannel.Result? = null
    private var pendingPermission: MethodChannel.Result? = null
    private val recorder = VoiceRecorder(ctx)
    private val frames = FrameReader()
    private val askMic: ActivityResultLauncher<String> =
        activity.activityResultRegistry.register("ls_mic", ActivityResultContracts.RequestPermission()) { granted ->
            pendingPermission?.success(granted)
            pendingPermission = null
        }

    private val askNotify: ActivityResultLauncher<String> =
        activity.activityResultRegistry.register("ls_notify", ActivityResultContracts.RequestPermission()) { }

    @Volatile private var inBackground = false

    private val pickVisual: ActivityResultLauncher<PickVisualMediaRequest> =
        activity.activityResultRegistry.register("ls_pick_visual", ActivityResultContracts.PickMultipleVisualMedia(100)) {
            onPicked(it)
        }
    private val pickAudio: ActivityResultLauncher<Array<String>> =
        activity.activityResultRegistry.register("ls_pick_audio", ActivityResultContracts.OpenDocument()) {
            onPicked(listOfNotNull(it))
        }

    init {
        channel.setMethodCallHandler(this)
        EventChannel(messenger, "lossless_studio/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
    }

    private fun emit(event: Map<String, Any?>) {
        if (Looper.myLooper() == Looper.getMainLooper()) sink?.success(event) else main.post { sink?.success(event) }
    }

    /** Runs [work] off the main thread and answers on the main thread. */
    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        io.execute {
            try {
                val v = work()
                main.post { result.success(v) }
            } catch (e: Throwable) {   // also OutOfMemoryError: report it instead of crashing
                main.post { result.error("engine", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun onPicked(uris: List<Uri>) {
        val result = pendingPick ?: return
        pendingPick = null
        background(result) {
            uris.mapNotNull { uri ->
                try {
                    ctx.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                } catch (_: Exception) {
                    // Not every provider grants lasting access; the URI still works this session.
                }
                try { Media.import(ctx, uri).toMap() } catch (_: Exception) { null }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            handle(call, result)
        } catch (e: Throwable) {
            result.error("engine", e.message ?: e.toString(), null)
        }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickMedia" -> {
                pendingPick?.success(emptyList<Any>())
                pendingPick = result
                pickVisual.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
            }
            "importPath" -> {
                // What the pickers return, for a file path (used by the automated tests).
                val file = java.io.File(call.argument<String>("path")!!)
                background(result) { Media.import(ctx, Uri.fromFile(file)).toMap() }
            }
            "pickAudio" -> {
                pendingPick?.success(emptyList<Any>())
                pendingPick = result
                pickAudio.launch(arrayOf("audio/*"))
            }
            "probe" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                background(result) { Media.probe(ctx, uri).toMap() + ("size" to Media.fileSize(ctx, uri)) }
            }
            "thumbnails" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                val image = call.argument<Boolean>("image") ?: false
                val times = call.argument<List<Number>>("timesMs")!!.map { it.toLong() }
                val w = call.argument<Int>("maxWidth") ?: 160
                val h = call.argument<Int>("maxHeight") ?: 160
                background(result) { Media.thumbnails(ctx, uri, image, times, w, h) }
            }
            "cleanupMedia" -> result.success(null)
            "captions.hasModel" -> result.success(Captions.hasModel(ctx, call.argument<String>("model") ?: "base"))
            "captions.download" -> {
                val model = call.argument<String>("model") ?: "base"
                background(result) {
                    Captions.download(ctx, model) { emit(mapOf("type" to "modelProgress", "progress" to it)) }
                    true
                }
            }
            "captions.run" -> {
                val sources = org.json.JSONArray(call.argument<String>("sources")!!)
                val model = call.argument<String>("model") ?: "base"
                val language = call.argument<String>("language") ?: "auto"
                background(result) {
                    Captions.run(ctx, sources, model, language) { emit(mapOf("type" to "captionProgress", "progress" to it)) }
                }
            }
            "captions.cancel" -> { if (Native.available) Native.cancel(); result.success(null) }
            "stabilize" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                background(result) {
                    Stabilizer.analyze(ctx, uri) { emit(mapOf("type" to "stabProgress", "progress" to it)) }.toString()
                }
            }
            "freezeFrame" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                val ms = call.argument<Number>("timeMs")!!.toLong()
                background(result) { FreezeFrame.capture(ctx, uri, ms).toMap() }
            }
            "reverse" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                val inMs = call.argument<Number>("inMs")!!.toLong()
                val outMs = call.argument<Number>("outMs")!!.toLong()
                background(result) {
                    Reverser.reverse(ctx, uri, inMs, outMs) { emit(mapOf("type" to "reverseProgress", "progress" to it)) }.toMap()
                }
            }
            "voice.permission" -> {
                if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    result.success(true)
                } else {
                    pendingPermission?.success(false)
                    pendingPermission = result
                    askMic.launch(Manifest.permission.RECORD_AUDIO)
                }
            }
            "voice.start" -> { recorder.start(); result.success(null) }
            "voice.stop" -> result.success(recorder.stop()?.toMap())
            "voice.cancel" -> { recorder.cancel(); result.success(null) }
            "preview.volume" -> { preview.setVolume((call.argument<Number>("volume") ?: 1).toFloat()); result.success(null) }   // Android uses gallery URIs in place; no copies
            "preview.texture" -> result.success(preview.textureId)
            "preview.set" -> {
                val json = call.argument<String>("project")!!
                val spec = ProjectSpec.parse(json)
                preview.setProject(
                    json, spec, call.argument<Int>("w")!!, call.argument<Int>("h")!!,
                    (call.argument<Number>("positionMs") ?: 0).toLong(), call.argument<Boolean>("play") ?: false,
                )
                result.success(null)
            }
            "preview.play" -> { preview.play(); result.success(null) }
            "preview.pause" -> { preview.pause(); result.success(null) }
            "preview.seek" -> { preview.seek(call.argument<Number>("ms")!!.toLong()); result.success(null) }
            "preview.scrubbing" -> { preview.setScrubbing(call.argument<Boolean>("on") ?: false); result.success(null) }
            "plan" -> {
                val spec = ProjectSpec.parse(call.argument<String>("project")!!)
                background(result) {
                    val p = Planner.plan(ctx, spec)
                    mapOf("mode" to p.mode.name.lowercase(), "reason" to p.reason)
                }
            }
            "export" -> {
                val spec = ProjectSpec.parse(call.argument<String>("project")!!)
                val name = call.argument<String>("name") ?: "LosslessStudio_${System.currentTimeMillis()}.mp4"
                // toFile: the video is only a step on the way (a GIF is made from it). It is not
                // saved to the gallery, and the service keeps running until "exportEnd".
                val toFile = call.argument<Boolean>("toFile") ?: false
                exporter?.cancel()
                preview.pause()
                keepAwake(true)
                // Goes on after the user leaves the app (see ExportService).
                askNotifications()
                ExportService.start(ctx, name.substringBeforeLast('.'))
                exporter = Exporter(ctx, spec,
                    onProgress = {
                        ExportService.progress(it)
                        emit(mapOf("type" to "exportProgress", "progress" to it))
                    },
                    onDone = { file, how ->
                        if (toFile) {
                            emit(mapOf("type" to "exportDone", "uri" to Uri.fromFile(file).toString(), "how" to how))
                        } else io.execute {
                            try {
                                val uri = Media.saveToGallery(ctx, file, name)
                                file.delete()
                                keepAwake(false)
                                ExportService.stop(ctx, finished = inBackground)
                                emit(mapOf("type" to "exportDone", "uri" to uri.toString(), "how" to how))
                            } catch (e: Exception) {
                                val message = if (outOfSpace(e)) NO_SPACE else (e.message ?: e.toString())
                                keepAwake(false)
                                ExportService.stop(ctx, error = if (inBackground) message else null)
                                emit(mapOf("type" to "exportError", "message" to message))
                            }
                        }
                    },
                    onError = {
                        keepAwake(false)
                        ExportService.stop(ctx, error = if (inBackground) it else null)
                        emit(mapOf("type" to "exportError", "message" to it))
                    },
                    forceSdr = toFile,
                ).also { it.start() }
                result.success(null)
            }
            "frame" -> {
                val uri = call.argument<String>("uri")!!
                val ms = call.argument<Number>("timeMs")!!.toLong()
                val w = call.argument<Int>("w")!!
                val h = call.argument<Int>("h")!!
                background(result) { frames.rgba(ctx, Uri.parse(uri), ms, w, h) }
            }
            "frameClose" -> background(result) { frames.close(); null }
            "saveImage" -> {
                val file = java.io.File(Uri.parse(call.argument<String>("uri")!!).path!!)
                val name = call.argument<String>("name")!!
                background(result) {
                    try {
                        Media.saveImageToGallery(ctx, file, name, "image/gif").toString()
                    } catch (e: Exception) {
                        throw if (outOfSpace(e)) IllegalStateException(NO_SPACE) else e
                    }
                }
            }
            "exportNote" -> {
                ExportService.progress(call.argument<Number>("progress")!!.toDouble())
                result.success(null)
            }
            "exportEnd" -> {
                // The end of an export that went on after its video step (see "toFile").
                val error = call.argument<String>("error")
                val finished = call.argument<Boolean>("finished") ?: false
                keepAwake(false)
                frames.close()
                ExportService.stop(ctx, finished = finished && inBackground, error = if (inBackground) error else null)
                java.io.File(ctx.cacheDir, "export").listFiles()?.forEach { it.delete() }
                result.success(null)
            }
            "storage" -> background(result) { mapOf("free" to Media.freeBytes(ctx)) }
            "cancelExport" -> {
                keepAwake(false)
                ExportService.stop(ctx)
                exporter?.cancel()
                exporter = null
                result.success(null)
            }
            "share" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                val mime = call.argument<String>("mime") ?: "video/mp4"
                val send = Intent(Intent.ACTION_SEND).apply {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                activity.startActivity(Intent.createChooser(send, null))
                result.success(null)
            }
            "open" -> {
                val uri = Uri.parse(call.argument<String>("uri"))
                val mime = call.argument<String>("mime") ?: "video/mp4"
                try {
                    activity.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                } catch (_: android.content.ActivityNotFoundException) {
                    return result.error("engine", "No app on this phone can open this file", null)
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** The screen stays on while an export runs, so the phone does not fall asleep half-way. */
    private fun keepAwake(on: Boolean) {
        main.post {
            val flag = android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
            if (on) activity.window.addFlags(flag) else activity.window.clearFlags(flag)
        }
    }

    /** The app went to the background: stop the preview's picture and sound. */
    fun onBackground() {
        inBackground = true
        preview.pause()
    }

    fun onForeground() {
        inBackground = false
    }

    /** Asks once to show notifications (Android 13+), for the export's progress. */
    private fun askNotifications() {
        if (android.os.Build.VERSION.SDK_INT < 33) return
        val granted = ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        val prefs = ctx.getSharedPreferences("engine", android.content.Context.MODE_PRIVATE)
        if (granted || prefs.getBoolean("askedNotifications", false)) return
        prefs.edit().putBoolean("askedNotifications", true).apply()
        try {
            askNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
        } catch (_: Exception) {
        }
    }

    fun dispose() {
        exporter?.cancel()
        ExportService.stop(ctx)
        frames.close()
        preview.release()
        pickVisual.unregister()
        pickAudio.unregister()
        askMic.unregister()
        askNotify.unregister()
        recorder.cancel()
        channel.setMethodCallHandler(null)
        io.shutdown()
    }
}
