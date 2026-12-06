package dev.dariowskii.video_encoder_benchmark

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Benchmark only: receives RGBA frames over a method channel, the
        // way a method-channel encoder plugin does, and drops them.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "benchmark/sink")
            .setMethodCallHandler { call, result ->
                val rgba = call.argument<ByteArray>("rgba")
                result.success(rgba?.size ?: 0)
            }
    }
}
