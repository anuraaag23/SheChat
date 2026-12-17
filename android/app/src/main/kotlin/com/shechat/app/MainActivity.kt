package com.shechat.app

import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val DISPLAY_PERF_CHANNEL = "com.shechat.app/display_perf"
        private const val TARGET_CEILING_HZ = 240f
    }

    private var bleMeshManager: BleMeshManager? = null
    private var torServiceManager: TorServiceManager? = null
    private var mediaQrManager: MediaQrManager? = null
    private var displayChannel: MethodChannel? = null
    private var attachedSurfaceView: SurfaceView? = null
    private var surfaceCallback: SurfaceHolder.Callback? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyPeakDisplayMode()
    }

    override fun onResume() {
        super.onResume()
        applyPeakDisplayMode()
        attachHighRefreshToFlutterSurface()
        bleMeshManager?.onAppResumed()
    }

    override fun onPause() {
        bleMeshManager?.onAppBackgrounded()
        super.onPause()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bleMeshManager?.dispose()
        bleMeshManager = BleMeshManager(
            context = applicationContext,
            messenger = flutterEngine.dartExecutor.binaryMessenger,
        )
        torServiceManager?.dispose()
        torServiceManager = TorServiceManager(
            context = applicationContext,
            messenger = flutterEngine.dartExecutor.binaryMessenger,
        )
        mediaQrManager?.dispose()
        mediaQrManager = MediaQrManager(
            activity = this,
            messenger = flutterEngine.dartExecutor.binaryMessenger,
        )

        displayChannel?.setMethodCallHandler(null)
        displayChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DISPLAY_PERF_CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getDisplayPerfInfo" -> result.success(readDisplayPerfInfo())
                    "requestPeakRefreshRate" -> {
                        applyPeakDisplayMode()
                        attachHighRefreshToFlutterSurface()
                        result.success(readDisplayPerfInfo())
                    }
                    else -> result.notImplemented()
                }
            }
        }
        window.decorView.post { attachHighRefreshToFlutterSurface() }
    }

    private fun currentDisplay(): Display? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display ?: (getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager)
                ?.getDisplay(Display.DEFAULT_DISPLAY)
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }
    }

    private fun selectBestDisplayMode(disp: Display): Display.Mode? {
        val currentMode = disp.mode
        val supported = disp.supportedModes
        val sameResModes = supported.filter {
            it.physicalWidth == currentMode.physicalWidth &&
                it.physicalHeight == currentMode.physicalHeight
        }
        val candidates = if (sameResModes.isNotEmpty()) sameResModes else supported.toList()
        // Pick the highest panel refresh rate up to 240 Hz (e.g. 144Hz, 165Hz, or 240Hz).
        val capped = candidates.filter { it.refreshRate <= TARGET_CEILING_HZ + 1f }
        return (if (capped.isNotEmpty()) capped else candidates).maxByOrNull { it.refreshRate }
    }

    private fun applyPeakDisplayMode() {
        val disp = currentDisplay() ?: return
        val bestMode = selectBestDisplayMode(disp) ?: return
        val lp = window.attributes
        var changed = false
        if (lp.preferredDisplayModeId != bestMode.modeId) {
            lp.preferredDisplayModeId = bestMode.modeId
            changed = true
        }
        if (lp.preferredRefreshRate != bestMode.refreshRate) {
            lp.preferredRefreshRate = bestMode.refreshRate
            changed = true
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1 &&
            lp.layoutInDisplayCutoutMode !=
            WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        ) {
            lp.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            changed = true
        }
        if (changed) {
            window.attributes = lp
        }
    }

    private fun attachHighRefreshToFlutterSurface() {
        val surfaceView = findFirstSurfaceView(window.decorView) ?: return
        val disp = currentDisplay() ?: return
        val targetHz = (selectBestDisplayMode(disp)?.refreshRate ?: disp.refreshRate)
            .coerceAtMost(TARGET_CEILING_HZ)

        applySurfaceFrameRate(surfaceView.holder.surface, targetHz)

        if (attachedSurfaceView === surfaceView) return
        surfaceCallback?.let { oldCb ->
            attachedSurfaceView?.holder?.removeCallback(oldCb)
        }
        val cb = object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                applySurfaceFrameRate(holder.surface, targetHz)
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                applySurfaceFrameRate(holder.surface, targetHz)
            }

            override fun surfaceDestroyed(holder: SurfaceHolder) {}
        }
        surfaceView.holder.addCallback(cb)
        attachedSurfaceView = surfaceView
        surfaceCallback = cb
    }

    private fun applySurfaceFrameRate(surface: Surface?, targetHz: Float) {
        if (surface == null || !surface.isValid) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            surface.setFrameRate(
                targetHz,
                Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                Surface.CHANGE_FRAME_RATE_ALWAYS,
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            surface.setFrameRate(
                targetHz,
                Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
            )
        }
    }

    private fun findFirstSurfaceView(root: View): SurfaceView? {
        if (root is SurfaceView) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) {
                val found = findFirstSurfaceView(root.getChildAt(i))
                if (found != null) return found
            }
        }
        return null
    }

    private fun readDisplayPerfInfo(): Map<String, Any> {
        val disp = currentDisplay() ?: return mapOf(
            "activeHz" to 60.0,
            "maxSupportedHz" to 60.0,
            "supportedHz" to listOf(60.0),
            "targetCeilingHz" to TARGET_CEILING_HZ.toDouble(),
        )
        val supported = disp.supportedModes
            .map { it.refreshRate.toDouble() }
            .distinct()
            .sorted()
        val bestHz = selectBestDisplayMode(disp)?.refreshRate?.toDouble() ?: disp.refreshRate.toDouble()
        return mapOf(
            "activeHz" to disp.mode.refreshRate.toDouble(),
            "maxSupportedHz" to bestHz,
            "supportedHz" to supported,
            "targetCeilingHz" to TARGET_CEILING_HZ.toDouble(),
        )
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (mediaQrManager?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        mediaQrManager?.onNewIntent(intent)
    }

    override fun onDestroy() {
        surfaceCallback?.let { cb ->
            attachedSurfaceView?.holder?.removeCallback(cb)
        }
        attachedSurfaceView = null
        surfaceCallback = null
        displayChannel?.setMethodCallHandler(null)
        displayChannel = null
        mediaQrManager?.dispose()
        mediaQrManager = null
        torServiceManager?.dispose()
        torServiceManager = null
        bleMeshManager?.dispose()
        bleMeshManager = null
        super.onDestroy()
    }
}
