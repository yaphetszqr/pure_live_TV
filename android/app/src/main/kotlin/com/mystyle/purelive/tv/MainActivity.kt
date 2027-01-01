package com.mystyle.purelive.tv
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var nativeHttpChannel: NativeHttpChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (nativeHttpChannel == null) {
            nativeHttpChannel = NativeHttpChannel(flutterEngine.dartExecutor.binaryMessenger)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            NativeVideoExitAnimator.registerChannel(flutterEngine.dartExecutor.binaryMessenger)
        }
        flutterEngine.platformViewsController.registry.registerViewFactory(
            NativeVideoSurfaceFactory.VIEW_TYPE,
            NativeVideoSurfaceFactory(flutterEngine.dartExecutor.binaryMessenger),
        )
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            NativeVideoExitAnimator.cancelCurrent()
        }
        nativeHttpChannel?.dispose()
        nativeHttpChannel = null
        super.onDestroy()
    }
}
