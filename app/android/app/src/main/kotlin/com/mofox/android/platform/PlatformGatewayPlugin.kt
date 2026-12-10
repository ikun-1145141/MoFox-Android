package com.mofox.android.platform

import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.mofox.android.keepalive.MoFoxForegroundService
import com.mofox.android.runtime.sniffImageExtension
import com.mofox.android.runtime.writeChatImage
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Platform 总线。
 *
 * MethodChannel : mofox/platform
 *
 * 提供 SAF 文件导出/导入、聊天窗口的选图和保存到相册、保活提示、前台服务开关。
 */
class PlatformGatewayPlugin : PluginRegistry.ActivityResultListener {

    companion object {
        private const val REQ_EXPORT = 10001
        private const val REQ_IMPORT = 10002
        private const val REQ_PICK_IMAGES = 10003

        // SAF 导入的暂存文件：流式落盘后由 Dart 侧按需流式解压、用完即删。
        private const val SAF_IMPORT_TMP = "saf_import.zip"

        private const val GALLERY_DIR = "MoFox"
        private const val MAX_PICK_IMAGES = 4
        private const val MAX_PICK_IMAGE_BYTES = 20L * 1024 * 1024
        private val IMAGE_MIME_TYPES = mapOf(
            "jpg" to "image/jpeg",
            "jpeg" to "image/jpeg",
            "png" to "image/png",
            "gif" to "image/gif",
            "webp" to "image/webp",
        )

        // CPU partial wake lock：锁屏保活用。必须挂应用级单例——plugin 实例
        // 会随 Activity 重建，锁若挂在实例上会泄漏或重复 acquire。
        @Volatile
        private var cpuWakeLock: PowerManager.WakeLock? = null
        private val cpuWakeLockMutex = Any()
    }

    private var activity: Activity? = null
    private var pendingExportBytes: ByteArray? = null
    private var pendingResult: MethodChannel.Result? = null
    private var pendingImageDir: String? = null
    private var pendingImageLimit = MAX_PICK_IMAGES

    /** 通道的回应只能在主线程上给：读写图片在后台线程上做，做完切回来。 */
    private val mainThread = Handler(Looper.getMainLooper())

