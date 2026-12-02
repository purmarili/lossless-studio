package io.github.purmarili.lossless_studio

import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

/** FlutterFragmentActivity (a ComponentActivity) so the engine can use the system photo picker. */
class MainActivity : FlutterFragmentActivity() {
    private var engine: Engine? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        engine = Engine(this, flutterEngine)
    }

    override fun onStart() {
        super.onStart()
        engine?.onForeground()
    }

    override fun onStop() {
        engine?.onBackground()
        super.onStop()
    }

    override fun onDestroy() {
        engine?.dispose()
        engine = null
        super.onDestroy()
    }
}
