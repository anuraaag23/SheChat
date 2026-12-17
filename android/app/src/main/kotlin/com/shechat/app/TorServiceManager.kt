package com.shechat.app

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.ServiceConnection
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.torproject.jni.TorService

class TorServiceManager(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "SheChatTor"
        const val METHOD_CHANNEL = "com.shechat.app/tor"
        const val EVENT_CHANNEL = "com.shechat.app/tor_events"
    }

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())

    private var eventSink: EventChannel.EventSink? = null
    private var torService: TorService? = null
    private var bound = false
    private var receiverRegistered = false

    private var currentState = "off"
    private var socksPort = 9050
    private var bootstrapPct = 0
    private var detail = "Tor off"

    private val statusReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (intent == null) return
            when (intent.action) {
                TorService.ACTION_STATUS -> {
                    val status = intent.getStringExtra(TorService.EXTRA_STATUS) ?: return
                    val servicePort = torService?.socksPort ?: -1
                    if (servicePort > 0) socksPort = servicePort
                    when (status) {
                        TorService.STATUS_ON,
                        TorService.STATUS_CLIENT_CIRCUIT_ESTABLISHED -> {
                            currentState = "running"
                            bootstrapPct = 100
                            detail = "Tor circuit active (SOCKS5 127.0.0.1:$socksPort)"
                        }
                        TorService.STATUS_STARTING -> {
                            currentState = "bootstrapping"
                            bootstrapPct = 40
                            detail = "Bootstrapping Tor circuit..."
                        }
                        TorService.STATUS_STOPPING -> {
                            if (!bound && currentState == "off") return
                            currentState = "stopping"
                            bootstrapPct = 0
                            detail = "Stopping Tor..."
                        }
                        TorService.STATUS_OFF -> {
                            currentState = "off"
                            bootstrapPct = 0
                            detail = "Tor off"
                        }
                    }
                    emitStatus()
                }
                TorService.ACTION_ERROR -> {
                    currentState = "error"
                    bootstrapPct = 0
                    detail = intent.getStringExtra(Intent.EXTRA_TEXT) ?: "Tor bootstrap failed"
                    emitStatus()
                }
            }
        }
    }

    private val serviceConn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val binder = service as? TorService.LocalBinder
            val svc = binder?.service
            torService = svc
            if (svc != null && svc.socksPort > 0) {
                socksPort = svc.socksPort
                currentState = "running"
                bootstrapPct = 100
                detail = "Tor circuit active (SOCKS5 127.0.0.1:$socksPort)"
                emitStatus()
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            torService = null
            if (currentState != "off") {
                currentState = "off"
                bootstrapPct = 0
                detail = "Tor service disconnected"
                emitStatus()
            }
        }
    }

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        emitStatus()
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startTor" -> {
                startTor()
                result.success(statusMap())
            }
            "stopTor" -> {
                stopTor()
                result.success(statusMap())
            }
            "getStatus" -> result.success(statusMap())
            else -> result.notImplemented()
        }
    }

    private fun startTor() {
        registerReceiverIfNeeded()
        if (bound && torService != null) {
            val p = torService!!.socksPort
            if (p > 0) {
                socksPort = p
                currentState = "running"
                bootstrapPct = 100
                detail = "Tor circuit active (SOCKS5 127.0.0.1:$socksPort)"
                emitStatus()
                return
            }
        }
        currentState = "starting"
        bootstrapPct = 15
        detail = "Starting embedded Tor daemon..."
        emitStatus()
        try {
            val intent = Intent(context, TorService::class.java)
            bound = context.bindService(intent, serviceConn, Context.BIND_AUTO_CREATE)
            if (!bound) {
                currentState = "error"
                bootstrapPct = 0
                detail = "Could not bind embedded TorService"
                emitStatus()
            }
        } catch (t: Throwable) {
            Log.w(TAG, "TorService bind failed: ${t.message}")
            currentState = "error"
            bootstrapPct = 0
            detail = t.message ?: "Tor start error"
            emitStatus()
        }
    }

    private fun stopTor() {
        if (bound) {
            try {
                context.unbindService(serviceConn)
            } catch (_: Throwable) {}
            bound = false
        }
        try {
            context.stopService(Intent(context, TorService::class.java))
        } catch (_: Throwable) {}
        torService = null
        currentState = "off"
        bootstrapPct = 0
        detail = "Tor off"
        emitStatus()
    }

    private fun registerReceiverIfNeeded() {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(TorService.ACTION_STATUS)
            addAction(TorService.ACTION_ERROR)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(statusReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            context.registerReceiver(statusReceiver, filter)
        }
        receiverRegistered = true
    }

    private fun statusMap(): Map<String, Any> = mapOf(
        "state" to currentState,
        "socksPort" to socksPort,
        "bootstrapPercent" to bootstrapPct,
        "detail" to detail,
    )

    private fun emitStatus() {
        val snap = statusMap()
        mainHandler.post { eventSink?.success(snap) }
    }

    fun dispose() {
        stopTor()
        if (receiverRegistered) {
            try {
                context.unregisterReceiver(statusReceiver)
            } catch (_: Throwable) {}
            receiverRegistered = false
        }
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }
}