    fun attach(engine: FlutterEngine, activity: Activity) {
        this.activity = activity
        val ctx: Context = activity.applicationContext

        MethodChannel(engine.dartExecutor.binaryMessenger, "mofox/platform")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "exportToSaf" -> {
                        val suggestedName = call.argument<String>("suggestedName") ?: "export.zip"
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null) {
                            result.error("MISSING_BYTES", "bytes is required", null)
                            return@setMethodCallHandler
                        }
                        pendingExportBytes = bytes
                        pendingResult = result
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/zip"
                            putExtra(Intent.EXTRA_TITLE, suggestedName)
                        }
                        activity.startActivityForResult(intent, REQ_EXPORT)
                    }
                    "importFromSaf" -> {
                        pendingResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            val mimeTypes = arrayOf(
                                "application/zip",
                                "application/x-tar",
                                "application/x-xz",
                                "application/octet-stream",
                            )
                            putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
                        }
                        activity.startActivityForResult(intent, REQ_IMPORT)
                    }
                    "pickImages" -> {
                        val dir = call.argument<String>("dir")?.takeIf { it.isNotBlank() }
                        if (dir == null) {
                            result.error("MISSING_DIR", "dir is required", null)
                            return@setMethodCallHandler
                        }
                        pendingResult = result
                        pendingImageDir = dir
                        pendingImageLimit = (call.argument<Int>("limit") ?: MAX_PICK_IMAGES).coerceIn(1, MAX_PICK_IMAGES)
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "image/*"
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                        try {
                            activity.startActivityForResult(intent, REQ_PICK_IMAGES)
                        } catch (e: Exception) {
                            // 设备上没有能选图的应用。
                            pendingResult = null
                            pendingImageDir = null
                            result.error("NO_IMAGE_PICKER", e.message, null)
                        }
                    }
                    "saveImageToGallery" -> {
                        val path = call.argument<String>("path")?.takeIf { it.isNotBlank() }
                        if (path == null) {
                            result.error("MISSING_PATH", "path is required", null)
                            return@setMethodCallHandler
                        }
                        val ctx: Context = activity.applicationContext
                        Thread({
                            val answer = try {
                                saveImageToGallery(ctx, File(path))
                            } catch (e: Exception) {
                                mapOf("error" to (e.message ?: "保存失败"))
                            }
                            mainThread.post { result.success(answer) }
                        }, "ChatImageSave").start()
                    }
                    "openVendorAutostart" -> {
                        openVendorAutostart(activity)
                        result.success(null)
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        result.success(requestIgnoreBatteryOptimizations(activity))
                    }
                    "getKeepaliveStatus" -> {
                        result.success(getKeepaliveStatus(activity))
                    }
                    "setKeepScreenOn" -> {
                        setKeepScreenOn(activity, call.argument<Boolean>("enabled") == true)
                        result.success(null)
                    }
                    "setCpuWakeLock" -> {
                        setCpuWakeLock(
                            activity?.applicationContext ?: ctx,
                            call.argument<Boolean>("enabled") == true,
                        )
                        result.success(null)
                    }
                    "startForegroundService" -> {
                        val intent = Intent(ctx, MoFoxForegroundService::class.java)
                        MoFoxForegroundService.setKeepaliveEnabled(ctx, true)
                        ctx.startForegroundService(intent)
                        result.success(null)
                    }
                    "stopForegroundService" -> {
                        MoFoxForegroundService.setKeepaliveEnabled(ctx, false)
                        ctx.stopService(Intent(ctx, MoFoxForegroundService::class.java))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        val ctx = activity?.applicationContext ?: return false
        val res = pendingResult
        if (res == null) return false

        when (requestCode) {
            REQ_EXPORT -> {
                val uri = data?.data
                val bytes = pendingExportBytes
                if (uri != null && bytes != null && resultCode == Activity.RESULT_OK) {
                    try {
                        ctx.contentResolver.openOutputStream(uri)?.use { out ->
                            out.write(bytes)
                        }
                        res.success(uri.toString())
                    } catch (e: Exception) {
                        res.error("SAF_EXPORT_FAILED", e.message, null)
                    }
                } else {
                    res.success(null)
                }
                pendingExportBytes = null
                pendingResult = null
                return true
            }
            REQ_IMPORT -> {
                val uri = data?.data
                if (uri != null && resultCode == Activity.RESULT_OK) {
                    // 流式落盘到应用缓存：内存占用恒定，备份再大也不会撞上
                    // Java 堆上限（此前全量读堆，大备份 OOM 直接崩溃）。
                    val tmp = File(ctx.cacheDir, SAF_IMPORT_TMP)
                    try {
                        ctx.contentResolver.openInputStream(uri)?.use { inp ->
                            tmp.outputStream().use { out ->
                                inp.copyTo(out, 64 * 1024)
                            }
                        }
                        if (tmp.length() > 0L) {
                            res.success(tmp.absolutePath)
                        } else {
                            res.error("SAF_IMPORT_FAILED", "Cannot read file", null)
                        }
                    } catch (e: Exception) {
                        tmp.delete()
                        res.error("SAF_IMPORT_FAILED", e.message, null)
                    }
                } else {
                    res.success(null)
                }
                pendingResult = null
                return true
            }
            REQ_PICK_IMAGES -> {
                val dir = pendingImageDir
                val limit = pendingImageLimit
                pendingResult = null
                pendingImageDir = null
                val picked = if (resultCode == Activity.RESULT_OK) pickedImageUris(data) else emptyList()
                val uris = picked.take(limit)
                // 选多了的也算进"没能加入"里，界面上好一起提示。
                var failed = picked.size - uris.size
                val directory = dir?.let(::File)
                if (uris.isEmpty() || directory == null) {
                    res.success(mapOf("names" to emptyList<String>(), "failed" to failed))
                    return true
                }
                // 选到的可能在云盘里，读它要等下载；读写都不放在主线程上做。
                Thread({
                    val names = ArrayList<String>()
                    for (uri in uris) {
                        val name = try {
                            ctx.contentResolver.openInputStream(uri)?.use { readImage(it) }?.let { writeChatImage(directory, it) }
                        } catch (_: Exception) {
                            null
                        }
                        if (name != null) names += name else failed++
                    }
                    mainThread.post { res.success(mapOf("names" to names, "failed" to failed)) }
                }, "ChatImageImport").start()
                return true
            }
        }
        return false
    }

    private fun pickedImageUris(data: Intent?): List<Uri> {
        val clip = data?.clipData ?: return listOfNotNull(data?.data)
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }

    /** 读一张选中的图，最多 [MAX_PICK_IMAGE_BYTES]；再大的读到这里就停，不往内存里装。 */
    private fun readImage(input: InputStream): ByteArray? {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            total += read
            if (total > MAX_PICK_IMAGE_BYTES) return null
            out.write(buffer, 0, read)
        }
        return out.toByteArray()
    }

    /** 文件开头的十几个字节，用来认图片格式。 */
    private fun readHead(file: File): ByteArray {
        val buffer = ByteArray(32)
        var size = 0
        file.inputStream().use { stream ->
            while (size < buffer.size) {
                val read = stream.read(buffer, size, buffer.size - size)
                if (read < 0) break
                size += read
            }
        }
        return buffer.copyOf(size)
    }

    /**
     * 把一张聊天图片存进相册，返回给界面的说明。
     *
     * Android 10 起不用申请权限，直接写进系统相册的 Pictures/MoFox。更老的系统上没有
     * 存储权限，写不了公共目录，存到应用自己的图片目录里（卸载时一并删掉）。
     */
    private fun saveImageToGallery(ctx: Context, source: File): Map<String, Any?> {
        // 只认应用自己目录里的文件：路径是界面传来的，不给它读别处的机会。
        val allowed = listOfNotNull(ctx.dataDir, ctx.getExternalFilesDir(null), ctx.externalCacheDir, ctx.cacheDir)
            .map { it.canonicalPath + File.separator }
        require(allowed.any { source.canonicalPath.startsWith(it) }) { "只能保存聊天窗口里的图片" }
        require(source.isFile) { "图片文件不在了" }
        val extension = sniffImageExtension(readHead(source)) ?: error("不是支持的图片格式")
        val mime = IMAGE_MIME_TYPES.getValue(extension)
        val name = "MoFox_${SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())}.$extension"

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val base = ctx.getExternalFilesDir(Environment.DIRECTORY_PICTURES) ?: File(ctx.filesDir, Environment.DIRECTORY_PICTURES)
            val dir = File(base, GALLERY_DIR).apply { mkdirs() }
            val stem = name.removeSuffix(".$extension")
            var target = File(dir, name)
            var copy = 1
            while (target.exists()) target = File(dir, "$stem(${copy++}).$extension")
            source.copyTo(target, overwrite = false)
            MediaScannerConnection.scanFile(ctx, arrayOf(target.absolutePath), arrayOf(mime), null)
            return mapOf("location" to "app", "path" to target.absolutePath)
        }

        val resolver = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/$GALLERY_DIR")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: error("相册里建不了这个文件")
        try {
            val out = resolver.openOutputStream(uri) ?: error("相册里写不进去")
            out.use { stream -> source.inputStream().use { it.copyTo(stream, 64 * 1024) } }
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            // 留下一个一直是"写入中"的条目，相册里会看到一张打不开的图。
            resolver.delete(uri, null, null)
            throw e
        }
        return mapOf("location" to "gallery")
    }

    private fun requestIgnoreBatteryOptimizations(activity: Activity): Boolean {
        val packageName = activity.packageName
        val powerManager = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        if (powerManager.isIgnoringBatteryOptimizations(packageName)) return true

        val requestIntent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
            data = Uri.parse("package:$packageName")
        }
        return activity.startActivitySafely(requestIntent)
    }

    private fun getKeepaliveStatus(activity: Activity): Map<String, Any> {
        val packageName = activity.packageName
        val powerManager = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        return mapOf(
            "notificationsGranted" to NotificationManagerCompat.from(activity).areNotificationsEnabled(),
            "ignoringBatteryOptimizations" to powerManager.isIgnoringBatteryOptimizations(packageName),
            "foregroundServiceEnabled" to MoFoxForegroundService.isKeepaliveEnabled(activity.applicationContext),
            "bootReceiverDeclared" to true,
            "vendorAutostartInspectable" to false,
        )
    }

    private fun setKeepScreenOn(activity: Activity, enabled: Boolean) {
        activity.runOnUiThread {
            if (enabled) {
                activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        }
    }

    /**
     * CPU partial wake lock：锁屏保活。持有期间 SoC 不进深度休眠，proot 里的
     * QQ/node/python 在锁屏时继续运行。代价是整机耗电上升，由用户显式开关。
     */
    private fun setCpuWakeLock(ctx: Context, enabled: Boolean) {
        val pm = ctx.getSystemService(Context.POWER_SERVICE) as PowerManager
        synchronized(cpuWakeLockMutex) {
            if (enabled) {
                if (cpuWakeLock?.isHeld != true) {
                    cpuWakeLock = pm.newWakeLock(
                        PowerManager.PARTIAL_WAKE_LOCK,
                        "mofox:runtime-keepalive",
                    ).apply {
                        setReferenceCounted(false)
                        acquire()
                    }
                }
            } else {
                cpuWakeLock?.let { lock ->
                    if (lock.isHeld) lock.release()
                }
                cpuWakeLock = null
            }
        }
    }

    private fun openVendorAutostart(activity: Activity) {
        val packageName = activity.packageName
        val attempts = listOf(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.parse("package:$packageName")
            },
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        attempts.firstOrNull { activity.startActivitySafely(it) }
    }

    private fun Activity.startActivitySafely(intent: Intent): Boolean {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return runCatching {
            startActivity(intent)
        }.isSuccess
    }
}
