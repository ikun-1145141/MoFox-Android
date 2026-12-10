package com.mofox.android.runtime

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.Base64

class OnebotProxyCoreTest {
    private val owner = "10001"
    private val bot = "20002"

    private fun connectedCore(): OnebotProxyCore = OnebotProxyCore(owner, bot).apply {
        onUpstreamConnected()
    }

    private fun connectedWithSnowLuma(): OnebotProxyCore = connectedCore().apply {
        onDownstreamOpened()
    }

    /** SnowLuma 推给 Bot 的私聊事件。 */
    private fun privateMessage(user: String, text: String, messageId: Int = 1): String = JSONObject()
        .put("post_type", "message")
        .put("message_type", "private")
        .put("user_id", user.toLong())
        .put("message_id", messageId)
        .put("time", 1700000000L)
        .put("message", JSONArray().put(textSegment(text)))
        .put("sender", JSONObject().put("user_id", user.toLong()).put("nickname", "某人"))
        .toString()

    /** Bot 发给 SnowLuma 的私聊请求。 */
    private fun sendPrivate(user: String, segments: JSONArray, echo: String = "e1"): String = JSONObject()
        .put("action", "send_private_msg")
        .put("params", JSONObject().put("user_id", user.toLong()).put("message", segments))
        .put("echo", echo)
        .toString()

    private fun textSegment(text: String): JSONObject =
        JSONObject().put("type", "text").put("data", JSONObject().put("text", text))

    /** 带一大串 base64 的图片段，用来把帧撑过解析上限。 */
    private fun imageSegment(base64: String): JSONObject =
        JSONObject().put("type", "image").put("data", JSONObject().put("file", "base64://$base64"))

    private fun replySegment(id: Any): JSONObject =
        JSONObject().put("type", "reply").put("data", JSONObject().put("id", id))

    private fun heartbeat(online: Boolean): String = JSONObject()
        .put("post_type", "meta_event")
        .put("meta_event_type", "heartbeat")
        .put("status", JSONObject().put("online", online).put("good", true))
        .toString()

    private fun query(echo: Any): String = JSONObject()
        .put("action", "get_stranger_info")
        .put("params", JSONObject().put("user_id", 1L))
        .put("echo", echo)
        .toString()

    private fun injectedIdOf(actions: ProxyActions): Int =
        JSONObject(actions.upstreamFrame!!).getInt("message_id")

    // ── 监听开关规则 ──

    @Test
    fun `只有在连上 Bot 之后才开始监听`() {
        val core = OnebotProxyCore(owner, bot)
        assertFalse(core.status().listening)
        assertFalse(core.status().upstreamConnected)

        val actions = core.onUpstreamConnected()

        assertEquals(java.lang.Boolean.TRUE, actions.listen)
        // 真正监听起来是接线层的事，在那之前不算"正在监听"。
        assertFalse(core.status().listening)
        assertTrue(core.status().upstreamConnected)
        assertFalse(actions.status!!.listening)

        assertTrue(core.onListeningStarted().status!!.listening)
        assertTrue(core.status().listening)
    }

    @Test
    fun `Bot 断开时停止监听并断开 SnowLuma`() {
        val core = connectedWithSnowLuma()

        val actions = core.onUpstreamDisconnected()

        assertEquals(java.lang.Boolean.FALSE, actions.listen)
        assertTrue(actions.disconnectDownstream)
        val status = core.status()
        assertFalse(status.listening)
        assertFalse(status.upstreamConnected)
        assertFalse(status.protocolConnected)
    }

    @Test
    fun `监听失败时如实反映，监听成功后清除原因`() {
        val core = connectedCore()
        core.onListeningStarted()

        core.onListenError("端口 8096 被占用")
        assertEquals("端口 8096 被占用", core.status().listenError)
        // 没监听起来就别说自己在监听；Bot 那头仍然是连着的。
        assertFalse(core.status().listening)
        assertTrue(core.status().upstreamConnected)

        core.onListeningStarted()
        assertNull(core.status().listenError)
        assertTrue(core.status().listening)
    }

    @Test
    fun `SnowLuma 的连接状态进状态表`() {
        val core = connectedCore()
        assertFalse(core.status().protocolConnected)

        assertTrue(core.onDownstreamOpened().status!!.protocolConnected)
        assertTrue(core.status().protocolConnected)

        assertFalse(core.onDownstreamClosed().status!!.protocolConnected)
    }

    // ── 镜像：SnowLuma → Bot ──

    @Test
    fun `主人在 QQ 里发的私聊被镜像`() {
        val core = connectedCore()

        val frame = privateMessage(owner, "在吗", messageId = 7)
        val actions = core.onDownstreamFrame(frame)

        assertEquals(frame, actions.upstreamFrame)
        val message = actions.message!!
        assertEquals("owner", message.role)
        assertEquals("qq", message.origin)
        assertEquals("在吗", message.text)
        assertEquals(1700000000_000L, message.time)
    }

    @Test
    fun `别人的私聊不进窗口但照常转发`() {
        val core = connectedCore()

        val frame = privateMessage("99999", "你好")
        val actions = core.onDownstreamFrame(frame)

        assertEquals(frame, actions.upstreamFrame)
        assertNull(actions.message)
    }

    @Test
    fun `主人的群聊消息不进窗口`() {
        val core = connectedCore()

        val frame = JSONObject(privateMessage(owner, "群里的"))
            .put("message_type", "group")
            .put("group_id", 1L)
            .toString()
        val actions = core.onDownstreamFrame(frame)

        assertEquals(frame, actions.upstreamFrame)
        assertNull(actions.message)
    }

    @Test
    fun `解析不了的帧照常转发`() {
        val core = connectedCore()

        val actions = core.onDownstreamFrame("这不是 JSON")

        assertEquals("这不是 JSON", actions.upstreamFrame)
        assertNull(actions.message)
    }

    @Test
    fun `超长帧不解析只转发`() {
        val core = connectedCore()

        val frame = privateMessage(owner, "长".repeat(300 * 1024))
        val actions = core.onDownstreamFrame(frame)

        assertEquals(frame, actions.upstreamFrame)
        assertNull(actions.message)
    }

    @Test
    fun `心跳里的 online 进状态表`() {
        val core = connectedCore()
        assertNull(core.status().qqOnline)

        assertEquals(java.lang.Boolean.TRUE, core.onDownstreamFrame(heartbeat(true)).status?.qqOnline)
        assertEquals(java.lang.Boolean.TRUE, core.status().qqOnline)
        // 没变化就不重复推。
        assertNull(core.onDownstreamFrame(heartbeat(true)).status)
        assertEquals(java.lang.Boolean.FALSE, core.onDownstreamFrame(heartbeat(false)).status?.qqOnline)
    }

