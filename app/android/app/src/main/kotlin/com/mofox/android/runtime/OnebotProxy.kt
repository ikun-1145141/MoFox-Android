package com.mofox.android.runtime

import android.util.Log
import org.java_websocket.WebSocket
import org.java_websocket.client.WebSocketClient
import org.java_websocket.handshake.ClientHandshake
import org.java_websocket.handshake.ServerHandshake
import org.java_websocket.server.WebSocketServer
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.URI
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 聊天桥：坐在 SnowLuma 和 Bot 的 OneBot 适配器之间的本地 WebSocket 代理。
 *
 * ```
 * SnowLuma ──ws──▶ 本代理（监听实例的 WS 端口）──ws──▶ Bot 适配器（内部端口）
 *                      ▲
 *                 聊天窗口（进程内直接调用，不走端口）
 * ```
 *
 * 帧处理规则见 [OnebotProxyCore]；本类只管连接、线程和事件推送。
 *
 * 端口时序（很重要）：
 * - 代理只在连上 Bot 适配器之后才监听 WS 端口。Bot 没起来时 SnowLuma 得到的
 *   是"连接被拒绝"，和没有代理时完全一样。
 * - 关闭开关时 Bot 适配器要回到 WS 端口，所以 [prepareForBot] 会先等代理把端口
 *   放掉，调用方才去启动 Bot。
 *
 * 日志不写消息内容：启动器的"一键导出"会带走日志。
 */
object OnebotProxy {
    private const val TAG = "OnebotProxy"
    private const val CONNECT_TIMEOUT_SECONDS = 3L
    private const val RECONNECT_DELAY_MS = 1000L
    private const val SERVER_STOP_TIMEOUT_MS = 1000
    private const val LIFECYCLE_TIMEOUT_SECONDS = 5L
    private const val LISTEN_RETRY_MS = 5_000L
    private const val LISTEN_RETRY_MAX_MS = 60_000L

    /** 启停操作串行执行，保证监听的启动和停止不会并发。 */
    private val executor = Executors.newSingleThreadExecutor()
    private val sessionLock = Any()

    @Volatile
    private var events: RuntimeEventBus? = null

    @Volatile
    private var session: Session? = null

    private class Session(
        val wsPort: Int,
        val upstreamPort: Int,
        val core: OnebotProxyCore,
        /** Bot 来取窗口发出的图片要经过的服务；没起来时为 null。 */
        val imageServer: ChatImageServer? = null,
    ) {
        /** Bot 已停止时为 false：连接循环和各个回调都不再做事。 */
        @Volatile
        var active = true

        /** 保证同一时刻只有一个连接循环在跑。 */
        val connecting = AtomicBoolean(false)
        val serverLock = Any()

        /** 保证同一时刻只有一个"过会儿再监听"在排队。 */
        val listenRetryPending = AtomicBoolean(false)

        /** 监听出的服务端级错误。为 true 时现有的监听实例已经不能用了。 */
        @Volatile
        var listenBroken = false

        /** 连续监听失败了几次，用来拉长重试的间隔。 */
        @Volatile
        var listenFailures = 0

        @Volatile
        var server: ProxyServer? = null

        @Volatile
        var client: ProxyClient? = null

        @Volatile
        var downstream: WebSocket? = null
    }

    fun attach(bus: RuntimeEventBus) {
        events = bus
    }

