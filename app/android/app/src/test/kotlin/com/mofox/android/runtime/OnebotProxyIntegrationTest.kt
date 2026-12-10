package com.mofox.android.runtime

import org.java_websocket.WebSocket
import org.java_websocket.handshake.ClientHandshake
import org.java_websocket.server.WebSocketServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URL
import java.nio.ByteBuffer
import java.nio.file.Files
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * 用真实的 WebSocket 连接把聊天桥整个走一遍：一头是假的 Bot 适配器，一头是
 * 假的 SnowLuma。
 *
 * 假 SnowLuma 是手写的最小客户端，不和被测代码用同一个库，所以能检验代理是不是
 * 真的按协议标准在说话。它不协商压缩扩展；和真实 SnowLuma、真实 Bot 适配器
 * （两个都会协商压缩）之间的互通，另外用真实的库验证过一次，那个验证依赖
 * 开发机上的 Python 和 Node，没有留在这套测试里。
 */
class OnebotProxyIntegrationTest {
    private val owner = 10001L
    private val bot = 20002L

    @After
    fun tearDown() {
        OnebotProxy.onBotExited()
    }

    @Test
    fun `聊天桥坐在 SnowLuma 和 Bot 之间转发，并随 Bot 的起停开关监听`() {
        val wsPort = freePort()
        val upstreamPort = freePort()

        // Bot 还没起来：不监听，SnowLuma 连不上，和没有代理时一样。
        OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort))
        assertTrue("开关开着", statusBool("enabled"))
        assertFalse("Bot 没起来时不算连上", statusBool("upstreamConnected"))
        assertFalse("Bot 没起来时不该监听", statusBool("listening"))
        assertFalse("Bot 没起来时 SnowLuma 应当连不上", canConnect(wsPort))

        // Bot 起来：先连上 Bot，然后才开始监听。
        var botAdapter = FakeBotAdapter(upstreamPort)
        botAdapter.startAndWait()
        assertTrue("连上 Bot 之后应当监听", await { statusBool("listening") })
        assertTrue(canConnect(wsPort))

        // SnowLuma 连上，两个方向的帧原样透传。
        val snowluma = FakeSnowLuma(wsPort)
        assertTrue("SnowLuma 应当能连上代理", snowluma.connect())
        assertTrue(await { statusBool("protocolConnected") })
        // 真实的 SnowLuma 每 30 秒 ping 一次，约 90 秒收不到回应就重连。
        assertTrue("代理必须回应 SnowLuma 的 ping", snowluma.pingAndAwaitPong(2000))
        val lifecycle = lifecycle()
        snowluma.sendText(lifecycle)
        assertEquals(lifecycle, botAdapter.received())

        // 主人在 QQ 里发的私聊：照常转给 Bot，同时进聊天记录。
        val ownerMessage = ownerMessage("在吗")
        snowluma.sendText(ownerMessage)
        assertEquals(ownerMessage, botAdapter.received())
        assertTrue("主人的消息应当进聊天记录", await { recentContains("owner", "qq", "在吗") })

        // 窗口发消息：注入给 Bot，不经过 SnowLuma。
        val sendResult = OnebotProxy.send("你好")
        assertEquals(true, sendResult["ok"])
        val injected = JSONObject(
            botAdapter.received() ?: error("Bot 没有收到窗口发的消息"),
        )
        assertEquals("message", injected.getString("post_type"))
        assertEquals("private", injected.getString("message_type"))
        assertEquals(owner, injected.getLong("user_id"))
        val injectedText = injected
            .getJSONArray("message")
            .getJSONObject(0)
            .getJSONObject("data")
            .getString("text")
        assertEquals("你好", injectedText)
        assertTrue("窗口发的消息应当进聊天记录", await { recentContains("owner", "app", "你好") })
        assertNull("注入的消息不经过 SnowLuma", snowluma.receive(400))

        // Bot 的回复：原样转给 SnowLuma，同时进聊天记录。
        val reply = """{"action":"send_private_msg","params":{"user_id":$owner,"message":[{"type":"text","data":{"text":"在的"}}]},"echo":"e1"}"""
        botAdapter.send(reply)
        assertEquals(reply, snowluma.receive(RECEIVE_TIMEOUT_MS))
        assertTrue("Bot 的回复应当进聊天记录", await { recentContains("bot", "bot", "在的") })

        // 一条很长的回复（超过 125 字节，长度要占 2 个字节）也要原样到达。
        val longReply = """{"action":"send_private_msg","params":{"user_id":$owner,"message":[{"type":"text","data":{"text":"${"长".repeat(4000)}"}}]},"echo":"e2"}"""
        botAdapter.send(longReply)
        assertEquals(longReply, snowluma.receive(RECEIVE_TIMEOUT_MS))

        // SnowLuma 断开：Bot 的请求被替它回失败，不会等到超时。
        snowluma.close()
        assertTrue(await { !statusBool("protocolConnected") })
        val query = """{"action":"get_stranger_info","params":{"user_id":$owner},"echo":"q1"}"""
        botAdapter.send(query)
        val failure = JSONObject(
            botAdapter.received() ?: error("Bot 没有收到替 SnowLuma 回的失败响应"),
        )
        assertEquals("failed", failure.getString("status"))
        assertEquals("q1", failure.getString("echo"))

        // 发给主人的私聊不算失败：它已经出现在聊天窗口里了。回失败的话，Bot
        // 不会把这条回复写进自己的聊天历史。
        botAdapter.send(reply)
        val delivered = JSONObject(
            botAdapter.received() ?: error("Bot 没有收到对私聊的回应"),
        )
        assertEquals("ok", delivered.getString("status"))
        assertTrue(delivered.getJSONObject("data").getInt("message_id") < 0)

        // SnowLuma 重新连上；这次让它在连着的时候 Bot 停掉。
        val snowlumaAgain = FakeSnowLuma(wsPort)
        assertTrue(snowlumaAgain.connect())
        assertTrue(await { statusBool("protocolConnected") })
        botAdapter.stop(1000)
        assertTrue(
            "Bot 停了应当停止监听",
            await { !statusBool("upstreamConnected") && !statusBool("listening") },
        )
        // 放端口是异步的：监听线程要自己退出去才真正关掉。给足时间，但必须放掉。
        assertTrue("Bot 停了应当放掉端口", await { !canConnect(wsPort) })
        // Bot 停了之后 SnowLuma 的连接也跟着没了。
        assertFalse(statusBool("protocolConnected"))
        snowlumaAgain.close()

        // Bot 重启：同一个端口要能重新监听，SnowLuma 要能重新连上。
        // 代理刚才主动断开过连接。端口复用在 Android 上是否真的必要，这台
        // 开发机上试不出来（见 OnebotProxy.startServer 的注释），只能真机验证。
        botAdapter = FakeBotAdapter(upstreamPort)
        botAdapter.startAndWait()
        assertTrue("Bot 重启后应当重新监听同一个端口", await { statusBool("listening") })
        val snowlumaAfterRestart = FakeSnowLuma(wsPort)
        assertTrue("Bot 重启后 SnowLuma 应当能重新连上", snowlumaAfterRestart.connect())
        snowlumaAfterRestart.sendText(ownerMessage("又来了"))
        assertEquals(ownerMessage("又来了"), botAdapter.received())

        // 收尾：Bot 退出后代理清空，端口放掉。
        botAdapter.stop(1000)
        OnebotProxy.onBotStopping()
        OnebotProxy.onBotExited()
        assertFalse("Bot 退出后代理应当清空", statusBool("enabled"))
        assertTrue("Bot 退出后应当放掉端口", await { !canConnect(wsPort) })
        assertTrue(OnebotProxy.recent(100).isEmpty())

        snowlumaAfterRestart.close()
    }

    @Test
    fun `开关关闭时让出端口，Bot 可以直接绑上去`() {
        val wsPort = freePort()
        val upstreamPort = freePort()

        OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort))
        val botAdapter = FakeBotAdapter(upstreamPort)
        botAdapter.startAndWait()
        assertTrue(await { statusBool("listening") })
        val snowluma = FakeSnowLuma(wsPort)
        assertTrue(snowluma.connect())
        assertTrue(await { statusBool("protocolConnected") })

        OnebotProxy.prepareForBot(disabledArgs(wsPort))
        assertFalse(statusBool("enabled"))
        // 关掉开关再启动 Bot：调用返回之后端口要很快放掉，Bot 才绑得上。
        // （放端口是异步的：监听线程要自己退出去才真正关掉。）
        assertTrue("关闭开关后应当放掉端口", await(5_000) { !canConnect(wsPort) })
        snowluma.close()

        // 直连模式：Bot 适配器自己监听 WS 端口，SnowLuma 重新连上。
        val directBot = FakeBotAdapter(wsPort)
        directBot.startAndWait()
        assertTrue(canConnect(wsPort))
        val directSnowluma = FakeSnowLuma(wsPort)
        assertTrue(directSnowluma.connect())
        directSnowluma.sendText(lifecycle())
        assertEquals(lifecycle(), directBot.received())

        // 没有代理，窗口不能用。
        assertEquals(false, OnebotProxy.send("你好")["ok"])

        directBot.stop(1000)
        directSnowluma.close()
    }

    @Test
    fun `只接受根路径，和 Bot 适配器的行为一致`() {
        val wsPort = freePort()
        val upstreamPort = freePort()
        OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort))
        val botAdapter = FakeBotAdapter(upstreamPort)
        botAdapter.startAndWait()
        assertTrue(await { statusBool("listening") })

        val stray = FakeSnowLuma(wsPort, path = "/elsewhere")
        assertTrue("连接本身能建立，随后被代理关掉", stray.connect())
        // 代理会把这个连接关掉，所以这一帧可能发不出去，发不出去也是对的。
        runCatching { stray.sendText(ownerMessage("不该被转发")) }
        assertNull("别的路径发来的帧不该到 Bot", botAdapter.received(1500))
        assertFalse("别的路径的连接不算 SnowLuma", statusBool("protocolConnected"))

        botAdapter.stop(1000)
    }

    @Test
    fun `端口被占时如实报告，空出来后自动恢复监听`() {
        val wsPort = freePort()
        val upstreamPort = freePort()

        // 别的程序占着 SnowLuma 要连的端口。
        val occupant = ServerSocket()
        occupant.reuseAddress = false
        occupant.bind(InetSocketAddress("127.0.0.1", wsPort))
        try {
            OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort))
            val botAdapter = FakeBotAdapter(upstreamPort)
            botAdapter.startAndWait()
            assertTrue("Bot 连上了", await { statusBool("upstreamConnected") })
            assertTrue("应当报告端口被占", await { OnebotProxy.status()["listenError"] != null })
            assertFalse("没监听起来就说没在监听", statusBool("listening"))
            // 窗口本身不受影响：没有 SnowLuma 时发给主人的私聊照样算送达。
            assertEquals(true, OnebotProxy.send("你好")["ok"])

            // 端口空出来之后，不用重启 Bot 就该恢复。
            occupant.close()
            assertTrue("端口空出来后应当自动开始监听", await(timeoutMs = 20_000) { statusBool("listening") })
            assertNull("监听成功后清掉原因", OnebotProxy.status()["listenError"])

            val snowluma = FakeSnowLuma(wsPort)
            assertTrue(snowluma.connect())
            assertTrue(await { statusBool("protocolConnected") })
            snowluma.close()
            botAdapter.stop(1000)
        } finally {
            runCatching { occupant.close() }
        }
    }

    @Test
    fun `窗口发的图片 Bot 用取图地址拿得到，Bot 发的图片落在图片目录里`() {
        val wsPort = freePort()
        val upstreamPort = freePort()
        val imageDir = Files.createTempDirectory("mofox-chat-images").toFile()
        try {
            OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort) + ("chatImageDir" to imageDir.absolutePath))
            val botAdapter = FakeBotAdapter(upstreamPort)
            botAdapter.startAndWait()
            assertTrue(await { statusBool("upstreamConnected") })

            // 用户选好一张图：它已经在聊天图片目录里了（选图那一步由平台插件做）。
            val png = ByteArray(64 * 1024).also { bytes ->
                byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a).copyInto(bytes)
            }
            val name = writeChatImage(imageDir, png)!!

            val result = OnebotProxy.send("看看这个", listOf(name))

            assertEquals(true, result["ok"])
            val sent = result["message"] as Map<*, *>
            assertEquals("看看这个[图片]", sent["text"])
            assertEquals(name, (sent["images"] as List<*>).let { (it[0] as Map<*, *>)["name"] })

            // Bot 那头：注入的事件里图片段带取图地址，sub_type 是 0。
            val injected = JSONObject(botAdapter.received() ?: error("Bot 没有收到窗口发的消息"))
            val segments = injected.getJSONArray("message")
            assertEquals("text", segments.getJSONObject(0).getString("type"))
            val image = segments.getJSONObject(1)
            assertEquals("image", image.getString("type"))
            assertEquals(0, image.getJSONObject("data").getInt("sub_type"))
            assertEquals("看看这个[图片]", injected.getString("raw_message"))
            // 照 Bot 适配器的做法：拿这个地址用 HTTP 取回来。
            val url = URL(image.getJSONObject("data").getString("url"))
            val connection = url.openConnection()
            val fetched = connection.getInputStream().use { it.readBytes() }
            assertArrayEquals(png, fetched)
            assertEquals("image/png", connection.contentType)

            // Bot 回了一张图（base64 嵌在请求里）：转给 SnowLuma 的一个字节不变，
            // 图片落在目录里，窗口里的消息带着文件名。
            val snowluma = FakeSnowLuma(wsPort)
            assertTrue(snowluma.connect())
            assertTrue(await { statusBool("protocolConnected") })
            val jpeg = byteArrayOf(0xff.toByte(), 0xd8.toByte(), 0xff.toByte(), 0xe0.toByte()) + ByteArray(300 * 1024)
            val reply = """{"action":"send_private_msg","params":{"user_id":$owner,"message":[{"type":"image","data":{"file":"base64://${Base64.getEncoder().encodeToString(jpeg)}","subtype":0}},{"type":"text","data":{"text":"看这张"}}]},"echo":"img-1"}"""
            botAdapter.send(reply)
            assertEquals(reply, snowluma.receive(RECEIVE_TIMEOUT_MS))
            assertTrue(await { recentContains("bot", "bot", "[图片]看这张") })
            val mirrored = OnebotProxy.recent(100).last { it["role"] == "bot" }
            val mirroredImage = (mirrored["images"] as List<*>).let { it[0] as Map<*, *> }
            assertNull("本机的图片没有远程地址", mirroredImage["url"])
            assertEquals("jpg", (mirroredImage["name"] as String).substringAfter('.'))
            assertArrayEquals(jpeg, File(imageDir, mirroredImage["name"] as String).readBytes())
            // 没给界面图片数据本身。
            assertEquals(listOf("name", "url"), mirroredImage.keys.toList())

            // Bot 停掉之后，取图服务跟着停。
            snowluma.close()
            botAdapter.stop(1000)
            OnebotProxy.onBotStopping()
            OnebotProxy.onBotExited()
            assertTrue("Bot 停了应当关掉取图服务", await { !canConnect(url.port) })
        } finally {
            imageDir.deleteRecursively()
        }
    }

    @Test
    fun `没配图片目录时文字照常，发图会被拒绝`() {
        val wsPort = freePort()
        val upstreamPort = freePort()
        OnebotProxy.prepareForBot(enabledArgs(wsPort, upstreamPort))
        val botAdapter = FakeBotAdapter(upstreamPort)
        botAdapter.startAndWait()
        assertTrue(await { statusBool("upstreamConnected") })

        assertEquals(true, OnebotProxy.send("你好")["ok"])
        assertEquals("你好", JSONObject(botAdapter.received() ?: error("Bot 没有收到文字消息")).getString("raw_message"))
        val rejected = OnebotProxy.send("看看这个", listOf("a.png"))
        assertEquals(false, rejected["ok"])
        assertEquals(true, rejected["error"] != null)
        assertNull("被拒绝的消息不该到 Bot", botAdapter.received(500))

        botAdapter.stop(1000)
    }

    // ── 工具 ──

    private fun enabledArgs(wsPort: Int, upstreamPort: Int) = mapOf(
        "wsPort" to wsPort.toString(),
        "onebotPort" to upstreamPort.toString(),
        "chatBridge" to "1",
        "ownerQq" to owner.toString(),
        "botQq" to bot.toString(),
    )

    private fun disabledArgs(wsPort: Int) = mapOf(
        "wsPort" to wsPort.toString(),
        "chatBridge" to "0",
    )

    private fun lifecycle() =
        """{"post_type":"meta_event","meta_event_type":"lifecycle","sub_type":"connect","self_id":$bot}"""

    private fun ownerMessage(text: String) = JSONObject()
        .put("post_type", "message")
        .put("message_type", "private")
        .put("user_id", owner)
        .put("message_id", 7)
        .put("time", 1700000000L)
        .put(
            "message",
            JSONArray().put(
                JSONObject().put("type", "text").put("data", JSONObject().put("text", text)),
            ),
        )
        .toString()

    private fun statusBool(key: String) = OnebotProxy.status()[key] == true

    private fun recentContains(role: String, origin: String, text: String) =
        OnebotProxy.recent(100).any {
            it["role"] == role && it["origin"] == origin && it["text"] == text
        }

    private fun freePort(): Int = ServerSocket(0).use { it.localPort }

    private fun canConnect(port: Int): Boolean = try {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 800) }
        true
    } catch (_: IOException) {
        false
    }

    private fun await(timeoutMs: Long = 10_000, condition: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (condition()) return true
            Thread.sleep(20)
        }
        return condition()
    }

    /** 假的 Bot 适配器：记下收到的每一帧，可以往回发。 */
    private class FakeBotAdapter(port: Int) : WebSocketServer(InetSocketAddress("127.0.0.1", port)) {
        private val received = LinkedBlockingQueue<String>()

        @Volatile
        var started = false

        init {
            // 和被测代码一样开着端口复用：重启时才绑得上刚放掉的同一个端口。
            isReuseAddr = true
        }

        fun startAndWait() {
            start()
            val deadline = System.currentTimeMillis() + 5_000
            while (!started && System.currentTimeMillis() < deadline) {
                Thread.sleep(20)
            }
            assertTrue("假的 Bot 适配器没能在 $port 端口启动", started)
        }

        fun received(timeoutMs: Long = 5_000): String? =
            received.poll(timeoutMs, TimeUnit.MILLISECONDS)

        fun send(frame: String) {
            connections.firstOrNull()?.send(frame)
        }

        override fun onOpen(conn: WebSocket, handshake: ClientHandshake) = Unit

        override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) = Unit

        override fun onMessage(conn: WebSocket, message: String) {
            received.put(message)
        }

        override fun onMessage(conn: WebSocket, message: ByteBuffer) = Unit

        override fun onError(conn: WebSocket?, ex: Exception) = Unit

        override fun onStart() {
            started = true
        }
    }

    private data class Frame(val fin: Boolean, val opcode: Int, val payload: ByteArray)

    /**
     * 假的 SnowLuma：手写的最小 WebSocket 客户端，只处理 RFC 6455 的文本帧。
     *
     * 直接按协议握手、加掩码、拆帧，不依赖任何 WebSocket 库。
     */
    private class FakeSnowLuma(
        private val port: Int,
        private val path: String = "/",
        private val selfId: Long = 20002L,
    ) {
        private val random = SecureRandom()
        private var socket: Socket? = null
        private lateinit var input: InputStream
        private lateinit var output: OutputStream

        /** 发起握手。连接不上、或者对方没有答应升级，都返回 false。 */
        fun connect(): Boolean = try {
            val opened = Socket()
            opened.connect(InetSocketAddress("127.0.0.1", port), CONNECT_TIMEOUT_MS)
            opened.soTimeout = CONNECT_TIMEOUT_MS
            input = BufferedInputStream(opened.getInputStream())
            output = opened.getOutputStream()
            socket = opened
            val key = ByteArray(16).also(random::nextBytes)
            // 和真实的 SnowLuma 一样：不协商压缩扩展，带 OneBot 客户端的三个头。
            val request = "GET $path HTTP/1.1\r\n" +
                "Host: 127.0.0.1:$port\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Key: ${Base64.getEncoder().encodeToString(key)}\r\n" +
                "Sec-WebSocket-Version: 13\r\n" +
                "User-Agent: OneBot/11\r\n" +
                "X-Self-ID: $selfId\r\n" +
                "X-Client-Role: Universal\r\n" +
                "\r\n"
            output.write(request.toByteArray(Charsets.US_ASCII))
            output.flush()
            readHeader().startsWith("HTTP/1.1 101")
        } catch (_: IOException) {
            false
        }

        fun sendText(text: String) {
            sendFrame(OP_TEXT, text.toByteArray(Charsets.UTF_8))
        }

        /** 发一个 ping，等代理回 pong。真实的 SnowLuma 靠这个判断连接没死。 */
        fun pingAndAwaitPong(timeoutMs: Long): Boolean {
            val probe = "keepalive".toByteArray(Charsets.US_ASCII)
            socket?.soTimeout = timeoutMs.toInt()
            return try {
                sendFrame(OP_PING, probe)
                while (true) {
                    val (_, opcode, payload) = readFrame() ?: return false
                    when (opcode) {
                        OP_PONG -> return probe.contentEquals(payload)
                        // 顺路到的文本帧只能丢掉：这里只是在等 pong。
                        OP_TEXT, OP_CONTINUATION -> Unit
                        OP_PING -> sendFrame(OP_PONG, payload)
                        OP_CLOSE -> return false
                    }
                }
                @Suppress("UNREACHABLE_CODE")
                false
            } catch (_: SocketTimeoutException) {
                false
            } catch (_: IOException) {
                false
            }
        }

        /** 等着收下一条完整消息。超时或者连接被对方关掉时返回 null。 */
        fun receive(timeoutMs: Long): String? {
            socket?.soTimeout = timeoutMs.toInt()
            val message = ByteArrayOutputStream()
            return try {
                while (true) {
                    val (fin, opcode, payload) = readFrame() ?: return null
                    when (opcode) {
                        OP_TEXT, OP_CONTINUATION -> {
                            message.write(payload)
                            if (fin) return String(message.toByteArray(), Charsets.UTF_8)
                        }
                        // 对方探活就回它一句，不然会被当成断线。
                        OP_PING -> sendFrame(OP_PONG, payload)
                        OP_CLOSE -> {
                            sendFrame(OP_CLOSE, payload)
                            return null
                        }
                    }
                }
                @Suppress("UNREACHABLE_CODE")
                null
            } catch (_: SocketTimeoutException) {
                null
            } catch (_: IOException) {
                null
            }
        }

        fun close() {
            try {
                socket?.close()
            } catch (_: IOException) {
                // 已经关了。
            }
        }

        private fun readHeader(): String {
            val header = StringBuilder()
            var tail = 0
            while (tail != 0x0D0A0D0A) {
                val byte = input.read()
                if (byte < 0) break
                header.append(byte.toChar())
                tail = (tail shl 8) or byte
            }
            return header.toString()
        }

        /** 客户端发出去的帧一律加掩码。 */
        private fun sendFrame(opcode: Int, payload: ByteArray) {
            val mask = ByteArray(4).also(random::nextBytes)
            val frame = ByteArrayOutputStream()
            frame.write(0x80 or opcode)
            when {
                payload.size < 126 -> frame.write(0x80 or payload.size)
                payload.size < 65536 -> {
                    frame.write(0x80 or 126)
                    frame.write(payload.size ushr 8)
                    frame.write(payload.size and 0xFF)
                }
                else -> {
                    frame.write(0x80 or 127)
                    for (shift in 56 downTo 0 step 8) {
                        frame.write((payload.size.toLong() ushr shift).toInt())
                    }
                }
            }
            frame.write(mask, 0, mask.size)
            for (index in payload.indices) {
                frame.write(payload[index].toInt() xor mask[index % 4].toInt())
            }
            output.write(frame.toByteArray())
            output.flush()
        }

        private fun readFrame(): Frame? {
            val first = input.read()
            val second = input.read()
            if (first < 0 || second < 0) return null
            var length = (second and 0x7F).toLong()
            if (length == 126L) {
                val high = input.read()
                val low = input.read()
                if (high < 0 || low < 0) return null
                length = ((high shl 8) or low).toLong()
            } else if (length == 127L) {
                length = 0
                for (shift in 56 downTo 0 step 8) {
                    val byte = input.read()
                    if (byte < 0) return null
                    length = length or (byte.toLong() shl shift)
                }
            }
            val mask = if (second and 0x80 != 0) ByteArray(4) else null
            if (mask != null && !readFully(mask)) return null
            val payload = ByteArray(length.toInt())
            if (!readFully(payload)) return null
            if (mask != null) {
                for (index in payload.indices) {
                    payload[index] = (payload[index].toInt() xor mask[index % 4].toInt()).toByte()
                }
            }
            return Frame(first and 0x80 != 0, first and 0x0F, payload)
        }

        private fun readFully(target: ByteArray): Boolean {
            var offset = 0
            while (offset < target.size) {
                val count = input.read(target, offset, target.size - offset)
                if (count < 0) return false
                offset += count
            }
            return true
        }
    }

    private companion object {
        const val CONNECT_TIMEOUT_MS = 5_000
        const val RECEIVE_TIMEOUT_MS = 5_000L
        const val OP_CONTINUATION = 0x0
        const val OP_TEXT = 0x1
        const val OP_CLOSE = 0x8
        const val OP_PING = 0x9
        const val OP_PONG = 0xA
    }
}
