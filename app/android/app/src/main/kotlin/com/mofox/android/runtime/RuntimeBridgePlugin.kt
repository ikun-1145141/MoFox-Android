package com.mofox.android.runtime

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.StatFs
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Runtime 总线。
 *
 * MethodChannel  : mofox/runtime           （命令）
 * EventChannel   : mofox/runtime/events    （bootstrap 进度 / process / pty 输出）
 *
 * Shell（终端页用）走 native forkpty。xterm 的输入输出、resize、全屏应用控制序列都
 * 通过 PTY 传递，nano/top 这类程序才能按真实终端工作。
 */
class RuntimeBridgePlugin {
    private val events = RuntimeEventBus()
    private val executor = Executors.newSingleThreadExecutor()
    private val fileExecutor = RuntimeFileExecutor()
    private val shellExecutor = Executors.newCachedThreadPool()
    private val shellSessions = ConcurrentHashMap<String, ShellSession>()
    private var channel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var processManager: RuntimeProcessManager? = null

    fun attach(engine: FlutterEngine, context: Context) {
        val appContext = context.applicationContext
        val installer = RootfsInstaller(appContext)
        val processManager = RuntimeProcessManager(appContext, installer, events)
        this.processManager = processManager
        // 聊天桥是进程级单例（不能随 Flutter 页面销毁），事件总线跟着最新的实例走。
        OnebotProxy.attach(events)
        val fileService = RuntimeFileService(RootfsPathResolver(installer.ubuntuPath))

        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "mofox/runtime").also {
            methodChannel ->
            methodChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isBootstrapped" -> result.success(installer.isBootstrapped())
                    "getNativeLibraryDir" ->
                        result.success(appContext.applicationInfo.nativeLibraryDir)
                    "installBootstrap" -> runAsync(result) {
                        installer.install(
                            onProgress = { value -> events.emit("bootstrap", value) },
                            onLog = { line ->
                                events.emit(
                                    "install",
                                    mapOf("task" to "extractRootfs", "line" to line),
                                )
                            },
                        )
                        null
                    }
                    "runInstallTask" -> runAsync(result) {
                        val task = call.argument<String>("task") ?: error("Missing task")
                        val args = call.argument<Map<String, String>>("args") ?: emptyMap()
                        processManager.runInstallTask(task, args).toMap()
                    }
                    "startProcess" -> runAsync(result) {
                        val name = call.requireName()
                        val args = call.argument<Map<String, String>>("args") ?: emptyMap()
                        processManager.start(name, args)
                        null
                    }
                    "stopProcess" -> runAsync(result) {
                        processManager.stop(call.requireName())
                        null
                    }
                    "restartProcess" -> runAsync(result) {
                        val name = call.requireName()
                        val args = call.argument<Map<String, String>>("args") ?: emptyMap()
                        processManager.restart(name, args)
                        null
                    }
                    "processStatus" -> result.success(processManager.status())
                    "chatSend" -> runAsync(result) {
                        processManager.chatSend(
                            text = call.argument<String>("text").orEmpty(),
                            imageNames = call.argument<List<String>>("imageNames").orEmpty(),
                            reply = call.argument<Map<String, Any?>>("reply")?.let(::messageSummaryOf),
                        )
                    }
                    "chatSeed" -> runAsync(result) {
                        val entries = call.argument<List<Map<String, Any?>>>("entries").orEmpty()
                        processManager.chatRemember(entries.map(::messageSummaryOf))
                        null
                    }
                    "chatRecent" -> runAsync(result) {
                        processManager.chatRecent(call.argument<Int>("limit") ?: CHAT_RECENT_LIMIT)
                    }
                    "chatStatus" -> result.success(processManager.chatStatus())
                    "systemStats" -> runAsync(result) { systemStats(appContext) }
                    "openShell" -> runAsync(result) {
                        val cwd = call.argument<String>("cwd") ?: "/root"
                        openShell(processManager, cwd)
                    }
                    "writeShell" -> runAsync(result) {
                        val sessionId = call.argument<String>("sessionId")
                            ?: error("Missing sessionId")
                        val data = call.argument<String>("data") ?: ""
                        writeShell(sessionId, data)
                        null
                    }
                    "resizeShell" -> runAsync(result) {
                        val sessionId = call.argument<String>("sessionId")
                            ?: error("Missing sessionId")
                        val cols = call.argument<Int>("cols") ?: 80
                        val rows = call.argument<Int>("rows") ?: 24
                        resizeShell(sessionId, cols, rows)
                        null
                    }
                    "closeShell" -> runAsync(result) {
                        val sessionId = call.argument<String>("sessionId")
                            ?: error("Missing sessionId")
                        closeShell(sessionId)
                        null
                    }
                    "runAssistantCommand" -> runAsync(result) {
                        val command = call.argument<String>("command") ?: error("Missing command")
                        val cwd = call.argument<String>("cwd") ?: "/root"
                        val unrestricted = call.argument<Boolean>("unrestricted") ?: false
                        val commandResult = processManager.runAssistantCommand(command, cwd, unrestricted)
                        mapOf(
                            "exitCode" to commandResult.exitCode,
                            "output" to commandResult.output,
                            "timedOut" to commandResult.timedOut,
                            "truncated" to commandResult.truncated,
                        )
                    }
                    "cancelAssistantCommand" -> runAsync(result) {
                        processManager.cancelAssistantCommand()
                        null
                    }
                    "readFile" -> runAsync(result) {
                        val path = call.argument<String>("path") ?: error("Missing path")
                        readFileFromRootfs(installer, path)
                    }
                    "readFileBytes" -> runAsync(result) {
                        val path = call.argument<String>("path") ?: error("Missing path")
                        readFileBytesFromRootfs(installer, path)
                    }
                    "writeFiles" -> runAsync(result) {
                        val files = call.argument<List<Map<String, Any?>>>("files")
                            ?: error("Missing files")
                        writeFilesToRootfs(installer, files)
                    }
                    "fileExists" -> runAsync(result) {
                        val path = call.argument<String>("path") ?: error("Missing path")
                        fileExistsInRootfs(installer, path)
                    }
                    "listDir" -> runAsync(result) {
                        val path = call.argument<String>("path") ?: error("Missing path")
                        listDirInRootfs(installer, path)
                    }
                    "packToTar" -> runAsync(result) {
                        val paths = call.argument<List<String>>("paths") ?: error("Missing paths")
                        val dest = call.argument<String>("dest") ?: error("Missing dest")
                        packToTarInRootfs(processManager, paths, dest)
                    }
                    "listDirectory" -> runFileAsync(result, call) {
                        val scope = call.requireFileScope()
                        val pathSegments = call.requirePathSegments()
                        fileService.listDirectory(
                            scope = scope,
                            pathSegments = pathSegments,
                            limit = call.argument<Int>("limit") ?: 200,
                            cursor = call.argument<String>("cursor"),
                        ).toMap()
                    }
                    "statPath" -> runFileAsync(result, call) {
                        fileService.statPath(
                            scope = call.requireFileScope(),
                            pathSegments = call.requirePathSegments(),
                        ).toMap()
                    }
                    "readTextDocument" -> runFileAsync(result, call) {
                        fileService.readTextDocument(
                            scope = call.requireFileScope(),
                            pathSegments = call.requirePathSegments(),
                            maxBytes = call.argument<Int>("maxBytes") ?: MAX_TEXT_FILE_BYTES,
                        ).toMap()
                    }
                    "writeTextDocument" -> runFileAsync(result, call) {
                        fileService.writeTextDocument(
                            scope = call.requireFileScope(),
                            pathSegments = call.requirePathSegments(),
                            text = call.argument<String>("text") ?: error("Missing text"),
                            hasUtf8Bom = call.argument<Boolean>("hasUtf8Bom") ?: false,
                            writeMode = RootfsWriteMode.fromWireName(
                                call.argument<String>("writeMode")
                                    ?: error("Missing writeMode"),
                            ),
                            expectedRevision = call.argument<String>("expectedRevision"),
                        ).toMap()
                    }
                    "createDirectory" -> runFileAsync(result, call) {
                        fileService.createDirectory(
                            scope = call.requireFileScope(),
                            parentPathSegments = call.requirePathSegments("parentPathSegments"),
                            name = call.argument<String>("name") ?: error("Missing name"),
                        )
                        null
                    }
                    "renameEntry" -> runFileAsync(result, call) {
                        fileService.renameEntry(
                            scope = call.requireFileScope(),
                            pathSegments = call.requirePathSegments(),
                            newName = call.argument<String>("newName") ?: error("Missing newName"),
                        )
                        null
                    }
                    "deleteEntry" -> runFileAsync(result, call) {
                        fileService.deleteEntry(
                            scope = call.requireFileScope(),
                            pathSegments = call.requirePathSegments(),
                            recursive = call.argument<Boolean>("recursive") ?: false,
                        )
                        null
                    }
                    else -> result.notImplemented()
                }
            }
        }

        eventChannel = EventChannel(
            engine.dartExecutor.binaryMessenger,
            "mofox/runtime/events",
        ).also { channel ->
            channel.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    this@RuntimeBridgePlugin.events.attach(events)
                }
                override fun onCancel(arguments: Any?) {
                    this@RuntimeBridgePlugin.events.attach(null)
                }
            })
        }
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        channel = null
        eventChannel = null
        events.attach(null)
        processManager?.cancelAssistantCommand()
        processManager = null
        shellSessions.keys.toList().forEach(::closeShell)
        fileExecutor.shutdown()
        executor.shutdownNow()
        shellExecutor.shutdownNow()
    }

    private fun openShell(processManager: RuntimeProcessManager, cwd: String): String {
        val sessionId = UUID.randomUUID().toString()
        val script = processManager.scripts.interactiveShellScript(cwd)
        val pty = NativePty.start(
            command = processManager.commandBuilder.scriptCommand(script),
            environment = processManager.commandBuilder.environment(),
            cwd = processManager.installer.homeDir.absolutePath,
            cols = 80,
            rows = 24,
        ) ?: error("Failed to start PTY shell")
        val session = ShellSession(pty)
        shellSessions[sessionId] = session

        shellExecutor.execute {
            val buffer = ByteArray(4096)
            try {
                while (true) {
                    val read = NativePty.nativeRead(session.pty.fd, buffer, 0, buffer.size)
                    if (read <= 0) break
                    val chunk = String(buffer, 0, read, Charsets.UTF_8)
                    events.emit("pty", mapOf("sessionId" to sessionId, "data" to chunk))
                }
            } catch (_: Throwable) {
                // stream closed — fall through to exit notify
            }
            val code = try { NativePty.nativeWait(session.pty.pid) } catch (_: Throwable) { -1 }
            events.emit(
                "pty",
                mapOf("sessionId" to sessionId, "data" to "\r\n[shell exited with $code]\r\n", "exit" to code),
            )
            shellSessions.remove(sessionId)
        }
        return sessionId
    }

    private fun writeShell(sessionId: String, data: String) {
        val session = shellSessions[sessionId] ?: return
        try {
            val bytes = data.toByteArray(Charsets.UTF_8)
            NativePty.nativeWrite(session.pty.fd, bytes, 0, bytes.size)
        } catch (_: Throwable) {
            // pipe broken — session reader will emit exit notice
        }
    }

    private fun resizeShell(sessionId: String, cols: Int, rows: Int) {
        val session = shellSessions[sessionId] ?: return
        NativePty.nativeResize(session.pty.fd, cols, rows)
    }

    private fun closeShell(sessionId: String) {
        val session = shellSessions.remove(sessionId) ?: return
        try { NativePty.nativeKill(session.pty.pid) } catch (_: Throwable) {}
        try { NativePty.nativeClose(session.pty.fd) } catch (_: Throwable) {}
    }

    private fun systemStats(context: Context): Map<String, Any?> {
        val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memoryInfo = ActivityManager.MemoryInfo()
        activityManager.getMemoryInfo(memoryInfo)

        val dataStats = StatFs(Environment.getDataDirectory().absolutePath)
        val appStats = StatFs(context.filesDir.absolutePath)
        val totalMemory = memoryInfo.totalMem
        val availableMemory = memoryInfo.availMem
        val totalStorage = dataStats.blockCountLong * dataStats.blockSizeLong
        val availableStorage = dataStats.availableBlocksLong * dataStats.blockSizeLong

        return mapOf(
            "memoryTotal" to totalMemory,
            "memoryAvailable" to availableMemory,
            "memoryUsed" to totalMemory - availableMemory,
            "storageTotal" to totalStorage,
            "storageAvailable" to availableStorage,
            "storageUsed" to totalStorage - availableStorage,
            "appDataTotal" to appStats.blockCountLong * appStats.blockSizeLong,
            "appDataAvailable" to appStats.availableBlocksLong * appStats.blockSizeLong,
            "deviceName" to listOf(Build.MANUFACTURER, Build.MODEL)
                .filter { it.isNotBlank() }
                .joinToString(" "),
            "socName" to socName(),
            "androidVersion" to Build.VERSION.RELEASE,
            "sdkInt" to Build.VERSION.SDK_INT,
            "supportedAbis" to Build.SUPPORTED_ABIS.joinToString(", "),
            "kernel" to System.getProperty("os.version").orEmpty(),
            "rootfsPath" to File(context.filesDir, "usr").absolutePath,
            "appDataPath" to context.filesDir.absolutePath,
        )
    }

    private fun socName(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val model = listOf(Build.SOC_MANUFACTURER, Build.SOC_MODEL)
                .filter { it.isNotBlank() && it != "unknown" }
                .joinToString(" ")
            if (model.isNotBlank()) return model
        }
        return listOf(Build.HARDWARE, Build.BOARD)
            .filter { it.isNotBlank() && it != "unknown" }
            .distinct()
            .joinToString(" ")
    }

    private fun runAsync(
        result: MethodChannel.Result,
        block: () -> Any?,
    ) {
        executor.execute {
            try {
                result.success(block())
            } catch (error: Throwable) {
                result.error("RUNTIME_ERROR", error.message, null)
            }
        }
    }

    /** 界面交来的一条消息的摘要。数字在通道那头可能是 Integer 也可能是 Long。 */
    private fun messageSummaryOf(raw: Map<String, Any?>): MessageSummary = MessageSummary(
        id = (raw["id"] as? Number)?.toLong() ?: 0L,
        local = raw["local"] == true,
        role = raw["role"] as? String ?: "",
        text = raw["text"] as? String ?: "",
        hasImage = raw["hasImage"] == true,
        timeSec = (raw["timeSec"] as? Number)?.toLong() ?: 0L,
    )

    private fun runFileAsync(
        result: MethodChannel.Result,
        call: io.flutter.plugin.common.MethodCall,
        block: () -> Any?,
    ) {
        val requestId = call.argument<String>("requestId")?.takeIf(String::isNotBlank)
        if (requestId == null) {
            val error = RuntimeFileException(
                code = RuntimeFileErrorCode.INVALID_PATH,
                operation = "decodeRequest",
                message = "Missing requestId",
            )
            result.error(error.code.name, error.message, error.details())
            return
        }
        runFileAsync(result, requestId, block)
    }

    private fun runFileAsync(
        result: MethodChannel.Result,
        requestId: String,
        block: () -> Any?,
    ) {
        try {
            fileExecutor.execute {
                try {
                    result.success(
                        mapOf(
                            "requestId" to requestId,
                            "payload" to block(),
                        ),
                    )
                } catch (error: RuntimeFileException) {
                    result.error(error.code.name, error.message, error.details(requestId))
                } catch (_: Throwable) {
                    val error = RuntimeFileException(
                        code = RuntimeFileErrorCode.IO_ERROR,
                        operation = "fileRequest",
                        message = "File operation failed",
                        retryable = true,
                    )
                    result.error(error.code.name, error.message, error.details(requestId))
                }
            }
        } catch (error: RuntimeFileException) {
            result.error(error.code.name, error.message, error.details(requestId))
        }
    }

    private fun io.flutter.plugin.common.MethodCall.requireName(): String {
        return argument<String>("name") ?: error("Missing process name")
    }

    private fun io.flutter.plugin.common.MethodCall.requireFileScope(): RootfsScope {
        val raw = argument<Map<String, Any?>>("scope") ?: error("Missing scope")
        val kind = raw["kind"] as? String ?: error("Missing scope kind")
        val instanceId = raw["instanceId"] as? String ?: error("Missing instanceId")
        return RootfsScope(
            kind = RootfsScopeKind.fromWireName(kind),
            instanceId = instanceId,
            instanceRootPath = raw["instanceRootPath"] as? String,
        )
    }

    private fun io.flutter.plugin.common.MethodCall.requirePathSegments(
        name: String = "pathSegments",
    ): List<String> {
        val raw = argument<List<*>>(name) ?: error("Missing $name")
        return raw.map { segment -> segment as? String ?: error("Invalid $name") }
    }

    private fun InstallTaskResult.toMap(): Map<String, Any?> {
        return mapOf(
            "success" to success,
            "logs" to logs,
            "qrPayload" to qrPayload,
            "error" to error,
        )
    }

    private fun readFileFromRootfs(
        installer: RootfsInstaller,
        rootfsPath: String,
    ): String {
        val cleanPath = rootfsPath.removePrefix("/")
        val file = File(installer.ubuntuPath, cleanPath)
        if (!file.exists()) return ""
        return file.readText()
    }

    private fun readFileBytesFromRootfs(
        installer: RootfsInstaller,
        rootfsPath: String,
    ): ByteArray {
        val file = resolveRootfsPath(installer, rootfsPath)
        if (!file.exists() || !file.isFile) return ByteArray(0)
        return file.readBytes()
    }

    private fun writeFilesToRootfs(
        installer: RootfsInstaller,
        entries: List<Map<String, Any?>>,
    ): Int {
        require(entries.size <= MAX_IMPORT_FILES) { "备份文件数量超过上限" }

        var totalBytes = 0L
        val files = entries.map { entry ->
            val path = entry["path"] as? String ?: error("Missing file path")
            val bytes = entry["bytes"] as? ByteArray ?: error("Missing file bytes: $path")
            require(bytes.size <= MAX_IMPORT_FILE_BYTES) { "单个备份文件过大: $path" }
            totalBytes += bytes.size
            require(totalBytes <= MAX_IMPORT_TOTAL_BYTES) { "备份解压后体积超过上限" }
            resolveRootfsPath(installer, path) to bytes
        }

        for ((target, bytes) in files) {
            require(!target.isDirectory) { "目标路径是目录: ${target.path}" }
            val parent = target.parentFile ?: error("Invalid target: ${target.path}")
            check(parent.mkdirs() || parent.isDirectory) { "无法创建目录: ${parent.path}" }
            val temp = File(parent, ".${target.name}.mofox-import-${UUID.randomUUID()}")
            try {
                temp.writeBytes(bytes)
                if (target.exists() && !target.delete()) {
                    error("无法覆盖文件: ${target.path}")
                }
                if (!temp.renameTo(target)) {
                    temp.copyTo(target, overwrite = true)
                    check(temp.delete()) { "无法清理临时文件: ${temp.path}" }
                }
            } finally {
                if (temp.exists()) temp.delete()
            }
        }
        return files.size
    }

    private fun resolveRootfsPath(
        installer: RootfsInstaller,
        rootfsPath: String,
    ): File {
        require(rootfsPath.startsWith('/')) { "rootfs path must be absolute" }
        require('\u0000' !in rootfsPath) { "rootfs path contains NUL" }
        val root = installer.ubuntuPath.canonicalFile
        val target = File(root, rootfsPath.removePrefix("/")).canonicalFile
        val rootPrefix = root.path + File.separator
        require(target.path.startsWith(rootPrefix)) { "rootfs path escapes root: $rootfsPath" }
        return target
    }

    private fun fileExistsInRootfs(
        installer: RootfsInstaller,
        rootfsPath: String,
    ): Boolean {
        val cleanPath = rootfsPath.removePrefix("/")
        return File(installer.ubuntuPath, cleanPath).exists()
    }

    private fun listDirInRootfs(
        installer: RootfsInstaller,
        rootfsPath: String,
    ): List<Map<String, Any>> {
        val cleanPath = rootfsPath.removePrefix("/")
        val dir = File(installer.ubuntuPath, cleanPath)
        if (!dir.exists() || !dir.isDirectory) return emptyList()
        return dir.listFiles()?.map { f ->
            mapOf(
                "name" to f.name,
                "isDir" to f.isDirectory,
                "size" to f.length(),
            )
        } ?: emptyList()
    }

    private fun packToTarInRootfs(
        processManager: RuntimeProcessManager,
        paths: List<String>,
        destPath: String,
    ): String {
        val script = processManager.scripts.packTarScript(paths, destPath)
        val builder = ProcessBuilder(processManager.commandBuilder.scriptCommand(script))
            .directory(processManager.installer.homeDir)
            .redirectErrorStream(true)
        builder.environment().putAll(processManager.commandBuilder.environment())
        val process = builder.start()
        val output = process.inputStream.bufferedReader().readText()
        val code = process.waitFor()
        if (code != 0) {
            error("tar failed (code=$code): $output")
        }
        val cleanDest = destPath.removePrefix("/")
        return File(processManager.installer.ubuntuPath, cleanDest).absolutePath
    }
}

private data class ShellSession(val pty: PtyProcess)

private const val MAX_IMPORT_FILES = 10_000
private const val MAX_IMPORT_FILE_BYTES = 128 * 1024 * 1024
private const val MAX_IMPORT_TOTAL_BYTES = 512L * 1024 * 1024
private const val CHAT_RECENT_LIMIT = 300
