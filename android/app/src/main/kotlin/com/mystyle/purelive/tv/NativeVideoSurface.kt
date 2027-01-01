package com.mystyle.purelive.tv

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Choreographer
import android.view.Surface
import android.view.SurfaceControl
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import androidx.annotation.RequiresApi
import com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Native hardware video layer for mpv (`lib/player/native/native_video_output.dart`).
 *
 * On Android 14+ with HCPP enabled, video renders into an owned
 * [SurfaceControl] hierarchy reparented onto the Activity's root surface
 * control (layer +1, above FlutterSurfaceView at -2 and below Flutter Overlay
 * Surface at +1000). On room exit, Flutter unmounts the PlatformView
 * immediately so Home renders at 60 FPS while [NativeVideoExitAnimator] shrinks
 * and fades the live hardware video layer to the bottom-left corner via
 * [Choreographer] + [SurfaceControl.Transaction] with zero View relayouts.
 *
 * On older Android versions or Skia builds (where HCPP is unavailable), falls
 * back to a [SurfaceView] embedded with Hybrid Composition.
 */
class NativeVideoSurfaceFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val channel = MethodChannel(messenger, "$VIEW_TYPE/$viewId")
        val useHcpp = (args as? Map<*, *>)?.get("hcpp") == true
        return if (useHcpp && Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            SurfaceControlVideoView(context, channel)
        } else {
            LegacySurfaceVideoView(context, channel)
        }
    }

    companion object {
        const val VIEW_TYPE = "purelive/native_video_surface"
        const val EXIT_CHANNEL = "purelive/native_video_exit"
    }
}