    @Test
    fun `SnowLuma 重连后 QQ 在线状态回到未知`() {
        val core = connectedWithSnowLuma()
        core.onDownstreamFrame(heartbeat(true))
        assertEquals(java.lang.Boolean.TRUE, core.status().qqOnline)

        core.onDownstreamClosed()
        core.onDownstreamOpened()

        assertNull(core.status().qqOnline)
    }

    // ── 镜像与转发：Bot → SnowLuma ──

    @Test
    fun `Bot 发给主人的私聊被镜像并转发`() {
        val core = connectedWithSnowLuma()

        val frame = sendPrivate(owner, JSONArray().put(textSegment("在的")))
        val actions = core.onUpstreamFrame(frame)

        assertEquals(frame, actions.downstreamFrame)
        assertNull(actions.upstreamFrame)
        assertEquals("bot", actions.message?.role)
        assertEquals("在的", actions.message?.text)
    }

    @Test
    fun `Bot 发给别人的私聊只转发`() {
        val core = connectedWithSnowLuma()

        val frame = sendPrivate("99999", JSONArray().put(textSegment("在的")))
        val actions = core.onUpstreamFrame(frame)

        assertEquals(frame, actions.downstreamFrame)
        assertNull(actions.message)
    }

    @Test
    fun `SnowLuma 没连着时，发给主人的私聊回成功`() {
        val core = connectedCore()

        val actions = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "abc"))

        assertNull(actions.downstreamFrame)
        val response = JSONObject(actions.upstreamFrame!!)
        assertEquals("ok", response.getString("status"))
        assertEquals(0, response.getInt("retcode"))
        assertEquals("abc", response.getString("echo"))
        // 回失败的话，Bot 不会把这条回复写进自己的聊天历史，多轮对话就接不上。
        assertTrue("QQ 上没有这条消息，ID 用负数", response.getJSONObject("data").getInt("message_id") < 0)
        // 没有 QQ，窗口里照样看得到这条回复。
        assertEquals("在的", actions.message?.text)
    }

    @Test
    fun `回成功时给的消息 ID，之后被 Bot 引用会在转发前去掉`() {
        val core = connectedCore()
        val delivered = JSONObject(
            core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")))).upstreamFrame!!,
        ).getJSONObject("data").getInt("message_id")

        // SnowLuma 这时连上了，Bot 引用刚才那条回复。
        core.onDownstreamOpened()
        val frame = sendPrivate(owner, JSONArray().put(replySegment(delivered)).put(textSegment("补充一句")), echo = "e2")

        assertEquals(1, JSONObject(core.onUpstreamFrame(frame).downstreamFrame!!)
            .getJSONObject("params").getJSONArray("message").length())
    }

    @Test
    fun `SnowLuma 没连着时，其余请求照实回失败`() {
        val core = connectedCore()

        val toStranger = core.onUpstreamFrame(sendPrivate("99999", JSONArray().put(textSegment("在的")), echo = "s1"))
        assertEquals("failed", JSONObject(toStranger.upstreamFrame!!).getString("status"))
        assertNull(toStranger.message)

        val lookup = core.onUpstreamFrame(query(42))
        assertEquals("failed", JSONObject(lookup.upstreamFrame!!).getString("status"))
        assertNull(lookup.message)
    }

    @Test
    fun `没有 SnowLuma 时窗口发的消息不会被转发出去`() {
        val core = connectedCore()

        val actions = core.inject("你好")

        assertNull(actions.downstreamFrame)
    }

    @Test
    fun `没有 SnowLuma 时查询类请求也被回应`() {
        val core = connectedCore()

        val actions = core.onUpstreamFrame(query(42))

        assertNull(actions.downstreamFrame)
        assertEquals(42, JSONObject(actions.upstreamFrame!!).getInt("echo"))
        assertNull(actions.message)
    }

    @Test
    fun `SnowLuma 连着时查询类请求原样转发`() {
        val core = connectedWithSnowLuma()

        val frame = query("e7")
        val actions = core.onUpstreamFrame(frame)

        assertEquals(frame, actions.downstreamFrame)
        assertNull(actions.upstreamFrame)
    }

    @Test
    fun `SnowLuma 的响应在它断开后被丢弃`() {
        val core = connectedCore()

        val frame = JSONObject().put("status", "ok").put("retcode", 0).put("echo", "abc").toString()
        val actions = core.onUpstreamFrame(frame)

        assertNull(actions.downstreamFrame)
        assertNull(actions.upstreamFrame)
    }

    @Test
    fun `解析不了的请求照常转发`() {
        val core = connectedWithSnowLuma()

        val actions = core.onUpstreamFrame("这不是 JSON")

        assertEquals("这不是 JSON", actions.downstreamFrame)
    }

    @Test
    fun `超长请求原样转发，并镜像其中的文字`() {
        val core = connectedWithSnowLuma()
        val segments = JSONArray()
            .put(textSegment("看这张图😀"))
            .put(imageSegment("QUJD".repeat(70 * 1024)))
            .put(textSegment("长".repeat(300 * 1024)))
        val frame = sendPrivate(owner, segments, echo = "big1")
        assertTrue("测试用的帧要超过解析上限", frame.length > 256 * 1024)

        val actions = core.onUpstreamFrame(frame)

        // 一个字节都不改。
        assertEquals(frame, actions.downstreamFrame)
        assertNull(actions.upstreamFrame)
        val mirrored = actions.message!!
        assertEquals("bot", mirrored.role)
        assertTrue(mirrored.text.startsWith("看这张图😀[图片]"))
        assertTrue("太长的内容截断显示", mirrored.text.endsWith("…（内容过长，已截断）"))
        assertTrue(mirrored.text.length < 4100)
    }

    @Test
    fun `超长请求里的转义、艾特和占位都认得出`() {
        val core = connectedWithSnowLuma()
        val tricky = "引号\" 反斜杠\\ 换行\n 假装的 {\"type\":\"image\",\"data\":{\"text\":\"哈\"} 结束"
        val segments = JSONArray()
            .put(imageSegment("QUJD".repeat(70 * 1024)))
            .put(textSegment(tricky))
            .put(JSONObject().put("type", "at").put("data", JSONObject().put("qq", owner)))
            .put(JSONObject().put("type", "record").put("data", JSONObject()))
            .put(textSegment("全 \"all\" 结束"))
        val frame = sendPrivate(owner, segments, echo = "\"带引号的\\\"echo\"")

        val actions = core.onUpstreamFrame(frame)

        assertEquals("[图片]$tricky@$owner[语音]全 \"all\" 结束", actions.message?.text)
        assertEquals(frame, actions.downstreamFrame)
    }

    @Test
    fun `超长请求里的长文本带着大量转义也不会出错`() {
        val core = connectedWithSnowLuma()
        val noisy = "换\n行\"引号\\反斜杠\t😀"
        val segments = JSONArray()
            .put(textSegment(noisy.repeat(20_000)))
            .put(imageSegment("QUJD".repeat(70 * 1024)))
        val frame = sendPrivate(owner, segments, echo = "big3")

        val actions = core.onUpstreamFrame(frame)

        assertEquals(frame, actions.downstreamFrame)
        val mirrored = actions.message!!.text
        assertTrue(mirrored.startsWith(noisy.repeat(300)))
        // 长文本被截断，排在它后面的图片占位也一起截掉了。
        assertTrue(mirrored.endsWith("…（内容过长，已截断）"))
    }

    @Test
    fun `超长请求在 SnowLuma 没连着时也得到回应`() {
        val core = connectedCore()
        val frame = sendPrivate(owner, JSONArray().put(imageSegment("QUJD".repeat(70 * 1024))), echo = "big2")

        val actions = core.onUpstreamFrame(frame)

        assertNull(actions.downstreamFrame)
        val response = JSONObject(actions.upstreamFrame!!)
        assertEquals("ok", response.getString("status"))
        assertEquals("big2", response.getString("echo"))
        assertEquals("[图片]", actions.message?.text)
    }

    @Test
    fun `超长的非主人请求在 SnowLuma 没连着时回失败`() {
        val core = connectedCore()
        val frame = JSONObject()
            .put("action", "send_private_msg")
            .put("params", JSONObject().put("user_id", 99999L).put("message", JSONArray().put(imageSegment("QUJD".repeat(70 * 1024)))))
            .put("echo", 7)
            .toString()

        val actions = core.onUpstreamFrame(frame)

        assertNull(actions.downstreamFrame)
        val response = JSONObject(actions.upstreamFrame!!)
        assertEquals("failed", response.getString("status"))
        assertEquals(7, response.getInt("echo"))
        assertNull(actions.message)
    }

    @Test
    fun `太长的镜像内容被截断，不从中间切开 emoji`() {
        val core = connectedWithSnowLuma()
        val text = "字".repeat(3999) + "😀" + "尾".repeat(50)

        val mirrored = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment(text)))).message!!.text

        assertEquals("字".repeat(3999) + "…（内容过长，已截断）", mirrored)
    }

    // ── 引用段剥离 ──

    @Test
    fun `引用了窗口消息的回复段在转发前被去掉`() {
        val core = connectedWithSnowLuma()
        val injectedId = injectedIdOf(core.inject("帮我查一下"))

        val frame = sendPrivate(owner, JSONArray().put(replySegment(injectedId)).put(textSegment("查到了")))
        val actions = core.onUpstreamFrame(frame)

        val forwarded = JSONObject(actions.downstreamFrame!!)
        assertEquals("send_private_msg", forwarded.getString("action"))
        assertEquals("e1", forwarded.getString("echo"))
        val params = forwarded.getJSONObject("params")
        assertEquals(owner.toLong(), params.getLong("user_id"))
        val segments = params.getJSONArray("message")
        assertEquals(1, segments.length())
        assertEquals("text", segments.getJSONObject(0).getString("type"))
        // 引用段不算回复内容。
        assertEquals("查到了", actions.message?.text)
    }

    @Test
    fun `引用字符串形式的窗口消息 ID 同样被去掉`() {
        val core = connectedWithSnowLuma()
        val injectedId = injectedIdOf(core.inject("你好"))

        val frame = sendPrivate(owner, JSONArray().put(replySegment(injectedId.toString())).put(textSegment("嗯")))

        assertEquals(1, JSONObject(core.onUpstreamFrame(frame).downstreamFrame!!)
            .getJSONObject("params").getJSONArray("message").length())
    }

    @Test
    fun `引用 QQ 上的消息时原样转发`() {
        val core = connectedWithSnowLuma()
        core.inject("你好")

        val frame = sendPrivate(owner, JSONArray().put(replySegment(12345)).put(textSegment("嗯")))

        assertEquals(frame, core.onUpstreamFrame(frame).downstreamFrame)
    }

    @Test
    fun `没记录过的负数 ID 不被当成窗口消息`() {
        val core = connectedWithSnowLuma()

        val frame = sendPrivate(owner, JSONArray().put(replySegment(-1)).put(textSegment("嗯")))

        assertEquals(frame, core.onUpstreamFrame(frame).downstreamFrame)
    }

    // ── 注入 ──

    @Test
    fun `注入的事件是一条主人私聊`() {
        val core = connectedCore()

        val actions = core.inject("  今天天气如何  ")
        val event = JSONObject(actions.upstreamFrame!!)

        assertEquals("message", event.getString("post_type"))
        assertEquals("private", event.getString("message_type"))
        assertEquals("friend", event.getString("sub_type"))
        assertEquals(owner.toLong(), event.getLong("user_id"))
        assertEquals(bot.toLong(), event.getLong("self_id"))
        assertTrue("窗口消息用负数 ID", event.getInt("message_id") < 0)
        assertEquals("今天天气如何", event.getString("raw_message"))
        val segments = event.getJSONArray("message")
        assertEquals(1, segments.length())
        assertEquals("今天天气如何", segments.getJSONObject(0).getJSONObject("data").getString("text"))
        // 昵称留空，避免覆盖 QQ 里学到的主人资料。
        assertEquals("", event.getJSONObject("sender").getString("nickname"))

        assertEquals("owner", actions.message?.role)
        assertEquals("app", actions.message?.origin)
        assertEquals("今天天气如何", actions.message?.text)
    }

    @Test
    fun `每次注入的消息 ID 都不同`() {
        val core = connectedCore()

        assertNotEquals(injectedIdOf(core.inject("一")), injectedIdOf(core.inject("二")))
    }

    @Test
    fun `控制字符被换成空格`() {
        val actions = connectedCore().inject("a\u0001b\u001b[0mc\td\ne")

        val event = JSONObject(actions.upstreamFrame!!)
        val text = event.getJSONArray("message").getJSONObject(0).getJSONObject("data").getString("text")

        assertEquals("a b [0mc\td\ne", text)
    }

    @Test
    fun `注入的消息进入缓冲`() {
        val core = connectedCore()

        core.onDownstreamFrame(privateMessage(owner, "先来的"))
        core.inject("后来的")

        assertEquals(listOf("先来的", "后来的"), core.recent(10).map { it.text })
        assertEquals(listOf("qq", "app"), core.recent(10).map { it.origin })
    }

    @Test(expected = IllegalArgumentException::class)
    fun `空消息不能注入`() {
        connectedCore().inject("   ")
    }

    @Test(expected = IllegalArgumentException::class)
    fun `超长消息不能注入`() {
        connectedCore().inject("长".repeat(8001))
    }

    @Test(expected = IllegalStateException::class)
    fun `Bot 没连上时不能注入`() {
        OnebotProxyCore(owner, bot).inject("你好")
    }

    @Test(expected = IllegalStateException::class)
    fun `Bot 断开后不能注入`() {
        val core = connectedCore()
        core.onUpstreamDisconnected()
        core.inject("你好")
    }

    @Test(expected = IllegalStateException::class)
    fun `主人 QQ 号无效时不能注入`() {
        OnebotProxyCore("不是QQ号", bot).apply { onUpstreamConnected() }.inject("你好")
    }

    // ── 消息段转文本 ──

    @Test
    fun `非文本段显示为占位`() {
        val core = connectedWithSnowLuma()
        val segments = JSONArray()
            .put(textSegment("看这个"))
            .put(JSONObject().put("type", "image").put("data", JSONObject().put("file", "a.jpg")))
            .put(JSONObject().put("type", "face").put("data", JSONObject().put("id", "1")))
            .put(JSONObject().put("type", "at").put("data", JSONObject().put("qq", owner)))
            .put(JSONObject().put("type", "record").put("data", JSONObject()))
            .put(JSONObject().put("type", "video").put("data", JSONObject()))
            .put(JSONObject().put("type", "file").put("data", JSONObject()))
            .put(JSONObject().put("type", "mystery").put("data", JSONObject()))

        assertEquals("看这个[图片][表情]@10001[语音][视频][文件]", core.onUpstreamFrame(sendPrivate(owner, segments)).message?.text)
    }

    @Test
    fun `消息不是段数组时文本为空`() {
        val core = connectedWithSnowLuma()
        val frame = JSONObject()
            .put("action", "send_private_msg")
            .put("params", JSONObject().put("user_id", owner.toLong()).put("message", "纯字符串"))
            .put("echo", "e1")
            .toString()

        assertEquals("", core.onUpstreamFrame(frame).message?.text)
    }

    // ── 缓冲 ──

    @Test
    fun `recent 按时间升序且不超过上限`() {
        val core = connectedCore()
        repeat(305) { core.onDownstreamFrame(privateMessage(owner, "m$it", messageId = it)) }

        val all = core.recent(1000)
        assertEquals(300, all.size)
        assertEquals("m5", all.first().text)
        assertEquals("m304", all.last().text)
        assertEquals(2, core.recent(2).size)
        assertTrue(core.recent(0).isEmpty())
    }

    @Test
    fun `序号单调递增`() {
        val core = connectedCore()
        val first = core.onDownstreamFrame(privateMessage(owner, "一")).message!!.seq
        val second = core.inject("二").message!!.seq

        assertEquals(first + 1, second)
    }

    // ── 兜底 ──

    @Test
    fun `noClientResponse 只回应带 echo 的请求`() {
        val core = OnebotProxyCore(owner, bot)

        assertEquals("e9", JSONObject(core.noClientResponse(query("e9"))!!).getString("echo"))
        assertNull(core.noClientResponse("这不是 JSON"))
        assertNull(core.noClientResponse(JSONObject().put("status", "ok").put("echo", 1).toString()))
        assertNull(core.noClientResponse(JSONObject().put("action", "get_x").toString()))

        // 超长请求同样认得出。
        val big = sendPrivate(owner, JSONArray().put(imageSegment("QUJD".repeat(70 * 1024))), echo = "big")
        val response = JSONObject(core.noClientResponse(big)!!)
        assertEquals("big", response.getString("echo"))
        assertEquals("ok", response.getString("status"))
    }

    // ── 图片与引用：测试要用的东西 ──

    /** 测试用的图片仓库：存在内存里，取图地址照接线层的样子给。 */
    private class MemoryStore : ChatImageStore {
        val files = LinkedHashMap<String, ByteArray>()

        /** 图片服务没开时取不到地址。 */
        var running = true

        /** 磁盘满了之类，存不进去。 */
        var full = false
        private var next = 1

        override fun put(bytes: ByteArray): String? {
            if (full) return null
            val name = "${next++}.${sniffImageExtension(bytes)}"
            files[name] = bytes
            return name
        }

        override fun urlFor(name: String): String? =
            if (running && files.containsKey(name)) "http://127.0.0.1:4567/i/$name" else null
    }

    /** 一张 PNG：文件头加一段零。 */
    private fun pngBytes(size: Int = 64): ByteArray = ByteArray(size).also { bytes ->
        byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a).copyInto(bytes)
    }

    private fun base64(bytes: ByteArray): String = Base64.getEncoder().encodeToString(bytes)

    /** 连着 Bot 和 SnowLuma 的代理，图片落在 [MemoryStore] 里。 */
    private class ImageRig(val core: OnebotProxyCore, val store: MemoryStore)

    private fun imageRig(): ImageRig {
        val store = MemoryStore()
        val core = OnebotProxyCore(owner, bot, store).apply {
            onUpstreamConnected()
            onDownstreamOpened()
        }
        return ImageRig(core, store)
    }

    /** Bot 为引用来问一条消息的原文。 */
    private fun getMessage(id: Any, echo: Any = "g1"): String = JSONObject()
        .put("action", "get_msg")
        .put("params", JSONObject().put("message_id", id))
        .put("echo", echo)
        .toString()

    /** SnowLuma 对一次发送的回应。 */
    private fun sendResponse(echo: Any, messageId: Long?, status: String = "ok"): String = JSONObject()
        .put("status", status)
        .put("retcode", 0)
        .put("data", if (messageId == null) JSONObject.NULL else JSONObject().put("message_id", messageId))
        .put("echo", echo)
        .toString()

    private fun detailOf(core: OnebotProxyCore, id: Long): JSONObject =
        JSONObject(core.onUpstreamFrame(getMessage(id)).upstreamFrame!!).getJSONObject("data")

    /** 界面要引用一条消息时交给代理的摘要，照界面的做法从消息本身抄。 */
    private fun quoteOf(message: ChatMessage) = MessageSummary(
        id = message.messageId,
        local = message.messageIdIsLocal,
        role = message.role,
        text = message.text,
        hasImage = message.images.isNotEmpty(),
    )

    private fun segmentsOfText(data: JSONObject): List<String> {
        val segments = data.getJSONArray("message")
        return (0 until segments.length()).map { segments.getJSONObject(it).getJSONObject("data").getString("text") }
    }

    private fun assertRejected(block: () -> Any?) {
        try {
            block()
            fail("应该被拒绝")
        } catch (_: IllegalArgumentException) {
        }
    }

    private fun textOf(segments: JSONArray, index: Int): String =
        segments.getJSONObject(index).getJSONObject("data").getString("text")

    // ── 图片与引用：窗口 → Bot ──

    @Test
    fun `注入带图片的事件里，图片段带取图地址和 sub_type 0`() {
        val rig = imageRig()
        val name = rig.store.put(pngBytes())!!

        val actions = rig.core.inject("看看这个", listOf(name))

        val event = JSONObject(actions.upstreamFrame!!)
        val segments = event.getJSONArray("message")
        assertEquals(2, segments.length())
        assertEquals("看看这个", textOf(segments, 0))
        val image = segments.getJSONObject(1)
        assertEquals("image", image.getString("type"))
        // Bot 只认 url，拿它用 HTTP 来取图。
        assertEquals("http://127.0.0.1:4567/i/$name", image.getJSONObject("data").getString("url"))
        // 缺了 sub_type，Bot 会把图片当成表情包。
        assertEquals(0, image.getJSONObject("data").getInt("sub_type"))
        assertEquals("看看这个[图片]", event.getString("raw_message"))

        val message = actions.message!!
        assertEquals("看看这个[图片]", message.text)
        assertEquals(listOf(ChatImage(name, null)), message.images)
    }

    @Test
    fun `只发图片不写文字也可以`() {
        val rig = imageRig()
        val name = rig.store.put(pngBytes())!!

        val message = rig.core.inject("  ", listOf(name)).message!!

        assertEquals("[图片]", message.text)
        assertEquals(1, message.images.size)
    }

    @Test
    fun `图片文件名不合法不能发`() {
        val rig = imageRig()
        for (bad in listOf("../a.png", "a.txt", "a.png/x", "a.png?b=1", "", "C:\\a.png")) {
            assertRejected { rig.core.inject("看", listOf(bad)) }
        }
        // 一条都没发出去。
        assertTrue(rig.core.recent(10).isEmpty())
    }

    @Test
    fun `一次最多发四张图`() {
        val rig = imageRig()
        val name = rig.store.put(pngBytes())!!

        assertRejected { rig.core.inject("看", listOf(name, name, name, name, name)) }
        assertEquals(4, rig.core.inject("看", listOf(name, name, name, name)).message!!.images.size)
    }

    @Test(expected = IllegalStateException::class)
    fun `图片服务没开时发不出图片`() {
        connectedCore().inject("看", listOf("a.png"))
    }

    @Test(expected = IllegalStateException::class)
    fun `图片不在了发不出去`() {
        val rig = imageRig()
        rig.core.inject("看", listOf("9.png"))
    }

    @Test
    fun `图片发不出去时不留下半条消息`() {
        val rig = imageRig()
        rig.store.running = false

        try {
            rig.core.inject("看", listOf("1.png"))
            fail("应该发不出去")
        } catch (_: IllegalStateException) {
        }

        assertTrue(rig.core.recent(10).isEmpty())
    }

    @Test
    fun `引用窗口消息时，引用段用的是那条消息的 ID`() {
        val core = connectedWithSnowLuma()
        val quoted = core.inject("帮我查一下").message!!

        val actions = core.inject("查到了吗", reply = quoteOf(quoted))

        val segments = JSONObject(actions.upstreamFrame!!).getJSONArray("message")
        assertEquals("reply", segments.getJSONObject(0).getString("type"))
        assertEquals(quoted.messageId.toString(), segments.getJSONObject(0).getJSONObject("data").getString("id"))
        assertEquals("查到了吗", textOf(segments, 1))
        // 引用条里带着被引用那条的 ID：窗口重发这条消息时要原样交回来。
        assertEquals(ChatQuote("owner", "帮我查一下", false, quoted.messageId), actions.message!!.quote)
    }

    @Test
    fun `引用一条 QQ 上的消息时，ID 原样交给协议端`() {
        val core = connectedWithSnowLuma()
        core.onDownstreamFrame(privateMessage(owner, "在吗", messageId = 12345))

        val actions = core.inject("嗯", reply = MessageSummary(12345, false, "owner", "在吗", false, 1700000000))

        val segments = JSONObject(actions.upstreamFrame!!).getJSONArray("message")
        assertEquals("12345", segments.getJSONObject(0).getJSONObject("data").getString("id"))
        assertEquals(ChatQuote("owner", "在吗", false, 12345, false), actions.message!!.quote)
        // QQ 上的消息由协议端去认，代理不代答。
        val lookup = core.onUpstreamFrame(getMessage(12345))
        assertEquals(getMessage(12345), lookup.downstreamFrame)
        assertNull(lookup.upstreamFrame)
    }

    @Test
    fun `引用带图的消息时，引用条记着有图`() {
        val rig = imageRig()
        val quoted = rig.core.inject("看看这个", listOf(rig.store.put(pngBytes())!!)).message!!

        val actions = rig.core.inject("怎么样", reply = quoteOf(quoted))

        assertEquals(ChatQuote("owner", "看看这个", true, quoted.messageId), actions.message!!.quote)
    }

    // ── 图片与引用：Bot → 窗口 ──

    @Test
    fun `Bot 发的图片被存下来，正文里留占位`() {
        val rig = imageRig()
        val png = pngBytes()

        val message = rig.core.onUpstreamFrame(
            sendPrivate(owner, JSONArray().put(textSegment("看这个")).put(imageSegment(base64(png)))),
        ).message!!

        assertEquals("看这个[图片]", message.text)
        assertEquals(1, message.images.size)
        assertEquals("1.png", message.images[0].name)
        assertNull(message.images[0].url)
        assertArrayEquals(png, rig.store.files[message.images[0].name])
    }

    @Test
    fun `不是图片的 base64 不存`() {
        val rig = imageRig()

        val message = rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(imageSegment("QUJD")))).message!!

        assertEquals("[图片]", message.text)
        assertTrue(message.images.isEmpty())
        assertTrue(rig.store.files.isEmpty())
    }

    @Test
    fun `存不下去时只留占位`() {
        val rig = imageRig()
        rig.store.full = true

        val message = rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(imageSegment(base64(pngBytes()))))).message!!

        assertEquals("[图片]", message.text)
        assertTrue(message.images.isEmpty())
    }

    @Test
    fun `图片带地址时消息里带地址，代理不下载`() {
        val rig = imageRig()
        val url = "https://gchat.qpic.cn/gchatpic_new/0/0-0-ABC/0"
        val segment = JSONObject().put("type", "image").put("data", JSONObject().put("file", "ABC.jpg").put("url", url))

        val message = rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(segment))).message!!

        assertEquals(listOf(ChatImage("", url)), message.images)
        assertTrue(rig.store.files.isEmpty())
    }

    @Test
    fun `file 本身是网址时也当成地址`() {
        val rig = imageRig()
        val segment = JSONObject().put("type", "image").put("data", JSONObject().put("file", "https://example.com/a.png"))

        assertEquals(listOf(ChatImage("", "https://example.com/a.png")), rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(segment))).message!!.images)
    }

    @Test
    fun `主人在 QQ 里发的图片带图床地址`() {
        val rig = imageRig()
        val url = "https://multimedia.nt.qq.com.cn/download"
        val frame = JSONObject(privateMessage(owner, "", messageId = 7))
            .put(
                "message",
                JSONArray().put(textSegment("看")).put(JSONObject().put("type", "image").put("data", JSONObject().put("file", "ABC.jpg").put("url", url))),
            )
            .toString()

        val message = rig.core.onDownstreamFrame(frame).message!!

        assertEquals("看[图片]", message.text)
        assertEquals(listOf(ChatImage("", url)), message.images)
    }

    @Test
    fun `超长帧里的图片被存下来`() {
        val rig = imageRig()
        val png = pngBytes(200 * 1024)
        val frame = sendPrivate(owner, JSONArray().put(textSegment("看这个")).put(imageSegment(base64(png))), echo = "big-img")
        assertTrue("测试用的帧要超过解析上限", frame.length > 256 * 1024)

        val actions = rig.core.onUpstreamFrame(frame)

        // 一个字节都不改。
        assertEquals(frame, actions.downstreamFrame)
        val message = actions.message!!
        assertEquals("看这个[图片]", message.text)
        assertEquals(1, message.images.size)
        assertArrayEquals(png, rig.store.files[message.images[0].name])
    }

    @Test
    fun `超长帧里的文字提到 base64 不会被当成图片`() {
        val rig = imageRig()
        // 文字段里原样写着一段和图片段一模一样的 JSON。转义之后引号前面都有反斜杠，
        // 不可能是哪个键的值。
        val decoy = """假装的 {"file":"base64://${base64(pngBytes(200 * 1024))}"}"""
        val frame = sendPrivate(owner, JSONArray().put(imageSegment("QUJD".repeat(70 * 1024))).put(textSegment(decoy)), echo = "big-decoy")
        assertTrue("测试用的帧要超过解析上限", frame.length > 256 * 1024)

        val message = rig.core.onUpstreamFrame(frame).message!!

        assertTrue(rig.store.files.isEmpty())
        // 正文太长，窗口里只留开头一段。
        assertTrue(message.text.startsWith("[图片]" + decoy.take(3900)))
        assertTrue(message.text.endsWith("…（内容过长，已截断）"))
    }

    @Test
    fun `超长帧里的语音不会留成图片`() {
        val rig = imageRig()
        val record = JSONObject().put("type", "record").put("data", JSONObject().put("file", "base64://" + "QUJD".repeat(70 * 1024)))
        val frame = sendPrivate(owner, JSONArray().put(record).put(textSegment("听这个")), echo = "big-record")

        val message = rig.core.onUpstreamFrame(frame).message!!

        assertEquals("[语音]听这个", message.text)
        assertTrue(rig.store.files.isEmpty())
    }

    @Test
    fun `超长帧里的图片，斜杠写不写成转义都认得出`() {
        val rig = imageRig()
        // JPEG 的文件头里是一串 FF，编成 base64 后带斜杠。有的 JSON 库会把斜杠写成 \/
        // （Bot 用的 orjson 和 Android 的 org.json 都不转义，桌面上的 org.json 会）。
        val jpeg = ByteArray(200 * 1024).also { bytes ->
            byteArrayOf(0xff.toByte(), 0xd8.toByte(), 0xff.toByte(), 0xff.toByte(), 0xff.toByte(), 0xff.toByte()).copyInto(bytes)
        }
        val encoded = base64(jpeg)
        assertTrue("测试数据要带斜杠", '/' in encoded)
        val files = listOf("base64://$encoded", "base64://${encoded.replace("/", "\\/")}")

        for (file in files) {
            val frame = """{"action":"send_private_msg","params":{"user_id":$owner,"message":[{"type":"image","data":{"file":"$file"}}]},"echo":"big-slash"}"""
            assertTrue(frame.length > 256 * 1024)

            val message = rig.core.onUpstreamFrame(frame).message!!

            assertEquals(1, message.images.size)
            val name = message.images[0].name
            assertEquals("jpg", name.substringAfter('.'))
            assertArrayEquals(jpeg, rig.store.files[name])
        }
    }

    @Test
    fun `认得出四种图片格式`() {
        val webp = byteArrayOf(0x52, 0x49, 0x46, 0x46, 0x10, 0, 0, 0, 0x57, 0x45, 0x42, 0x50)

        assertEquals("jpg", sniffImageExtension(byteArrayOf(0xff.toByte(), 0xd8.toByte(), 0xff.toByte(), 0xe0.toByte())))
        assertEquals("png", sniffImageExtension(pngBytes()))
        assertEquals("gif", sniffImageExtension("GIF89a".toByteArray()))
        assertEquals("webp", sniffImageExtension(webp))
        assertNull("RIFF 开头的不一定是 WebP", sniffImageExtension("RIFF????WAVE".toByteArray()))
        assertNull(sniffImageExtension(ByteArray(0)))
    }

    // ── 图片与引用：Bot 来问被引用的消息（get_msg）──

    @Test
    fun `Bot 来问窗口消息的原文，由代理回答`() {
        val core = connectedWithSnowLuma()
        val quoted = core.inject("帮我查一下").message!!

        val actions = core.onUpstreamFrame(getMessage(quoted.messageId.toString()))

        // 不转给协议端：QQ 上没有这条消息。
        assertNull(actions.downstreamFrame)
        val response = JSONObject(actions.upstreamFrame!!)
        assertEquals("ok", response.getString("status"))
        assertEquals(0, response.getInt("retcode"))
        assertEquals("g1", response.getString("echo"))
        val data = response.getJSONObject("data")
        assertEquals(quoted.messageId, data.getLong("message_id"))
        assertEquals(quoted.messageId, data.getLong("real_id"))
        assertEquals("private", data.getString("message_type"))
        assertEquals(owner.toLong(), data.getJSONObject("sender").getLong("user_id"))
        assertEquals(listOf("帮我查一下"), segmentsOfText(data))
        assertEquals("帮我查一下", data.getString("raw_message"))
    }

    @Test
    fun `没见过主人的 QQ 昵称时，回答里写主人`() {
        val core = connectedWithSnowLuma()
        val quoted = core.inject("帮我查一下").message!!

        assertEquals("主人", detailOf(core, quoted.messageId).getJSONObject("sender").getString("nickname"))
    }

    @Test
    fun `见过主人在 QQ 里的昵称后，回答里用这个昵称`() {
        val core = connectedWithSnowLuma()
        core.onDownstreamFrame(privateMessage(owner, "在吗", messageId = 3))
        val quoted = core.inject("帮我查一下").message!!

        assertEquals("某人", detailOf(core, quoted.messageId).getJSONObject("sender").getString("nickname"))
    }

    @Test
    fun `带图的引用只给文字占位，不给地址`() {
        val rig = imageRig()
        val quoted = rig.core.inject("看看这个", listOf(rig.store.put(pngBytes())!!)).message!!

        val data = detailOf(rig.core, quoted.messageId)

        // Bot 处理引用里的图片段时会去下载，结果又只留下文字；给它地址只是白下载一遍。
        assertEquals(listOf("看看这个", "[图片]"), segmentsOfText(data))
        assertEquals("看看这个[图片]", data.getString("raw_message"))
    }

    @Test
    fun `引用 Bot 自己的回复时，回答里是 Bot 的 QQ 号`() {
        val core = connectedWithSnowLuma()
        val reply = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")))).message!!

        val data = detailOf(core, reply.messageId)

        assertEquals(bot.toLong(), data.getJSONObject("sender").getLong("user_id"))
        assertEquals(listOf("在的"), segmentsOfText(data))
    }

    @Test
    fun `没发到 QQ 的带图回复，被引用时图片也只给占位`() {
        val rig = imageRig().apply { core.onDownstreamClosed() }
        val png = pngBytes()
        val reply = rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("看")).put(imageSegment(base64(png))))).message!!

        val data = detailOf(rig.core, reply.messageId)

        assertEquals(listOf("看", "[图片]"), segmentsOfText(data))
    }

    @Test
    fun `get_msg 的 ID 和 echo 写成数字也能认`() {
        val core = connectedWithSnowLuma()
        val quoted = core.inject("帮我查一下").message!!

        val response = JSONObject(core.onUpstreamFrame(getMessage(quoted.messageId, echo = 7)).upstreamFrame!!)

        assertEquals("ok", response.getString("status"))
        assertEquals(7, response.getInt("echo"))
    }

    @Test
    fun `协议端没连着时，记得的消息也由代理回答，不记得的回失败`() {
        val core = connectedCore()
        core.onDownstreamFrame(privateMessage(owner, "在吗", messageId = 7))

        val known = JSONObject(core.onUpstreamFrame(getMessage(7)).upstreamFrame!!)
        assertEquals("ok", known.getString("status"))
        assertEquals(listOf("在吗"), segmentsOfText(known.getJSONObject("data")))

        val unknown = JSONObject(core.onUpstreamFrame(getMessage(999)).upstreamFrame!!)
        assertEquals("failed", unknown.getString("status"))
        assertEquals("g1", unknown.getString("echo"))
    }

    // ── 图片与引用：代理重启之后 ──

    @Test
    fun `代理重启后，靠摘要认得出窗口里的旧消息`() {
        val quoted = connectedWithSnowLuma().inject("帮我查一下").message!!

        // Bot 重启让代理重新来过，消息表是空的。
        val restarted = connectedWithSnowLuma()
        val actions = restarted.inject("查到了吗", reply = quoteOf(quoted))

        val segments = JSONObject(actions.upstreamFrame!!).getJSONArray("message")
        assertEquals(quoted.messageId.toString(), segments.getJSONObject(0).getJSONObject("data").getString("id"))
        assertEquals(ChatQuote("owner", "帮我查一下", false, quoted.messageId), actions.message!!.quote)
        // Bot 回头来问，也答得上来。
        assertEquals("帮我查一下", detailOf(restarted, quoted.messageId).getString("raw_message"))
    }

    @Test
    fun `界面不知道 ID 的旧消息，现分配一个并登记`() {
        val core = connectedWithSnowLuma()

        val actions = core.inject("接着说", reply = MessageSummary(0, true, "bot", "上一句", false))
        val id = JSONObject(actions.upstreamFrame!!).getJSONArray("message").getJSONObject(0).getJSONObject("data").getString("id").toLong()

        assertTrue(id < 0)
        assertEquals(ChatQuote("bot", "上一句", false, id, true), actions.message!!.quote)
        assertEquals("上一句", detailOf(core, id).getString("raw_message"))
    }

    @Test
    fun `回灌聊天记录后，Bot 问旧消息答得上来`() {
        val core = connectedWithSnowLuma()

        core.rememberHistory(
            listOf(
                MessageSummary(-555, true, "owner", "[图片]", true, 1700000000),
                MessageSummary(-556, true, "bot", "上一句", false, 1700000001),
            ),
        )

        val withImage = detailOf(core, -555)
        assertEquals(listOf("[图片]"), segmentsOfText(withImage))
        assertEquals(1700000000L, withImage.getLong("time"))
        assertEquals(owner.toLong(), withImage.getJSONObject("sender").getLong("user_id"))
        assertEquals("上一句", detailOf(core, -556).getString("raw_message"))
    }

    @Test
    fun `回灌不覆盖代理见过的，也不登记来路不明的条目`() {
        val core = connectedWithSnowLuma()
        val seen = core.inject("新内容").message!!

        core.rememberHistory(
            listOf(
                quoteOf(seen).copy(text = "旧内容"),
                MessageSummary(-777, true, "stranger", "x", false),
                MessageSummary(0, true, "owner", "x", false),
            ),
        )

        assertEquals("新内容", detailOf(core, seen.messageId).getString("raw_message"))
        // 角色不对的和没有 ID 的都没登记：Bot 来问，照旧转给协议端。
        val lookup = core.onUpstreamFrame(getMessage(-777))
        assertEquals(getMessage(-777), lookup.downstreamFrame)
        assertNull(lookup.upstreamFrame)
    }

    // ── 图片与引用：回复在 QQ 上的 ID ──

    @Test
    fun `SnowLuma 回了消息 ID 后，窗口收到更新`() {
        val core = connectedWithSnowLuma()
        val mirrored = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "send-1")).message!!
        assertTrue(mirrored.messageIdIsLocal)

        val actions = core.onDownstreamFrame(sendResponse("send-1", 777))

        assertEquals(MessageIdUpdate(mirrored.messageId, 777), actions.messageIdUpdate)
        assertNull(actions.message)
        // 从此它在 QQ 上有了身份：Bot 来问，转给协议端。
        val lookup = core.onUpstreamFrame(getMessage(777))
        assertEquals(getMessage(777), lookup.downstreamFrame)
        assertNull(lookup.upstreamFrame)
    }

    @Test
    fun `recent 里那条消息也换成了新 ID`() {
        val core = connectedWithSnowLuma()
        val mirrored = core.onUpstreamFrame(
            sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "send-5"),
        ).message!!
        core.onDownstreamFrame(sendResponse("send-5", 777))

        val stored = core.recent(10).last()

        assertEquals(777L, stored.messageId)
        assertFalse(stored.messageIdIsLocal)
        // 换的只是 ID：窗口靠它认消息的那几样都没动。
        assertEquals(mirrored.copy(messageId = 777, messageIdIsLocal = false), stored)
    }

    @Test
    fun `SnowLuma 回失败时不换 ID`() {
        val core = connectedWithSnowLuma()
        val mirrored = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "send-2")).message!!

        assertNull(core.onDownstreamFrame(sendResponse("send-2", null, status = "failed")).messageIdUpdate)
        // 这条回复只在本机有，Bot 来问仍由代理回答。
        assertEquals("ok", JSONObject(core.onUpstreamFrame(getMessage(mirrored.messageId)).upstreamFrame!!).getString("status"))
    }

    @Test
    fun `认不出的 echo 不算数`() {
        val core = connectedWithSnowLuma()
        core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "send-4"))

        assertNull(core.onDownstreamFrame(sendResponse("别的请求", 777)).messageIdUpdate)
    }

    @Test
    fun `超长帧的回复也对得上 ID`() {
        val rig = imageRig()
        val echo = "带引号的\"echo"
        val mirrored = rig.core.onUpstreamFrame(
            sendPrivate(owner, JSONArray().put(imageSegment(base64(pngBytes(200 * 1024)))), echo = echo),
        ).message!!
        assertTrue(mirrored.messageIdIsLocal)

        val actions = rig.core.onDownstreamFrame(sendResponse(echo, 999))

        assertEquals(MessageIdUpdate(mirrored.messageId, 999), actions.messageIdUpdate)
    }

    @Test
    fun `没发到 QQ 的回复，回给 Bot 的 ID 和窗口里的一致`() {
        val core = connectedCore()

        val actions = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的"))))

        assertEquals(actions.message!!.messageId, JSONObject(actions.upstreamFrame!!).getJSONObject("data").getLong("message_id"))
        assertTrue(actions.message!!.messageIdIsLocal)
        // SnowLuma 过后才连上：这条回复仍然只在本机有。
        core.onDownstreamOpened()
        assertEquals("ok", JSONObject(core.onUpstreamFrame(getMessage(actions.message!!.messageId)).upstreamFrame!!).getString("status"))
    }

    @Test
    fun `超长帧的回复在 SnowLuma 没连着时，回给 Bot 的 ID 也和窗口里的一致`() {
        val rig = imageRig().apply { core.onDownstreamClosed() }

        val actions = rig.core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(imageSegment("QUJD".repeat(70 * 1024))), echo = "big-nc"))

        assertEquals(actions.message!!.messageId, JSONObject(actions.upstreamFrame!!).getJSONObject("data").getLong("message_id"))
    }

    @Test
    fun `QQ 消息的 ID 可以是负数`() {
        val core = connectedWithSnowLuma()

        val message = core.onDownstreamFrame(privateMessage(owner, "在吗", messageId = -12345)).message!!

        assertEquals(-12345L, message.messageId)
        assertFalse(message.messageIdIsLocal)
    }

    // ── 图片与引用：Bot 发往 QQ 的回复里的引用段 ──

    @Test
    fun `引用没发到 QQ 的回复，等 SnowLuma 连上后引用段照样去掉`() {
        val core = connectedCore()
        val undelivered = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")))).message!!
        core.onDownstreamOpened()

        val frame = sendPrivate(owner, JSONArray().put(replySegment(undelivered.messageId.toString())).put(textSegment("补充一句")), echo = "e2")

        assertEquals(1, JSONObject(core.onUpstreamFrame(frame).downstreamFrame!!).getJSONObject("params").getJSONArray("message").length())
    }

    @Test
    fun `已经发到 QQ 的回复，引用段保留`() {
        val core = connectedWithSnowLuma()
        core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")), echo = "send-3"))
        core.onDownstreamFrame(sendResponse("send-3", 777))

        val frame = sendPrivate(owner, JSONArray().put(replySegment("777")).put(textSegment("补充一句")), echo = "e2")

        assertEquals(frame, core.onUpstreamFrame(frame).downstreamFrame)
    }

    // ── 图片与引用：窗口里显示别人引用了谁 ──

    @Test
    fun `Bot 的回复带引用时，窗口里显示引用条`() {
        val core = connectedWithSnowLuma()
        val quoted = core.inject("帮我查一下").message!!

        val message = core.onUpstreamFrame(
            sendPrivate(owner, JSONArray().put(replySegment(quoted.messageId.toString())).put(textSegment("查到了"))),
        ).message!!

        assertEquals(ChatQuote("owner", "帮我查一下", false, quoted.messageId), message.quote)
        assertEquals("查到了", message.text)
    }

    @Test
    fun `引用条里的图片只标出来，不在文字里`() {
        val rig = imageRig()
        val quoted = rig.core.inject("看看这个", listOf(rig.store.put(pngBytes())!!)).message!!

        val message = rig.core.onUpstreamFrame(
            sendPrivate(owner, JSONArray().put(replySegment(quoted.messageId.toString())).put(textSegment("看到了"))),
        ).message!!

        assertEquals(ChatQuote("owner", "看看这个", true, quoted.messageId), message.quote)
    }

    @Test
    fun `被引用的消息代理不记得时不显示引用条`() {
        val core = connectedWithSnowLuma()

        val message = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(replySegment(999)).put(textSegment("嗯")))).message!!

        assertNull(message.quote)
        assertEquals("嗯", message.text)
    }

    @Test
    fun `主人在 QQ 里引用 Bot 的回复`() {
        val core = connectedWithSnowLuma()
        val reply = core.onUpstreamFrame(sendPrivate(owner, JSONArray().put(textSegment("在的")))).message!!
        val frame = JSONObject(privateMessage(owner, "", messageId = 8))
            .put("message", JSONArray().put(replySegment(reply.messageId.toString())).put(textSegment("再说一遍")))
            .toString()

        val message = core.onDownstreamFrame(frame).message!!

        assertEquals("owner", message.role)
        assertEquals(ChatQuote("bot", "在的", false, reply.messageId), message.quote)
        assertEquals("再说一遍", message.text)
        assertEquals(8L, message.messageId)
        assertFalse(message.messageIdIsLocal)
    }
}