    /**
     * Bot 启动前调用。
     *
     * [args] 里和聊天桥有关的键：
     * - `chatBridge`：为 "1" 表示开关开启；
     * - `wsPort`：实例的 WS 端口，代理监听它，SnowLuma 连它；
     * - `onebotPort`：Bot 适配器实际监听的内部端口；
     * - `ownerQq` / `botQq`：识别主人私聊用；
     * - `chatImageDir`：这个实例的聊天图片目录。没有它，或者给它配的取图服务起不来，
     *   窗口发不了图片（界面上这条消息显示没发出去），收图和文字都不受影响。
     */
    fun prepareForBot(args: Map<String, String>) {
        runOnLifecycleThread { teardown() }
        val wsPort = args["wsPort"]?.trim()?.toIntOrNull() ?: return
        if (args["chatBridge"] != "1") return
        val upstreamPort = args["onebotPort"]?.trim()?.toIntOrNull() ?: return
        // 内部端口和 WS 端口相同时代理没有立足之地，按未启用处理。
        if (upstreamPort == wsPort) {
            Log.w(TAG, "内部端口与 WS 端口相同（$wsPort），聊天桥未启用")
            return
        }
        val imageDir = args["chatImageDir"]?.trim()?.takeIf { it.isNotEmpty() }?.let(::File)
        val imageServer = imageDir?.let { ChatImageServer(it) }?.takeIf { it.start() }
        val images = if (imageDir != null && imageServer != null) DiskImageStore(imageDir, imageServer) else ChatImageStore.NONE
        val started = Session(
            wsPort = wsPort,
            upstreamPort = upstreamPort,
            core = OnebotProxyCore(args["ownerQq"].orEmpty(), args["botQq"].orEmpty(), images),
            imageServer = imageServer,
        )
        synchronized(sessionLock) { session = started }
        emitStatus(started, started.core.status())
        val imageNote = imageServer?.let { "；图片服务 127.0.0.1:${it.port}" }.orEmpty()
        Log.i(TAG, "聊天桥已就位：SnowLuma → 127.0.0.1:$wsPort（代理）→ 127.0.0.1:$upstreamPort（Bot）$imageNote")
        Thread({ connectLoop(started) }, "OnebotProxy-connect").start()
    }

    /** Bot 开始停止时调用：立刻放掉端口，让 SnowLuma 尽早知道要重连。 */
    fun onBotStopping() {
        runOnLifecycleThread {
            currentSession()?.let { closeAll(it) }
        }
    }

    /** Bot 进程退出后调用。 */
    fun onBotExited() {
        runOnLifecycleThread { teardown() }
    }

    /**
     * 聊天窗口发消息。返回 `ok` 与消息，或 `error`。
     *
     * @param imageNames 已经在聊天图片目录里的图片
     * @param reply 要引用的消息；不引用时为 null
     */
    fun send(
        text: String,
        imageNames: List<String> = emptyList(),
        reply: MessageSummary? = null,
    ): Map<String, Any?> {
        val current = currentSession() ?: return failure("聊天窗口未启用")
        val actions = try {
            current.core.inject(text, imageNames, reply)
        } catch (e: IllegalArgumentException) {
            return failure(e.message ?: "消息无效")
        } catch (e: IllegalStateException) {
            return failure(e.message ?: "Bot 尚未就绪")
        }
        execute(current, actions)
        return mapOf("ok" to true, "message" to actions.message?.let(::toMap))
    }

    /**
     * 把聊天记录里的消息交给代理记着。Bot 每次连上来之后界面调一次：代理的消息表
     * 只在内存里，而 Bot 的聊天历史还在，它回过头引用较早的窗口消息时要答得上来。
     */
    fun remember(entries: List<MessageSummary>) {
        currentSession()?.core?.rememberHistory(entries)
    }

    /** 最近的聊天消息，按时间升序。 */
    fun recent(limit: Int): List<Map<String, Any?>> =
        currentSession()?.core?.recent(limit)?.map(::toMap).orEmpty()

    fun status(): Map<String, Any?> {
        val current = currentSession()
            ?: return toMap(ChatBridgeStatus()) + ("enabled" to false)
        return toMap(current.core.status()) + ("enabled" to true)
    }

    // ── 生命周期 ──

    private fun <T> runOnLifecycleThread(block: () -> T): T =
        executor.submit(block).get(LIFECYCLE_TIMEOUT_SECONDS, TimeUnit.SECONDS)

    private fun currentSession(): Session? = synchronized(sessionLock) { session }

    private fun teardown() {
        val stopped = synchronized(sessionLock) { session.also { session = null } } ?: return
        stopped.active = false
        closeAll(stopped)
        // Bot 进程的退出回调会把状态归零；这里只在核心还以为连着时补一次。
        execute(stopped, stopped.core.onUpstreamDisconnected())
        emitStatus(stopped, ChatBridgeStatus())
    }

    private fun closeAll(current: Session) {
        synchronized(current.serverLock) {
            current.server?.let { server ->
                try {
                    server.stop(SERVER_STOP_TIMEOUT_MS)
                } catch (e: Exception) {
                    Log.w(TAG, "停止监听 ${current.wsPort} 失败", e)
                }
            }
            current.server = null
            current.downstream = null
        }
        current.client?.let { client ->
            try {
                client.close()
            } catch (e: Exception) {
                Log.w(TAG, "关闭上游连接失败", e)
            }
        }
        current.client = null
        // 取图服务跟着 Bot 走：Bot 停了就没人来取图了。
        current.imageServer?.stop()
    }

