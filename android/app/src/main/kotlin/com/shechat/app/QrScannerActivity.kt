package com.shechat.app

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.ImageFormat
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.TypedValue
import android.view.Gravity
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout
import android.widget.TextView
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Lightweight zero-MLKit offline QR scanner powered by Android Camera2 + ZXing core (~250 KB).
 */
class QrScannerActivity : Activity(), SurfaceHolder.Callback {
    companion object {
        const val EXTRA_QR_TEXT = "qr_text"
    }

    private lateinit var surfaceView: SurfaceView
    private var previewSurface: Surface? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null
    private var bgThread: HandlerThread? = null
    private var bgHandler: Handler? = null
    private val scanned = AtomicBoolean(false)

    private val reader = MultiFormatReader().apply {
        setHints(
            mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.TRY_HARDER to true,
            ),
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }
        surfaceView = SurfaceView(this)
        root.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        val dp = { v: Float ->
            TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, resources.displayMetrics).toInt()
        }
        val frameBox = View(this).apply {
            setBackgroundColor(0x22FFFFFF)
        }
        val boxParams = FrameLayout.LayoutParams(dp(240f), dp(240f), Gravity.CENTER)
        root.addView(frameBox, boxParams)

        val label = TextView(this).apply {
            text = "Align peer verification QR code inside frame"
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
            setPadding(dp(20f), dp(10f), dp(20f), dp(10f))
            setBackgroundColor(0x88000000.toInt())
        }
        root.addView(
            label,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply { bottomMargin = dp(64f) },
        )

        setContentView(root)
        surfaceView.holder.addCallback(this)
    }

    override fun onResume() {
        super.onResume()
        bgThread = HandlerThread("QrScanThread").also { it.start() }
        bgHandler = Handler(bgThread!!.looper)
        if (previewSurface != null) openBackCamera()
    }

    override fun onPause() {
        closeCamera()
        bgThread?.quitSafely()
        bgThread = null
        bgHandler = null
        super.onPause()
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        previewSurface = holder.surface
        openBackCamera()
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        previewSurface = null
        closeCamera()
    }

    @SuppressLint("MissingPermission")
    private fun openBackCamera() {
        if (cameraDevice != null || previewSurface == null) return
        val mgr = getSystemService(Context.CAMERA_SERVICE) as? CameraManager ?: return
        val cameraId = mgr.cameraIdList.firstOrNull { id ->
            val facing = mgr.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING)
            facing == CameraCharacteristics.LENS_FACING_BACK
        } ?: mgr.cameraIdList.firstOrNull() ?: return

        imageReader = ImageReader.newInstance(640, 480, ImageFormat.YUV_420_888, 2).apply {
            setOnImageAvailableListener({ ir ->
                val img = ir.acquireLatestImage() ?: return@setOnImageAvailableListener
                try {
                    if (scanned.get()) return@setOnImageAvailableListener
                    val plane = img.planes[0]
                    val buf = plane.buffer
                    val data = ByteArray(buf.remaining())
                    buf.get(data)
                    val source = PlanarYUVLuminanceSource(
                        data,
                        plane.rowStride,
                        img.height,
                        0,
                        0,
                        minOf(img.width, plane.rowStride),
                        img.height,
                        false,
                    )
                    val bitmap = BinaryBitmap(HybridBinarizer(source))
                    val rawResult = try {
                        reader.decodeWithState(bitmap)
                    } catch (_: Throwable) {
                        null
                    } finally {
                        reader.reset()
                    }
                    if (rawResult != null && scanned.compareAndSet(false, true)) {
                        runOnUiThread {
                            setResult(
                                RESULT_OK,
                                Intent().putExtra(EXTRA_QR_TEXT, rawResult.text),
                            )
                            finish()
                        }
                    }
                } finally {
                    img.close()
                }
            }, bgHandler)
        }

        try {
            mgr.openCamera(
                cameraId,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(camera: CameraDevice) {
                        cameraDevice = camera
                        startSession(camera)
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        camera.close()
                        cameraDevice = null
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        camera.close()
                        cameraDevice = null
                    }
                },
                bgHandler,
            )
        } catch (_: Throwable) {
            finish()
        }
    }

    private fun startSession(camera: CameraDevice) {
        val pSurface = previewSurface ?: return
        val irSurface = imageReader?.surface ?: return
        try {
            @Suppress("DEPRECATION")
            camera.createCaptureSession(
                listOf(pSurface, irSurface),
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        captureSession = session
                        val req = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                            addTarget(pSurface)
                            addTarget(irSurface)
                            set(
                                CaptureRequest.CONTROL_AF_MODE,
                                CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE,
                            )
                        }.build()
                        session.setRepeatingRequest(req, null, bgHandler)
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {}
                },
                bgHandler,
            )
        } catch (_: Throwable) {}
    }

    private fun closeCamera() {
        try {
            captureSession?.close()
        } catch (_: Throwable) {}
        captureSession = null
        try {
            cameraDevice?.close()
        } catch (_: Throwable) {}
        cameraDevice = null
        try {
            imageReader?.close()
        } catch (_: Throwable) {}
        imageReader = null
    }
}