/**
 * Drives the shrink-to-bottom-left hardware exit animation on an owned
 * [SurfaceControl] hierarchy independently of Flutter's PlatformView layout.
 *
 * Exit runs in two phases so Home is guaranteed to be presented underneath
 * before the first shrunken frame draws:
 * 1. [prepare] takes ownership of the live hardware layers, lifts them above
 *    Flutter's overlay surface (hiding any frozen danmaku immediately), and
 *    holds them full-screen while Flutter unmounts the PlatformView and paints
 *    Home onto FlutterSurfaceView.
 * 2. [begin] starts the Choreographer shrink + fade once Home's frame is
 *    presented (with an automatic 250 ms fallback timer so the layer can never
 *    stall full-screen).
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
object NativeVideoExitAnimator {
    private val mainHandler = Handler(Looper.getMainLooper())
    // Exact match to Flutter's Curves.easeInOut (Cubic(0.42, 0.0, 0.58, 1.0)).
    private val easeInOut = PathInterpolator(0.42f, 0f, 0.58f, 1f)
    private var active: ExitSession? = null

    fun registerChannel(messenger: BinaryMessenger) {
        MethodChannel(messenger, NativeVideoSurfaceFactory.EXIT_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "begin" -> {
                    val map = call.arguments as? Map<*, *>
                    val durationMs = (map?.get("durationMs") as? Number)?.toLong() ?: 400L
                    begin(durationMs)
                    result.success(null)
                }
                "cancel" -> {
                    cancelCurrent()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun prepare(
        containerSc: SurfaceControl,
        bgSc: SurfaceControl,
        bgSurface: Surface,
        bufferSc: SurfaceControl,
        videoSurface: Surface,
        wid: Long,
        viewportHeight: Float,
        fallbackDurationMs: Long,
        onFinished: () -> Unit,
    ) {
        cancelCurrent()
        if (containerSc.isValid) {
            // Lift above Flutter Overlay Surface (+1000) so frozen danmaku/HUD
            // disappear immediately on the Back keypress frame.
            val tx = SurfaceControl.Transaction()
            tx.setLayer(containerSc, 2000).apply()
            tx.close()
        }
        val session = ExitSession(
            containerSc = containerSc,
            bgSc = bgSc,
            bgSurface = bgSurface,
            bufferSc = bufferSc,
            videoSurface = videoSurface,
            wid = wid,
            viewportHeight = viewportHeight.coerceAtLeast(1f),
            durationNs = (fallbackDurationMs.coerceAtLeast(1L)) * 1_000_000L,
            onFinished = onFinished,
        )
        active = session
        session.scheduleFallbackStart()
    }

    fun begin(durationMs: Long) {
        active?.startNow(durationMs)
    }

    fun cancelCurrent() {
        val current = active ?: return
        active = null
        current.cancel()
    }

    private class ExitSession(
        private val containerSc: SurfaceControl,
        private val bgSc: SurfaceControl,
        private val bgSurface: Surface,
        private val bufferSc: SurfaceControl,
        private val videoSurface: Surface,
        private val wid: Long,
        private val viewportHeight: Float,
        private var durationNs: Long,
        private val onFinished: () -> Unit,
    ) : Choreographer.FrameCallback {
        private var started = false
        private var startTimeNanos = 0L
        private var finished = false
        private val fallbackStart = Runnable { startNow(durationNs / 1_000_000L) }

        fun scheduleFallbackStart() {
            mainHandler.postDelayed(fallbackStart, 250)
        }

        fun startNow(durationMs: Long) {
            if (finished || started) return
            started = true
            mainHandler.removeCallbacks(fallbackStart)
            durationNs = (durationMs.coerceAtLeast(120L)) * 1_000_000L
            Choreographer.getInstance().postFrameCallback(this)
        }

        override fun doFrame(frameTimeNanos: Long) {
            if (finished) return
            if (startTimeNanos == 0L) {
                startTimeNanos = frameTimeNanos
            }
            val elapsed = (frameTimeNanos - startTimeNanos).coerceAtLeast(0L)
            val progress = (elapsed.toDouble() / durationNs.toDouble()).coerceIn(0.0, 1.0)
            val scale = (1.0 - progress).toFloat()

            if (progress >= 1.0 || scale <= 0.005f || !containerSc.isValid) {
                finish()
                return
            }

            // Keep full opacity until 20% width, then ease out to 0.
            val opacity = if (scale >= 0.20f) {
                1f
            } else {
                easeInOut.getInterpolation((scale / 0.20f).coerceIn(0f, 1f))
            }

            val tx = SurfaceControl.Transaction()
            tx.setPosition(containerSc, 0f, viewportHeight * (1f - scale))
                .setScale(containerSc, scale, scale)
                .setAlpha(containerSc, opacity)
                .apply()
            tx.close()

            Choreographer.getInstance().postFrameCallback(this)
        }

        fun cancel() {
            if (finished) return
            mainHandler.removeCallbacks(fallbackStart)
            Choreographer.getInstance().removeFrameCallback(this)
            finish()
        }

        private fun finish() {
            if (finished) return
            finished = true
            mainHandler.removeCallbacks(fallbackStart)
            if (active === this) active = null
            releaseSurfaceHierarchy(containerSc, bgSc, bgSurface, bufferSc, videoSurface)
            onFinished()
            if (wid != 0L) {
                // Delay global ref release while mpv processes detach/close.
                mainHandler.postDelayed({ MediaKitAndroidHelper.deleteGlobalObjectRef(wid) }, 5000)
            }
        }
    }

    internal fun releaseSurfaceHierarchy(
        containerSc: SurfaceControl?,
        bgSc: SurfaceControl?,
        bgSurface: Surface?,
        bufferSc: SurfaceControl?,
        videoSurface: Surface?,
    ) {
        val tx = SurfaceControl.Transaction()
        if (bufferSc != null && bufferSc.isValid) tx.reparent(bufferSc, null)
        if (bgSc != null && bgSc.isValid) tx.reparent(bgSc, null)
        if (containerSc != null && containerSc.isValid) tx.reparent(containerSc, null)
        tx.apply()
        tx.close()
        bufferSc?.release()
        bgSc?.release()
        containerSc?.release()
        videoSurface?.release()
        bgSurface?.release()
    }
}

@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
private class SurfaceControlVideoView(context: Context, private val channel: MethodChannel) :
    PlatformView {
    private val handler = Handler(Looper.getMainLooper())
    private val placeholderView = object : View(context) {
        override fun onAttachedToWindow() {
            super.onAttachedToWindow()
            ensureSurfaceCreated()
            if (containerSc == null) {
                post { ensureSurfaceCreated() }
            }
        }

        override fun onVisibilityChanged(changedView: View, visibility: Int) {
            super.onVisibilityChanged(changedView, visibility)
            updateVisibility()
        }

        override fun onWindowVisibilityChanged(visibility: Int) {
            super.onWindowVisibilityChanged(visibility)
            updateVisibility()
        }
    }

    private var containerSc: SurfaceControl? = null
    private var bgSc: SurfaceControl? = null
    private var bgSurface: Surface? = null
    private var bufferSc: SurfaceControl? = null
    private var videoSurface: Surface? = null
    private var wid = 0L

    private var viewportW = 0
    private var viewportH = 0
    private var videoX = 0
    private var videoY = 0
    private var videoW = 0
    private var videoH = 0
    private var hasExplicitBounds = false
    private var exitStarted = false
    private var disposed = false

    init {
        // Cancel any previous room's shrinking thumbnail as soon as a new room opens.
        NativeVideoExitAnimator.cancelCurrent()

        placeholderView.addOnLayoutChangeListener { _, left, top, right, bottom, _, _, _, _ ->
            val w = right - left
            val h = bottom - top
            if (w > 0 && h > 0 && !hasExplicitBounds) {
                viewportW = w
                viewportH = h
                videoX = 0
                videoY = 0
                videoW = w
                videoH = h
                ensureSurfaceCreated()
            } else if (containerSc == null) {
                ensureSurfaceCreated()
            }
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "sync" -> {
                    if (wid != 0L) sendAttach()
                    result.success(null)
                }
                "setBounds" -> {
                    val map = call.arguments as? Map<*, *>
                    if (map != null && !exitStarted && !disposed) {
                        val nextViewportW = (map["viewportWidth"] as? Number)?.toInt() ?: viewportW
                        val nextViewportH = (map["viewportHeight"] as? Number)?.toInt() ?: viewportH
                        val nextX = (map["x"] as? Number)?.toInt() ?: 0
                        val nextY = (map["y"] as? Number)?.toInt() ?: 0
                        val nextW = (map["width"] as? Number)?.toInt() ?: nextViewportW
                        val nextH = (map["height"] as? Number)?.toInt() ?: nextViewportH
                        if (nextViewportW > 0 && nextViewportH > 0 && nextW > 0 && nextH > 0) {
                            val prevW = videoW
                            val prevH = videoH
                            hasExplicitBounds = true
                            viewportW = nextViewportW
                            viewportH = nextViewportH
                            videoX = nextX
                            videoY = nextY
                            videoW = nextW
                            videoH = nextH
                            if (containerSc == null) {
                                ensureSurfaceCreated()
                            } else {
                                applyBounds(notifyResize = (prevW != videoW || prevH != videoH))
                            }
                        }
                    }
                    result.success(null)
                }
                "prepareExit" -> {
                    if (!exitStarted && !disposed) {
                        val map = call.arguments as? Map<*, *>
                        val durationMs = (map?.get("durationMs") as? Number)?.toLong() ?: 400L
                        val suppress = (map?.get("suppress") as? Boolean) ?: false
                        exitStarted = true
                        if (suppress) {
                            tearDownOwnedSurfaces(notifyDetach = true)
                        } else {
                            handOffToExitAnimator(durationMs)
                        }
                    }
                    result.success(null)
                }
                "lockForExit", "setAlpha" -> result.success(null)
                else -> result.notImplemented()
            }
        }
    }

    override fun getView(): View = placeholderView

    private fun ensureSurfaceCreated() {
        if (disposed || exitStarted || containerSc != null) return
        if (viewportW <= 0 || viewportH <= 0 || videoW <= 0 || videoH <= 0) return
        val rootSc = placeholderView.rootSurfaceControl ?: return

        val cSc = SurfaceControl.Builder()
            .setName("NativeVideoContainer")
            .setHidden(false)
            .build()
        val bBgSc = SurfaceControl.Builder()
            .setName("NativeVideoBg")
            .setParent(cSc)
            .setBufferSize(2, 2)
            .setFormat(PixelFormat.RGBA_8888)
            .setOpaque(false)
            .setHidden(false)
            .build()
        val bBgSurface = Surface(bBgSc)
        try {
            val canvas = bBgSurface.lockCanvas(null)
            canvas.drawColor(Color.BLACK)
            bBgSurface.unlockCanvasAndPost(canvas)
        } catch (_: Throwable) {
            // Fall through: video buffer still draws cleanly even if bg fill fails.
        }

        val bSc = SurfaceControl.Builder()
            .setName("NativeVideoBuffer")
            .setParent(cSc)
            .setBufferSize(videoW.coerceAtLeast(1), videoH.coerceAtLeast(1))
            .setFormat(PixelFormat.RGBA_8888)
            .setOpaque(false)
            .setHidden(false)
            .build()

        val tx = rootSc.buildReparentTransaction(cSc)
        if (tx == null) {
            NativeVideoExitAnimator.releaseSurfaceHierarchy(cSc, bBgSc, bBgSurface, bSc, null)
            return
        }
        tx.setLayer(cSc, 1)
            .setPosition(cSc, 0f, 0f)
            .setScale(cSc, 1f, 1f)
            .setAlpha(cSc, 1f)
            .setCrop(cSc, Rect(0, 0, viewportW, viewportH))
            .setVisibility(cSc, placeholderView.isShown)
            .setLayer(bBgSc, 0)
            .setPosition(bBgSc, 0f, 0f)
            .setScale(bBgSc, viewportW / 2f, viewportH / 2f)
            .setVisibility(bBgSc, true)
            .setLayer(bSc, 1)
            .setPosition(bSc, videoX.toFloat(), videoY.toFloat())
            .setVisibility(bSc, true)
            .apply()
        tx.close()

        val vSurface = Surface(bSc)
        containerSc = cSc
        bgSc = bBgSc
        bgSurface = bBgSurface
        bufferSc = bSc
        videoSurface = vSurface
        wid = MediaKitAndroidHelper.newGlobalObjectRef(vSurface)
        sendAttach()
    }

    private fun applyBounds(notifyResize: Boolean) {
        val cSc = containerSc ?: return
        val bBgSc = bgSc ?: return
        val bSc = bufferSc ?: return
        if (!cSc.isValid || !bBgSc.isValid || !bSc.isValid) return

        val tx = SurfaceControl.Transaction()
        tx.setCrop(cSc, Rect(0, 0, viewportW, viewportH))
            .setScale(bBgSc, viewportW / 2f, viewportH / 2f)
            .setPosition(bSc, videoX.toFloat(), videoY.toFloat())
            .setBufferSize(bSc, videoW.coerceAtLeast(1), videoH.coerceAtLeast(1))
            .apply()
        tx.close()

        if (notifyResize) {
            channel.invokeMethod("resize", mapOf("width" to videoW, "height" to videoH))
        }
    }

    private fun updateVisibility() {
        if (exitStarted || disposed) return
        val cSc = containerSc ?: return
        if (!cSc.isValid) return
        val tx = SurfaceControl.Transaction()
        tx.setVisibility(cSc, placeholderView.isShown).apply()
        tx.close()
    }

    private fun handOffToExitAnimator(durationMs: Long) {
        val cSc = containerSc
        val bBgSc = bgSc
        val bBgSurface = bgSurface
        val bSc = bufferSc
        val vSurface = videoSurface
        val currentWid = wid

        // Transfer ownership so dispose() will not tear down the live surface
        // while the 500 ms shrink animation runs.
        containerSc = null
        bgSc = null
        bgSurface = null
        bufferSc = null
        videoSurface = null
        wid = 0L

        if (cSc == null || bBgSc == null || bBgSurface == null || bSc == null || vSurface == null) {
            NativeVideoExitAnimator.releaseSurfaceHierarchy(cSc, bBgSc, bBgSurface, bSc, vSurface)
            releaseWidLater(currentWid)
            return
        }

        NativeVideoExitAnimator.prepare(
            containerSc = cSc,
            bgSc = bBgSc,
            bgSurface = bBgSurface,
            bufferSc = bSc,
            videoSurface = vSurface,
            wid = currentWid,
            viewportHeight = viewportH.toFloat(),
            fallbackDurationMs = durationMs,
            onFinished = {
                handler.post {
                    try {
                        channel.invokeMethod("detach", null)
                    } catch (_: Throwable) {}
                }
            },
        )
    }

    private fun tearDownOwnedSurfaces(notifyDetach: Boolean) {
        val cSc = containerSc
        val bBgSc = bgSc
        val bBgSurface = bgSurface
        val bSc = bufferSc
        val vSurface = videoSurface
        val currentWid = wid

        containerSc = null
        bgSc = null
        bgSurface = null
        bufferSc = null
        videoSurface = null
        wid = 0L

        if (notifyDetach && currentWid != 0L) {
            try {
                channel.invokeMethod("detach", null)
            } catch (_: Throwable) {}
        }
        NativeVideoExitAnimator.releaseSurfaceHierarchy(cSc, bBgSc, bBgSurface, bSc, vSurface)
        releaseWidLater(currentWid)
    }

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        if (!exitStarted) {
            tearDownOwnedSurfaces(notifyDetach = true)
        }
    }

    private fun sendAttach() {
        channel.invokeMethod("attach", mapOf("wid" to wid, "width" to videoW, "height" to videoH))
    }

    private fun releaseWidLater(ref: Long) {
        if (ref != 0L) handler.postDelayed({ MediaKitAndroidHelper.deleteGlobalObjectRef(ref) }, 5000)
    }
}

private class LegacySurfaceVideoView(context: Context, private val channel: MethodChannel) :
    PlatformView, SurfaceHolder.Callback {
    private val container = FrameLayout(context)
    private val surfaceView = SurfaceView(context).apply {
        setZOrderMediaOverlay(true)
    }
    private val handler = Handler(Looper.getMainLooper())
    private var wid = 0L
    private var width = 0
    private var height = 0
    private var exiting = false

    init {
        container.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        surfaceView.holder.addCallback(this)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "sync" -> {
                    if (wid != 0L) sendAttach()
                    result.success(null)
                }
                "lockForExit" -> {
                    exiting = true
                    if (width > 0 && height > 0) {
                        surfaceView.holder.setFixedSize(width, height)
                    }
                    result.success(null)
                }
                "setAlpha" -> {
                    val opacity = (call.arguments as? Number)?.toFloat()?.coerceIn(0f, 1f) ?: 1f
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        val control = surfaceView.surfaceControl
                        if (control.isValid) {
                            SurfaceControl.Transaction().setAlpha(control, opacity).apply()
                        }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun getView(): View = container

    override fun surfaceCreated(holder: SurfaceHolder) {}

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (exiting) return
        this.width = width
        this.height = height
        if (wid == 0L) {
            wid = MediaKitAndroidHelper.newGlobalObjectRef(holder.surface)
            sendAttach()
        } else {
            channel.invokeMethod("resize", mapOf("width" to width, "height" to height))
        }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        channel.invokeMethod("detach", null)
        releaseWid()
    }

    override fun dispose() {
        surfaceView.holder.removeCallback(this)
        channel.setMethodCallHandler(null)
        releaseWid()
    }

    private fun sendAttach() {
        channel.invokeMethod("attach", mapOf("wid" to wid, "width" to width, "height" to height))
    }

    private fun releaseWid() {
        val ref = wid
        wid = 0L
        if (ref != 0L) handler.postDelayed({ MediaKitAndroidHelper.deleteGlobalObjectRef(ref) }, 5000)
    }
}