    /** 连接 Bot 适配器，连不上就每秒重试，直到连上或 Bot 停止。 */
    private fun connectLoop(current: Session) {
        if (!current.connecting.compareAndSet(false, true)) return
        try {
            while (current.active) {
                val client = ProxyClient(current)
                current.client = client
                val connected = try {
                    client.connectBlocking(CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                } catch (e: Exception) {
                    false
                }
                if (connected) {
                    // 连上的瞬间 Bot 可能正好被停掉，这时不能再去监听端口。
                    if (!current.active) client.close()
                    return
                }
                if (!current.active) return
                try {
                    Thread.sleep(RECONNECT_DELAY_MS)
                } catch (_: InterruptedException) {
                    return
                }
            }
        } finally {
            current.connecting.set(false)
        }
    }

    // ── 执行核心给出的动作 ──

    private fun execute(current: Session, actions: ProxyActions) {
        actions.listen?.let { shouldListen ->
            if (shouldListen) {
                startServer(current)
            } else {
                stopServer(current)
                disconnectDownstream(current)
            }
        }
        if (actions.disconnectDownstream) disconnectDownstream(current)
        actions.upstreamFrame?.let { sendUpstream(current, it) }
        actions.downstreamFrame?.let { frame ->
            // 刚判定可以转发、SnowLuma 却恰好断了：替它回应，别让 Bot 干等。
            if (!sendDownstream(current, frame)) {
                current.core.noClientResponse(frame)?.let { sendUpstream(current, it) }
            }
        }
        actions.message?.let { emit("message", mapOf("message" to toMap(it))) }
        actions.messageIdUpdate?.let { emit("messageId", mapOf("was" to it.was, "messageId" to it.messageId)) }
        actions.status?.let { emitStatus(current, it) }
    }

    /**
     * 库的回调都在它自己的线程上跑，回调里抛出去的异常没有人接，那条线程会
     * 就此死掉：之后对端发来的东西再也过不来，而且不会有任何报错。所以回调
     * 里的一切都包在这里面，出错就记下来、跳过这一件事。
     */
    private inline fun safely(what: String, block: () -> Unit) {
        try {
            block()
        } catch (e: Throwable) {
            Log.e(TAG, "$what 时出错，已跳过", e)
            // 也写进 Bot 的控制台。只留在系统日志里的话，用户根本无从得知。
            events?.emit(
                "process",
                mapOf("name" to "bot", "line" to "[bot] 聊天桥：$what 时出错（${e.javaClass.simpleName}），已跳过这一步"),
            )
        }
    }

    private fun startServer(current: Session) {
        synchronized(current.serverLock) {
            if (!current.active) return
            val existing = current.server
            if (existing != null) {
                if (!current.listenBroken) return
                // 上一个监听实例出过服务端级别的错误，先把它收掉再重新监听。
                current.server = null
                current.downstream = null
                current.listenBroken = false
                try {
                    existing.stop(SERVER_STOP_TIMEOUT_MS)
                } catch (e: Exception) {
                    Log.w(TAG, "停掉出错的监听 ${current.wsPort} 失败", e)
                }
            }
            // 先自己试绑一次。这个版本的库绑定失败时只报一个笼统的错误，
            // 试绑能拿到明确的"端口被占用"，也不会留下半启动的监听实例。
            try {
                ServerSocket().use { probe ->
                    probe.reuseAddress = true
                    probe.bind(InetSocketAddress("127.0.0.1", current.wsPort))
                }
            } catch (e: IOException) {
                Log.e(TAG, "端口 ${current.wsPort} 无法监听", e)
                execute(current, current.core.onListenError("端口 ${current.wsPort} 被占用或无法监听"))
                scheduleListenRetry(current)
                return
            }
            val server = ProxyServer(current).apply {
                // Bot 重启后代理要在同一个端口上重新监听，而这时上一次监听留下的
                // 连接可能还在系统里等一会（TIME_WAIT）。Linux 上不开端口复用
                // 这种情况会绑不上，所以开着。开发机上试不出这个差别，尚未在
                // 真机上验证过它是否必要。
                isReuseAddr = true
            }
            current.server = server
            // 新的实例从零开始：之前记下的"出错了"不属于它。
            current.listenBroken = false
            try {
                server.start()
            } catch (e: Exception) {
                current.server = null
                Log.e(TAG, "启动监听 ${current.wsPort} 失败", e)
                execute(current, current.core.onListenError("端口 ${current.wsPort} 无法监听"))
                scheduleListenRetry(current)
            }
        }
    }

    /**
     * 监听失败后隔一会儿再试。端口被占可能是暂时的（别的程序还没退干净），
     * 等到它空出来就该自动恢复，不必让用户重启 Bot。
     *
     * 一次不成等得更久一点，最长一分钟一次；监听成功后由 [ProxyServer.onStart] 清零。
     */
    private fun scheduleListenRetry(current: Session) {
        if (!current.listenRetryPending.compareAndSet(false, true)) return
        val attempt = current.listenFailures++
        val delay = minOf(LISTEN_RETRY_MAX_MS, LISTEN_RETRY_MS shl minOf(attempt, 4))
        Thread({
            try {
                Thread.sleep(delay)
            } catch (_: InterruptedException) {
                return@Thread
            }
            current.listenRetryPending.set(false)
            // Bot 还连着、而且还没监听起来，才值得再试。断开了就等下次连上
            // 时的常规流程；已经监听起来就更不该动它。
            val status = current.core.status()
            if (current.active &&
                current === currentSession() &&
                status.upstreamConnected &&
                !status.listening
            ) {
                startServer(current)
            }
        }, "OnebotProxy-listen-retry").start()
    }

    private fun stopServer(current: Session) {
        synchronized(current.serverLock) {
            val server = current.server ?: return
            current.server = null
            current.downstream = null
            try {
                server.stop(SERVER_STOP_TIMEOUT_MS)
            } catch (e: Exception) {
                Log.w(TAG, "停止监听 ${current.wsPort} 失败", e)
            }
        }
    }

    private fun disconnectDownstream(current: Session) {
        current.downstream?.let { conn ->
            try {
                conn.close()
            } catch (e: Exception) {
                Log.w(TAG, "断开 SnowLuma 连接失败", e)
            }
        }
    }

    private fun sendUpstream(current: Session, frame: String) {
        val client = current.client?.takeIf { it.isOpen } ?: run {
            Log.w(TAG, "Bot 未连接，丢弃一帧（${frame.length} 字符）")
            return
        }
        try {
            client.send(frame)
        } catch (e: Exception) {
            Log.w(TAG, "发往 Bot 失败", e)
        }
    }

    /** @return 是否真的发出去了。 */
    private fun sendDownstream(current: Session, frame: String): Boolean {
        val conn = current.downstream?.takeIf { it.isOpen } ?: return false
        return try {
            conn.send(frame)
            true
        } catch (e: Exception) {
            Log.w(TAG, "发往 SnowLuma 失败", e)
            false
        }
    }

    // ── 与界面通信 ──

    private fun emit(type: String, body: Map<String, Any?>) {
        events?.emit("chat", mapOf("type" to type) + body)
    }

    private fun emitStatus(current: Session, status: ChatBridgeStatus) {
        emit("status", mapOf("status" to (toMap(status) + ("enabled" to current.active))))
    }

    private fun toMap(message: ChatMessage): Map<String, Any?> = mapOf(
        "seq" to message.seq,
        "role" to message.role,
        "text" to message.text,
        "time" to message.time,
        "origin" to message.origin,
        "images" to message.images.map { mapOf("name" to it.name, "url" to it.url) },
        "quote" to message.quote?.let {
            mapOf(
                "role" to it.role,
                "text" to it.text,
                "hasImage" to it.hasImage,
                "messageId" to it.id,
                "messageLocal" to it.local,
            )
        },
        "messageId" to message.messageId,
        "messageLocal" to message.messageIdIsLocal,
    )

    private fun toMap(status: ChatBridgeStatus): Map<String, Any?> = mapOf(
        "upstreamConnected" to status.upstreamConnected,
        "listening" to status.listening,
        "listenError" to status.listenError,
        "protocolConnected" to status.protocolConnected,
        "qqOnline" to status.qqOnline,
    )

    private fun failure(message: String): Map<String, Any?> = mapOf("ok" to false, "error" to message)

    // ── WebSocket 端点 ──

    /** 连往 Bot 适配器的那一端。 */
    private class ProxyClient(private val current: Session) :
        WebSocketClient(URI("ws://127.0.0.1:${current.upstreamPort}")) {

        init {
            // 不主动发 ping。对端各有各的保活：Bot 适配器每 20 秒 ping 一次。
            // 对端发来的 ping 由这个库自动回 pong，不经过下面的代码——少了这些
            // pong，对端会判定连接假死并重连。
            connectionLostTimeout = 0
        }

        override fun onOpen(handshake: ServerHandshake) {
            if (!current.active) {
                close()
                return
            }
            safely("处理 Bot 连接建立") {
                execute(current, current.core.onUpstreamConnected())
            }
        }

        override fun onClose(code: Int, reason: String, remote: Boolean) {
            safely("处理 Bot 连接断开") {
                execute(current, current.core.onUpstreamDisconnected())
            }
            if (current.active) {
                Thread({ connectLoop(current) }, "OnebotProxy-connect").start()
            }
        }

        override fun onMessage(message: String) {
            if (!current.active) return
            safely("处理 Bot 发来的帧") {
                execute(current, current.core.onUpstreamFrame(message))
            }
        }

        override fun onMessage(bytes: ByteBuffer) {
            // OneBot 只用文本帧。真来了二进制帧就原样转给 SnowLuma，不看内容。
            if (!current.active) return
            safely("转发二进制帧") {
                current.downstream?.takeIf { it.isOpen }?.send(bytes)
            }
        }

        override fun onError(ex: Exception) {
            Log.w(TAG, "Bot 连接异常", ex)
        }
    }

    /** 给 SnowLuma 连的那一端，监听实例的 WS 端口。 */
    private class ProxyServer(private val current: Session) :
        WebSocketServer(InetSocketAddress("127.0.0.1", current.wsPort)) {

        init {
            // 不主动发 ping。SnowLuma 自己每 30 秒 ping 一次，连续约 90 秒收不到
            // 任何回应就判定连接假死并重连；它的 ping 由这个库自动回 pong，
            // 不经过下面的代码。
            connectionLostTimeout = 0
        }

        override fun onStart() {
            current.listenFailures = 0
            safely("处理监听启动完成") {
                execute(current, current.core.onListeningStarted())
            }
        }

        override fun onOpen(conn: WebSocket, handshake: ClientHandshake) {
            val path = conn.resourceDescriptor.orEmpty()
            if (!current.active || (path.isNotEmpty() && path != "/")) {
                // 与 Bot 适配器的行为一致：只接受根路径。
                conn.close(4000, "Path mismatch")
                return
            }
            // SnowLuma 只有一条连接；万一来了第二条，以新的为准，旧的那条发来的
            // 帧不再采用。不主动关旧的：关掉它 SnowLuma 会重连，可能来回抖。
            current.downstream = conn
            safely("处理 SnowLuma 连入") {
                execute(current, current.core.onDownstreamOpened())
            }
        }

        override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) {
            if (current.downstream !== conn) return
            current.downstream = null
            safely("处理 SnowLuma 断开") {
                execute(current, current.core.onDownstreamClosed())
            }
        }

        override fun onMessage(conn: WebSocket, message: String) {
            if (conn !== current.downstream || !current.active) return
            safely("处理 SnowLuma 发来的帧") {
                execute(current, current.core.onDownstreamFrame(message))
            }
        }

        override fun onMessage(conn: WebSocket, message: ByteBuffer) {
            // OneBot 只用文本帧。真来了二进制帧就原样转过去，不去看内容。
            if (conn !== current.downstream || !current.active) return
            safely("转发二进制帧") {
                current.client?.takeIf { it.isOpen }?.send(message)
            }
        }

        override fun onError(conn: WebSocket?, ex: Exception) {
            if (conn == null) {
                // 服务端级别的错误：这个版本的库没有单独的启动失败回调，
                // 绑定端口之类的致命错误都从这里出来。出过这种错的监听实例
                // 已经不能用了，记下来，下一次监听时先把它收掉。
                // 这里不去拿 serverLock：停止监听的那边正拿着锁等这个线程退出。
                Log.e(TAG, "监听 ${current.wsPort} 出错", ex)
                current.listenBroken = true
                execute(current, current.core.onListenError("端口 ${current.wsPort} 监听出错：${ex.message}"))
                scheduleListenRetry(current)
                return
            }
            Log.w(TAG, "SnowLuma 连接异常", ex)
        }
    }
}
