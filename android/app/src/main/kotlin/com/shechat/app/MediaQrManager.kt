package com.shechat.app

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.webkit.MimeTypeMap
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Handles lightweight zero-dependency Android voice recording/playback, image compression,
 * document picking/opening (via FileProvider & MediaStore), and offline ZXing QR scan.
 */
class MediaQrManager(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.shechat.app/media_qr"
        const val EXTRA_ROOM_ID = "shechat_room_id"
        private const val MSG_CHANNEL_ID = "shechat_messages"
        private const val REQ_QR = 9101
        private const val REQ_IMAGE = 9102
        private const val REQ_FILE = 9103
        private const val MAX_FILE_BYTES = 10_485_760
        private const val MAX_IMAGE_DIM = 1080
        private val EXECUTABLE_EXTENSIONS = setOf("apk", "xapk", "apkm", "apks", "exe", "bat", "sh")
    }

    private val methodChannel = MethodChannel(messenger, CHANNEL)
    private val vaultChannel = MethodChannel(messenger, "com.shechat.app/vault_store")
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingResult: MethodChannel.Result? = null
    private var initialRoomId: String? = activity.intent?.getStringExtra(EXTRA_ROOM_ID)
    private var recorder: MediaRecorder? = null
    private var recordedFile: File? = null
    private var player: MediaPlayer? = null

    init {
        methodChannel.setMethodCallHandler(this)
        vaultChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "read" -> {
                    val key = call.argument<String>("key")
                    result.success(if (key != null) readVaultSecret(key) else null)
                }
                "write" -> {
                    val key = call.argument<String>("key")
                    val value = call.argument<String>("value")
                    if (key != null && value != null) {
                        writeVaultSecret(key, value)
                    }
                    result.success(null)
                }
                "deleteAll" -> {
                    wipeVaultSecrets()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "scanQr" -> {
                if (pendingResult != null) {
                    result.error("BUSY", "Another picker/scanner is already open", null)
                    return
                }
                pendingResult = result
                activity.startActivityForResult(Intent(activity, QrScannerActivity::class.java), REQ_QR)
            }
            "pickImage" -> launchDocumentPicker("image/*", REQ_IMAGE, result)
            "pickFile" -> launchDocumentPicker("*/*", REQ_FILE, result)
            "startVoiceRecord" -> result.success(startVoiceRecord())
            "stopVoiceRecord" -> result.success(stopVoiceRecord())
            "playAudio" -> {
                val path = call.argument<String>("path")
                result.success(if (path != null) playAudio(path) else false)
            }
            "stopAudio" -> {
                stopAudio()
                result.success(null)
            }
            "getMediaDir" -> {
                val dir = File(activity.filesDir, "shechat_media")
                if (!dir.exists()) dir.mkdirs()
                result.success(dir.absolutePath)
            }
            "openFile" -> {
                val path = call.argument<String>("path")
                val mime = call.argument<String>("mimeType")
                val fileName = call.argument<String>("fileName")
                val allowExec = call.argument<Boolean>("allowExecutable") ?: false
                if (path.isNullOrBlank()) {
                    result.success("NOT_FOUND")
                    return
                }
                result.success(openManagedFile(path, mime, fileName, allowExec))
            }
            "saveToDownloads" -> {
                val path = call.argument<String>("path")
                val mime = call.argument<String>("mimeType")
                val fileName = call.argument<String>("fileName")
                if (path.isNullOrBlank()) {
                    result.success(null)
                    return
                }
                result.success(saveManagedFileToDevice(path, fileName, mime))
            }
            "showMessageNotification" -> {
                val title = call.argument<String>("title") ?: "SheChat"
                val body = call.argument<String>("body") ?: "New message"
                val roomId = call.argument<String>("roomId") ?: "#mesh"
                result.success(postMessageNotification(title, body, roomId))
            }
            "getInitialNotificationRoom" -> {
                val room = initialRoomId
                initialRoomId = null
                result.success(room)
            }
            else -> result.notImplemented()
        }
    }

    fun onNewIntent(intent: Intent?) {
        val roomId = intent?.getStringExtra(EXTRA_ROOM_ID)
        if (!roomId.isNullOrBlank()) {
            initialRoomId = roomId
            mainHandler.post {
                methodChannel.invokeMethod("onNotificationOpened", roomId)
            }
        }
    }

    private fun postMessageNotification(title: String, body: String, roomId: String): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        val mgr = activity.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            mgr.getNotificationChannel(MSG_CHANNEL_ID) == null
        ) {
            val channel = NotificationChannel(
                MSG_CHANNEL_ID,
                "SheChat Messages",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Alerts for incoming encrypted BLE & Nostr messages."
                enableVibration(true)
            }
            mgr.createNotificationChannel(channel)
        }

        val launchIntent = Intent(activity, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_ROOM_ID, roomId)
        }
        val notifId = 2000 + (roomId.hashCode() and 0x7FFF)
        val pi = PendingIntent.getActivity(
            activity,
            notifId,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val publicPlaceholder = NotificationCompat.Builder(activity, MSG_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_shechat)
            .setColor(0xFFD9AE92.toInt())
            .setContentTitle("SheChat")
            .setContentText("New encrypted message")
            .build()

        val notification = NotificationCompat.Builder(activity, MSG_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_shechat)
            .setColor(0xFFD9AE92.toInt())
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicPlaceholder)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setDefaults(NotificationCompat.DEFAULT_ALL)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()

        return try {
            mgr.notify(notifId, notification)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun resolveManagedFile(rawPath: String): File? {
        return try {
            val file = File(rawPath).canonicalFile
            val filesRoot = activity.filesDir.canonicalFile.path.let {
                if (it.endsWith(File.separator)) it else it + File.separator
            }
            val cacheRoot = activity.cacheDir.canonicalFile.path.let {
                if (it.endsWith(File.separator)) it else it + File.separator
            }
            val allowed = file.path.startsWith(filesRoot) || file.path.startsWith(cacheRoot)
            if (allowed && file.exists() && file.isFile) file else null
        } catch (_: Throwable) {
            null
        }
    }

    private fun resolveMimeType(fileName: String, explicitMime: String?): String {
        val clean = explicitMime?.trim()?.lowercase().orEmpty()
        if (clean.isNotEmpty() && clean != "application/octet-stream" && clean != "*/*") {
            return clean
        }
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "pdf" -> "application/pdf"
            "txt", "log" -> "text/plain"
            "md" -> "text/markdown"
            "json" -> "application/json"
            "csv" -> "text/csv"
            "xml" -> "application/xml"
            "html", "htm" -> "text/html"
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "webp" -> "image/webp"
            "gif" -> "image/gif"
            "m4a", "mp4" -> if (ext == "m4a") "audio/mp4" else "video/mp4"
            "mp3" -> "audio/mpeg"
            "wav" -> "audio/wav"
            "zip" -> "application/zip"
            "doc" -> "application/msword"
            "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            "xls" -> "application/vnd.ms-excel"
            "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            "ppt" -> "application/vnd.ms-powerpoint"
            "pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            "apk" -> "application/vnd.android.package-archive"
            else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        }
    }

    private fun openManagedFile(
        path: String,
        mimeType: String?,
        fileName: String?,
        allowExecutable: Boolean,
    ): String {
        val file = resolveManagedFile(path) ?: return "NOT_FOUND"
        val effectiveName = fileName?.takeIf { it.isNotBlank() } ?: file.name
        val ext = effectiveName.substringAfterLast('.', "").lowercase()
        val resolvedMime = resolveMimeType(effectiveName, mimeType)

        if (!allowExecutable &&
            (ext in EXECUTABLE_EXTENSIONS || resolvedMime == "application/vnd.android.package-archive")
        ) {
            return "BLOCKED_EXECUTABLE"
        }

        return try {
            val authority = "${activity.packageName}.fileprovider"
            val contentUri = FileProvider.getUriForFile(activity, authority, file)
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(contentUri, resolvedMime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            val chooser = Intent.createChooser(viewIntent, effectiveName).apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(chooser)
            "OK"
        } catch (_: ActivityNotFoundException) {
            "NO_APP"
        } catch (_: Throwable) {
            "ERROR"
        }
    }

    private fun saveManagedFileToDevice(
        path: String,
        fileName: String?,
        mimeType: String?,
    ): String? {
        val source = resolveManagedFile(path) ?: return null
        val safeName = File(fileName ?: source.name).name
            .replace("..", "_")
            .replace(Regex("[^\\w.\\- ]"), "_")
            .ifBlank { source.name }
        val resolvedMime = resolveMimeType(safeName, mimeType)
        val isImage = resolvedMime.startsWith("image/")

        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val resolver = activity.contentResolver
                val subDir = if (isImage) {
                    "${Environment.DIRECTORY_PICTURES}/SheChat"
                } else {
                    "${Environment.DIRECTORY_DOWNLOADS}/SheChat"
                }
                val collection = if (isImage) {
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                } else {
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI
                }
                val values = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, safeName)
                    put(MediaStore.MediaColumns.MIME_TYPE, resolvedMime)
                    put(MediaStore.MediaColumns.RELATIVE_PATH, subDir)
                    put(MediaStore.MediaColumns.IS_PENDING, 1)
                }
                val uri = resolver.insert(collection, values) ?: return null
                resolver.openOutputStream(uri)?.use { out ->
                    source.inputStream().use { input -> input.copyTo(out) }
                } ?: return null
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                "$subDir/$safeName"
            } else {
                @Suppress("DEPRECATION")
                val parent = Environment.getExternalStoragePublicDirectory(
                    if (isImage) Environment.DIRECTORY_PICTURES else Environment.DIRECTORY_DOWNLOADS,
                )
                val targetDir = File(parent, "SheChat").apply { mkdirs() }
                val dest = File(targetDir, "${System.currentTimeMillis()}_$safeName")
                source.copyTo(dest, overwrite = true)
                dest.absolutePath
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun launchDocumentPicker(mime: String, code: Int, result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("BUSY", "Another picker/scanner is already open", null)
            return
        }
        pendingResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
        }
        activity.startActivityForResult(intent, code)
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode !in intArrayOf(REQ_QR, REQ_IMAGE, REQ_FILE)) return false
        val res = pendingResult ?: return true
        pendingResult = null

        if (resultCode != Activity.RESULT_OK || data == null) {
            res.success(null)
            return true
        }

        when (requestCode) {
            REQ_QR -> res.success(data.getStringExtra(QrScannerActivity.EXTRA_QR_TEXT))
            REQ_IMAGE -> {
                val uri = data.data
                res.success(if (uri != null) loadAndCompressImage(uri) else null)
            }
            REQ_FILE -> {
                val uri = data.data
                if (uri == null) {
                    res.success(null)
                    return true
                }
                val bytes = readUriBytesBounded(uri, MAX_FILE_BYTES)
                if (bytes == null) {
                    res.error("FILE_TOO_LARGE", "Selected file exceeds 10 MB transfer cap", null)
                } else {
                    val name = queryDisplayName(uri) ?: "file.bin"
                    val rawMime = activity.contentResolver.getType(uri)
                    val mime = resolveMimeType(name, rawMime)
                    res.success(
                        mapOf(
                            "fileName" to name,
                            "mimeType" to mime,
                            "bytes" to bytes,
                        ),
                    )
                }
            }
        }
        return true
    }

    private fun loadAndCompressImage(uri: Uri): Map<String, Any>? {
        return try {
            val decoded = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val source = ImageDecoder.createSource(activity.contentResolver, uri)
                ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    val w = info.size.width
                    val h = info.size.height
                    val maxSide = max(w, h)
                    if (maxSide > MAX_IMAGE_DIM) {
                        val ratio = MAX_IMAGE_DIM.toFloat() / maxSide.toFloat()
                        decoder.setTargetSize(
                            (w * ratio).roundToInt().coerceAtLeast(1),
                            (h * ratio).roundToInt().coerceAtLeast(1),
                        )
                    }
                }
            } else {
                val raw = readUriBytesBounded(uri, 12 * 1024 * 1024) ?: return null
                BitmapFactory.decodeByteArray(raw, 0, raw.size) ?: return null
            }

            val maxSide = max(decoded.width, decoded.height)
            val scaled = if (maxSide > MAX_IMAGE_DIM) {
                val ratio = MAX_IMAGE_DIM.toFloat() / maxSide.toFloat()
                Bitmap.createScaledBitmap(
                    decoded,
                    (decoded.width * ratio).roundToInt().coerceAtLeast(1),
                    (decoded.height * ratio).roundToInt().coerceAtLeast(1),
                    true,
                )
            } else {
                decoded
            }
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 78, out)
            var bytes = out.toByteArray()
            if (bytes.size > 200 * 1024) {
                out.reset()
                scaled.compress(Bitmap.CompressFormat.JPEG, 62, out)
                bytes = out.toByteArray()
            }
            if (bytes.size > 200 * 1024 && max(scaled.width, scaled.height) > 768) {
                val r = 768f / max(scaled.width, scaled.height).toFloat()
                val smaller = Bitmap.createScaledBitmap(
                    scaled,
                    (scaled.width * r).roundToInt().coerceAtLeast(1),
                    (scaled.height * r).roundToInt().coerceAtLeast(1),
                    true,
                )
                out.reset()
                smaller.compress(Bitmap.CompressFormat.JPEG, 60, out)
                smaller.recycle()
                bytes = out.toByteArray()
            }
            if (scaled !== decoded) scaled.recycle()
            decoded.recycle()
            val mediaDir = File(activity.filesDir, "shechat_media").apply { mkdirs() }
            val cacheFile = File(mediaDir, "img_${System.currentTimeMillis()}.jpg")
            cacheFile.writeBytes(bytes)
            val origName = (queryDisplayName(uri) ?: "photo").substringBeforeLast('.') + ".jpg"
            mapOf(
                "fileName" to origName,
                "mimeType" to "image/jpeg",
                "bytes" to bytes,
                "path" to cacheFile.absolutePath,
            )
        } catch (_: Throwable) {
            null
        }
    }

    private fun readUriBytesBounded(uri: Uri, maxBytes: Int): ByteArray? {
        return try {
            activity.contentResolver.openInputStream(uri)?.use { stream ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(8192)
                var total = 0
                while (true) {
                    val read = stream.read(buf)
                    if (read <= 0) break
                    total += read
                    if (total > maxBytes) return null
                    out.write(buf, 0, read)
                }
                out.toByteArray()
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        } catch (_: Throwable) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun startVoiceRecord(): Boolean {
        stopVoiceRecorderOnly()
        return try {
            val mediaDir = File(activity.filesDir, "shechat_media").apply { mkdirs() }
            val outFile = File(mediaDir, "voice_${System.currentTimeMillis()}.m4a")
            val r = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                MediaRecorder(activity)
            } else {
                MediaRecorder()
            }
            r.setAudioSource(MediaRecorder.AudioSource.MIC)
            r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            r.setAudioChannels(1)
            r.setAudioSamplingRate(16000)
            r.setAudioEncodingBitRate(24000)
            r.setOutputFile(outFile.absolutePath)
            r.prepare()
            r.start()
            recorder = r
            recordedFile = outFile
            true
        } catch (_: Throwable) {
            stopVoiceRecorderOnly()
            false
        }
    }

    private fun stopVoiceRecord(): Map<String, Any>? {
        val r = recorder
        val f = recordedFile
        recorder = null
        recordedFile = null
        if (r == null || f == null) return null
        return try {
            r.stop()
            r.release()
            if (!f.exists() || f.length() <= 0 || f.length() > MAX_FILE_BYTES) return null
            mapOf(
                "fileName" to f.name,
                "mimeType" to "audio/mp4",
                "bytes" to f.readBytes(),
                "path" to f.absolutePath,
            )
        } catch (_: Throwable) {
            try { r.release() } catch (_: Throwable) {}
            null
        }
    }

    private fun stopVoiceRecorderOnly() {
        recorder?.let { r ->
            try { r.stop() } catch (_: Throwable) {}
            try { r.release() } catch (_: Throwable) {}
        }
        recorder = null
        recordedFile = null
    }

    private fun playAudio(path: String): Boolean {
        stopAudio()
        return try {
            val managed = resolveManagedFile(path) ?: return false
            val mp = MediaPlayer().apply {
                setDataSource(managed.absolutePath)
                setOnCompletionListener {
                    it.release()
                    if (player === it) player = null
                    mainHandler.post {
                        methodChannel.invokeMethod("onAudioCompleted", path)
                    }
                }
                prepare()
                start()
            }
            player = mp
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun stopAudio() {
        player?.let { mp ->
            try { mp.stop() } catch (_: Throwable) {}
            try { mp.release() } catch (_: Throwable) {}
        }
        player = null
    }

    private fun getOrCreateKeyStoreAesKey(): SecretKey {
        val alias = "shechat_keystore_wrap_v1"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = ks.getKey(alias, null) as? SecretKey
        if (existing != null) return existing
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        gen.init(spec)
        return gen.generateKey()
    }

    private fun readVaultSecret(key: String): String? {
        return try {
            val prefs = activity.getSharedPreferences("shechat_keystore_vault_v1", Context.MODE_PRIVATE)
            val raw = prefs.getString(key, null) ?: return null
            val blob = Base64.decode(raw, Base64.DEFAULT)
            if (blob.size <= 12) return null
            val iv = blob.copyOfRange(0, 12)
            val cipherBytes = blob.copyOfRange(12, blob.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateKeyStoreAesKey(), GCMParameterSpec(128, iv))
            String(cipher.doFinal(cipherBytes), Charsets.UTF_8)
        } catch (_: Throwable) {
            null
        }
    }

    private fun writeVaultSecret(key: String, value: String) {
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKeyStoreAesKey())
            val iv = cipher.iv
            val enc = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
            val combined = ByteArray(iv.size + enc.size)
            System.arraycopy(iv, 0, combined, 0, iv.size)
            System.arraycopy(enc, 0, combined, iv.size, enc.size)
            val b64 = Base64.encodeToString(combined, Base64.NO_WRAP)
            activity.getSharedPreferences("shechat_keystore_vault_v1", Context.MODE_PRIVATE)
                .edit()
                .putString(key, b64)
                .apply()
        } catch (_: Throwable) {}
    }

    private fun wipeVaultSecrets() {
        try {
            activity.getSharedPreferences("shechat_keystore_vault_v1", Context.MODE_PRIVATE)
                .edit()
                .clear()
                .commit()
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            ks.deleteEntry("shechat_keystore_wrap_v1")
        } catch (_: Throwable) {}
    }

    fun dispose() {
        pendingResult = null
        stopVoiceRecorderOnly()
        stopAudio()
        methodChannel.setMethodCallHandler(null)
        vaultChannel.setMethodCallHandler(null)
    }
}
