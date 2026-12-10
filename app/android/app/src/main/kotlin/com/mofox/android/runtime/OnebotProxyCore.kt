package com.mofox.android.runtime

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.ArrayDeque
import kotlin.random.Random

/** 聊天消息里的一张图片。[name] 非空表示文件已经在聊天图片目录里；否则 [url] 是要下载的地址。 */
data class ChatImage(
    val name: String,
    val url: String?,
)

/**
 * 一条消息引用了另一条。只留显示要用的东西。
 *
 * [id] 和 [local] 是被引用那条消息的 ID：窗口里重发这条消息时要原样交回来。
 */
data class ChatQuote(
    /** 被引用的那条是谁说的："bot" 或 "owner"。 */
    val role: String,
    val text: String,
    val hasImage: Boolean,
    val id: Long = 0,
    /** [id] 是不是只在本机有意义（QQ 上没有那条消息）。 */
    val local: Boolean = true,
)

    /** 聊天窗口里的一条消息。 */
    data class ChatMessage(
        val seq: Long,
        /** "bot" 或 "owner"。 */
        val role: String,
        /** 一行可读文本；图片的位置是 [图片] 占位，顺序和 [images] 一致（多出来的占位是没取到的图）。 */
        val text: String,
    /** epoch 毫秒。 */
    val time: Long,
    /** "app"=窗口发出，"qq"=QQ 私聊里发出，"bot"=Bot 的回复。 */
    val origin: String,
    val images: List<ChatImage> = emptyList(),
    val quote: ChatQuote? = null,
    /** 引用这条消息时用的 ID；0 表示还不知道。 */
    val messageId: Long = 0,
    /** [messageId] 是不是只在本机有意义（QQ 上没有这条消息）。 */
    val messageIdIsLocal: Boolean = true,
)

/** Bot 的一条回复在 QQ 上的 ID 到了。界面按 [was] 找到那条消息，把 ID 换成 [messageId]。 */
data class MessageIdUpdate(val was: Long, val messageId: Long)

/**
 * 界面交给代理的一条消息的摘要：引用它的时候，以及 Bot 连上来时回灌聊天记录的时候。
 * 代理只把消息记在内存里，重启后靠这份摘要认得出旧消息。
 */
data class MessageSummary(
    /** 这条消息的 ID；0 表示界面不知道。 */
    val id: Long,
    /** [id] 是不是只在本机有意义（QQ 上没有这条消息）。 */
    val local: Boolean,
    /** "bot" 或 "owner"。 */
    val role: String,
    val text: String,
    val hasImage: Boolean,
    /** 发出时刻，epoch 秒；不知道时为 0。 */
    val timeSec: Long = 0,
)

/** 聊天桥状态，原样交给界面。 */
data class ChatBridgeStatus(
    /** 代理是否已连上 Bot 的 OneBot 适配器。 */
    val upstreamConnected: Boolean = false,
    /** 代理是否正在监听 SnowLuma 要连的端口。 */
    val listening: Boolean = false,
    /** 监听失败的原因（通常是端口被别的程序占用）。 */
    val listenError: String? = null,
    /** SnowLuma 是否连着代理。 */
    val protocolConnected: Boolean = false,
    /** SnowLuma 心跳里的 online；null 表示未知。 */
    val qqOnline: Boolean? = null,
)

/**
 * 代理存取聊天图片的地方。接线层给落在磁盘上的实现，测试里给内存版。
 *
 * 图片文件名里有随机串，本身也是 Bot 取图地址里唯一的凭据。
 */
interface ChatImageStore {
    /** 存一张图，返回它在聊天图片目录里的文件名；存不了返回 null。 */
    fun put(bytes: ByteArray): String?

    /** Bot 来取这张图用的地址；图片服务没开或没有这个文件时返回 null。 */
    fun urlFor(name: String): String?

    companion object {
        /** 不存图：图片一律显示成占位。 */
        val NONE: ChatImageStore = object : ChatImageStore {
            override fun put(bytes: ByteArray): String? = null
            override fun urlFor(name: String): String? = null
        }
    }
}

/** 按文件头认图片格式，返回扩展名（不带点）；认不出返回 null。 */
internal fun sniffImageExtension(bytes: ByteArray): String? = when {
    hasSignature(bytes, JPEG_SIGNATURE) -> "jpg"
    hasSignature(bytes, PNG_SIGNATURE) -> "png"
    hasSignature(bytes, "GIF8".toByteArray(Charsets.US_ASCII)) -> "gif"
    hasSignature(bytes, "RIFF".toByteArray(Charsets.US_ASCII)) &&
        bytes.size >= 12 && String(bytes, 8, 4, Charsets.US_ASCII) == "WEBP" -> "webp"
    else -> null
}

private fun hasSignature(bytes: ByteArray, signature: ByteArray): Boolean =
    bytes.size >= signature.size && signature.indices.all { bytes[it] == signature[it] }

private val JPEG_SIGNATURE = byteArrayOf(0xff.toByte(), 0xd8.toByte(), 0xff.toByte())
private val PNG_SIGNATURE = byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)

/**
 * 代理处理完一件事之后要做的事。
 *
 * [OnebotProxyCore] 只负责计算，不执行任何对外动作。这样它内部的锁不会在
 * 调用外部代码时被持有：否则"停止监听时等下游关闭、下游关闭回调又在等这把锁"
 * 会互相卡住。
 */
class ProxyActions {
    /** 非 null 表示要开始（true）或停止（false）监听 SnowLuma 的端口。 */
    var listen: Boolean? = null
    var disconnectDownstream = false
    var upstreamFrame: String? = null
    var downstreamFrame: String? = null
    var message: ChatMessage? = null
    var status: ChatBridgeStatus? = null
    var messageIdUpdate: MessageIdUpdate? = null
}

/**
 * 聊天桥的帧处理逻辑：坐在 SnowLuma 和 Bot 的 OneBot 适配器之间。
 *
 * - 两个方向的帧原样透传；
 * - 主人私聊两个方向的消息各复制一份给聊天窗口，消息里的图片一并带给窗口；
 * - 聊天窗口发消息时，向 Bot 注入一条"主人私聊"事件，不经过 SnowLuma；可以带
 *   图片（Bot 用代理给的回环地址来取）和引用；
 * - 代理记下它见过的每条消息。窗口里才有的消息（窗口发的、没发到 QQ 的回复）
 *   在 QQ 上不存在，Bot 为引用它们来问 get_msg 时，由代理代答；
 * - SnowLuma 没连着时，替它回应 Bot 的请求：发给主人的私聊回成功（窗口里
 *   看得到），其余回失败。Bot 不会等到超时，回复也不会丢出它的聊天历史；
 * - Bot 发给 SnowLuma 的回复里若引用了一条只在本机有意义的消息，转发前去掉
 *   引用段（QQ 上没有那条消息）。
 *
 * 本类不依赖 Android，便于单元测试；对外动作全部通过 [ProxyActions] 交给接线层。
 */
class OnebotProxyCore(
    ownerQq: String,
    private val botQq: String,
    private val images: ChatImageStore = ChatImageStore.NONE,
) {
    private val ownerQq = ownerQq.trim()
    private val buffer = ArrayDeque<ChatMessage>()
    private val known = LinkedHashMap<Int, KnownMessage>()
    private val pendingSends = HashMap<String, Int>()
    private var nextSeq = 1L

    /** 主人在 QQ 事件里报过的昵称，引用窗口里发的消息时给 Bot 看。 */
    private var ownerNickname: String? = null

    @Volatile
    var upstreamConnected = false
        private set

    @Volatile
    var listening = false
        private set

    @Volatile
    var listenError: String? = null
        private set

    @Volatile
    var protocolConnected = false
        private set

    @Volatile
    var qqOnline: Boolean? = null
        private set

    fun status() = ChatBridgeStatus(
        upstreamConnected = upstreamConnected,
        listening = listening,
        listenError = listenError,
        protocolConnected = protocolConnected,
        qqOnline = qqOnline,
    )

    // ── 连接生命周期 ──
    //
    // 监听规则：只在连上 Bot 之后才监听 SnowLuma 的端口。Bot 没起来或断开时
    // 不监听，SnowLuma 得到的是和没有代理时一样的"连接被拒绝"。

    @Synchronized
    fun onUpstreamConnected(): ProxyActions = ProxyActions().apply {
        upstreamConnected = true
        listen = true
        status = status()
    }

    @Synchronized
    fun onUpstreamDisconnected(): ProxyActions = ProxyActions().apply {
        upstreamConnected = false
        listening = false
        protocolConnected = false
        qqOnline = null
        listen = false
        disconnectDownstream = true
        status = status()
    }

    @Synchronized
    fun onDownstreamOpened(): ProxyActions = ProxyActions().apply {
        protocolConnected = true
        qqOnline = null
        status = status()
    }

    @Synchronized
    fun onDownstreamClosed(): ProxyActions = ProxyActions().apply {
        protocolConnected = false
        qqOnline = null
        status = status()
    }

    @Synchronized
    fun onListeningStarted(): ProxyActions = ProxyActions().apply {
        listening = true
        listenError = null
        status = status()
    }

    @Synchronized
    fun onListenError(reason: String): ProxyActions = ProxyActions().apply {
        listening = false
        listenError = reason
        status = status()
    }

    // ── 帧处理 ──

    /** SnowLuma → Bot 的帧。原样转给 Bot，顺带识别主人的消息、心跳和 API 响应。 */
    @Synchronized
    fun onDownstreamFrame(frame: String): ProxyActions = ProxyActions().apply {
        upstreamFrame = frame
        try {
            if (frame.length <= PARSE_LIMIT) observeDownstream(frame, this)
        } catch (_: JSONException) {
            // 解析不了就不镜像，帧照常转发。
        }
    }

    /**
     * Bot → SnowLuma 的请求。SnowLuma 连着就转给它；没连着就替它回应，
     * 免得 Bot 等到超时。
     */
    @Synchronized
    fun onUpstreamFrame(frame: String): ProxyActions = ProxyActions().apply {
        var outgoing: String? = frame
        var echoKey: String? = null
        try {
            if (frame.length <= PARSE_LIMIT) {
                val request = JSONObject(frame)
                val action = request.optString("action")
                if (action.isNotEmpty()) {
                    val params = request.optJSONObject("params") ?: JSONObject()
                    if (!request.isNull("echo")) echoKey = echoKey(request.opt("echo"))
                    if (action == ACTION_GET_MSG) {
                        val answer = localMessageResponse(params, request.opt("echo"))
                        if (answer != null) {
                            // 这条消息只有本机知道，代理替协议端回答，不再往前转。
                            upstreamFrame = answer
                            return@apply
                        }
                    }
                    if (isSendToOwner(action, params)) {
                        message = mirrorBot(params.opt("message"), echoKey)
                    }
                    if (stripLocalReply(params)) outgoing = request.toString()
                }
            } else {
                // 超长帧不整体解析（多半带图片等媒体），只轻量地看一眼发给谁、带了什么字。
                val skim = skimBigFrame(frame)
                if (skim != null && skim.toOwner(ownerQq)) {
                    echoKey = literalEchoKey(skim.echoLiteral)
                    message = mirrorBotBig(skim, frame, echoKey)
                }
            }
        } catch (_: JSONException) {
            // 解析不了就原样转发。
        }
        // 没有 SnowLuma 就没有可转发的对象：请求已经在上面替它回应了，
        // 其余的帧直接丢弃。
        if (!protocolConnected) {
            upstreamFrame = noClientResponseLocked(frame)
            outgoing = null
        }
        downstreamFrame = outgoing.takeIf { protocolConnected }
    }

    /**
     * 给一帧请求配一个"没有 SnowLuma"时的回应；不是带 echo 的请求就返回 null。
     *
     * 发给主人的私聊带上刚镜像那条消息的 ID：Bot 记下的和窗口里显示的是同一个。
     *
     * 接线层在"刚判定要转发、SnowLuma 却恰好断了"时也用它，保证 Bot 的每个
     * 请求都有回应。
     */
    @Synchronized
    fun noClientResponse(frame: String): String? = try {
        noClientResponseLocked(frame)
    } catch (_: JSONException) {
        null
    }

    private fun noClientResponseLocked(frame: String): String? {
        if (frame.length <= PARSE_LIMIT) {
            val request = JSONObject(frame)
            val action = request.optString("action")
            if (action.isEmpty() || request.isNull("echo")) return null
            val params = request.optJSONObject("params") ?: JSONObject()
            val echo = request.opt("echo")
            return respond(isSendToOwner(action, params), echo, pendingSends.remove(echoKey(echo)))
        }
        val skim = skimBigFrame(frame) ?: return null
        val echo = skim.echoLiteral ?: return null
        return respondRaw(skim.toOwner(ownerQq), echo, pendingSends.remove(literalEchoKey(echo)))
    }

    /**
     * 聊天窗口发消息：构造一条"主人私聊"事件交给 Bot 走完整处理管线。
     *
     * @param imageNames 已经在聊天图片目录里的图片
     * @param reply 要引用的消息；不引用时为 null
     * @throws IllegalArgumentException 没有内容、过长，或图片名不合法
     * @throws IllegalStateException Bot 未连接、主人 QQ 号无效、图片服务没开
     */
    @Synchronized
    fun inject(
        text: String,
        imageNames: List<String> = emptyList(),
        reply: MessageSummary? = null,
    ): ProxyActions {
        val cleaned = sanitize(text).trim()
        require(cleaned.isNotBlank() || imageNames.isNotEmpty()) { "消息不能为空" }
        require(cleaned.length <= MAX_INJECT_CHARS) { "消息过长（上限 $MAX_INJECT_CHARS 字）" }
        require(imageNames.size <= MAX_SEND_IMAGES) { "一次最多发 $MAX_SEND_IMAGES 张图" }
        require(imageNames.all(::isChatImageName)) { "图片文件名无效" }
        check(upstreamConnected) { "Bot 尚未就绪" }
        val owner = ownerQq.toLongOrNull() ?: error("主人 QQ 号未配置或无效")

        val outgoing = ArrayList<Pair<String, String>>(imageNames.size)
        for (name in imageNames) {
            val url = images.urlFor(name) ?: throw IllegalStateException("图片不见了，或图片服务没有启动")
            outgoing += name to url
        }
        val quoteId = reply?.let(::registerQuote)
        val id = newLocalId()
        val nowMs = System.currentTimeMillis()
        // 和镜像进来的消息一个样子：正文里图片的位置留占位。
        val raw = cleaned + IMAGE_PLACEHOLDER.repeat(imageNames.size)
        val record = KnownMessage(
            role = "owner",
            senderId = owner,
            // Bot 回头引用这条消息时看到的昵称。事件里给 Bot 的仍是空串（见下）。
            nickname = ownerNickname ?: FALLBACK_OWNER_NICKNAME,
            timeSec = nowMs / 1000,
            text = raw,
            imageCount = imageNames.size,
            quoteId = quoteId,
            localOnly = true,
        )
        known[id] = record
        trimKnown()

        val event = JSONObject()
            .put("post_type", "message")
            .put("message_type", "private")
            .put("sub_type", "friend")
            .put("message_id", id)
            .put("user_id", owner)
            .put("time", nowMs / 1000)
            .put("message", injectedSegments(cleaned, quoteId, outgoing))
            .put("raw_message", raw)
            .put("sender", JSONObject().put("user_id", owner).put("nickname", "").put("card", ""))
        // 昵称留空：Bot 收到消息时会用 sender 里的昵称更新它记住的用户资料，
        // 空值表示"不更新"，QQ 里学到的主人昵称得以保留。
        botQq.trim().toLongOrNull()?.let { event.put("self_id", it) }

        return ProxyActions().apply {
            upstreamFrame = event.toString()
            // 用毫秒记：Bot 的回复也是毫秒，同一秒内的先后才排得对。
            message = remember(id, record, nowMs, "app", imageNames.map { ChatImage(it, null) })
        }
    }

    /**
     * Bot 刚连上来时，界面把聊天记录里的消息告诉代理。
     *
     * 代理的消息表只在内存里，重启后是空的；Bot 的聊天历史却还在，它回过头引用一条
     * 较早的窗口消息时会来问 get_msg。只补表里没有的，不覆盖代理自己见过的。
     */
    @Synchronized
    fun rememberHistory(entries: List<MessageSummary>) {
        for (entry in entries) {
            val key = intId(entry.id)?.takeIf { it != 0 } ?: continue
            if (entry.role !in ROLES || known.containsKey(key)) continue
            register(key, entry, entry.local)
        }
        trimKnown()
    }

    /** 最近的聊天消息，按时间升序。 */
    @Synchronized
    fun recent(limit: Int): List<ChatMessage> = buffer.toList().takeLast(limit.coerceIn(0, BUFFER_LIMIT))

    // ── 内部：消息表与 ID ──

    private fun knownRecord(id: Long): KnownMessage? = intId(id)?.let { known[it] }

    /**
     * 让代理记得一条要被引用的消息，返回引用时该用的 ID。
     *
     * 界面说这个 ID 在 QQ 上也有意义，就原样交还给 SnowLuma 去认。否则它只在本机
     * 有意义：代理还记着就用记着的；不记得了（多半是 Bot 重启过）按界面给的
     * 摘要重新登记；界面连 ID 都不知道（旧记录）就现分配一个。
     */
    private fun registerQuote(summary: MessageSummary): Long {
        val key = intId(summary.id)?.takeIf { it != 0 }
        if (key != null && known.containsKey(key)) return key.toLong()
        // 代理不记得这条消息：按摘要登记。界面连 ID 都不知道（旧记录）时现分配一个。
        val registered = key ?: newLocalId()
        register(registered, summary, localOnly = key == null || summary.local)
        return registered.toLong()
    }

    private fun register(key: Int, summary: MessageSummary, localOnly: Boolean) {
        val isOwner = summary.role == "owner"
        known[key] = KnownMessage(
            role = if (isOwner) "owner" else "bot",
            senderId = (if (isOwner) ownerQq else botQq).trim().toLongOrNull(),
            nickname = if (isOwner) (ownerNickname ?: FALLBACK_OWNER_NICKNAME) else "",
            timeSec = summary.timeSec.takeIf { it > 0 } ?: System.currentTimeMillis() / 1000,
            // 界面给的文字里带着 [图片] 占位；这里有没有图另算，免得代答时重复。
            text = clip(summary.text.replace(IMAGE_PLACEHOLDER, "")),
            imageCount = if (summary.hasImage) 1 else 0,
            quoteId = null,
            localOnly = localOnly,
        )
    }

    /**
     * Bot 为引用来问一条消息的原文。只有本机知道的消息由代理回答；SnowLuma 没连着
     * 而代理恰好记得的，也由代理回答。其余情况返回 null，照旧转给 SnowLuma。
     */
    private fun localMessageResponse(params: JSONObject, echo: Any?): String? {
        val id = longOrNull(params.opt("message_id")) ?: return null
        val record = knownRecord(id) ?: return null
        if (!record.localOnly && protocolConnected) return null
        return JSONObject()
            .put("status", "ok")
            .put("retcode", 0)
            .put("data", messageDetail(id, record))
            .put("echo", echo)
            .toString()
    }

    /**
     * 照 SnowLuma 的 get_msg 的样子：消息事件对象去掉 post_type、self_id，加 real_id。
     *
     * 图片只给文字占位。Bot 处理引用里的图片段时会去下载，随后又只留下引用里的
     * 文字；给它地址只是让它白下载一遍。
     */
    private fun messageDetail(id: Long, record: KnownMessage): JSONObject {
        val text = quoteText(record)
        val segments = JSONArray()
        if (text.isNotEmpty()) {
            segments.put(JSONObject().put("type", "text").put("data", JSONObject().put("text", text)))
        }
        repeat(record.imageCount) {
            segments.put(JSONObject().put("type", "text").put("data", JSONObject().put("text", IMAGE_PLACEHOLDER)))
        }
        return JSONObject()
            .put("message_id", id)
            .put("real_id", id)
            .put("time", record.timeSec)
            .put("message_type", "private")
            .put("user_id", record.senderId ?: JSONObject.NULL)
            .put("message", segments)
            .put("raw_message", text + IMAGE_PLACEHOLDER.repeat(record.imageCount))
            .put("sender", JSONObject().put("user_id", record.senderId ?: JSONObject.NULL).put("nickname", record.nickname))
    }

    /** 注入事件的消息段：引用、文字、图片。 */
    private fun injectedSegments(text: String, quoteId: Long?, images: List<Pair<String, String>>): JSONArray {
        val segments = JSONArray()
        if (quoteId != null) {
            segments.put(JSONObject().put("type", "reply").put("data", JSONObject().put("id", quoteId.toString())))
        }
        if (text.isNotEmpty()) {
            segments.put(JSONObject().put("type", "text").put("data", JSONObject().put("text", text)))
        }
        for ((name, url) in images) {
            // sub_type 必须写明是 0：缺了它 Bot 会把图片当成表情包。
            // Bot 只认 url（拿它用 HTTP 来取），本机文件名只是给日志看的。
            segments.put(
                JSONObject().put("type", "image").put(
                    "data",
                    JSONObject().put("file", name).put("sub_type", 0).put("url", url),
                ),
            )
        }
        return segments
    }

    /** 引用条上显示什么：不带 [图片] 占位，有没有图由 [ChatQuote.hasImage] 说了算。 */
    private fun describeQuote(id: Long): ChatQuote? {
        val record = knownRecord(id) ?: return null
        return ChatQuote(record.role, quoteText(record), record.imageCount > 0, id, record.localOnly)
    }

    /** 记下的原文里去掉 [图片] 占位：有没有图另算，免得代答时重复。 */
    private fun quoteText(record: KnownMessage): String = clip(record.text.replace(IMAGE_PLACEHOLDER, ""))

    /**
     * 去掉指向"只在本机有意义的消息"的引用段。
     *
     * Bot 内置的回复不带引用；但插件可以用带引用的方式回复，引用的正是窗口发
     * 的那条消息，或者一条没发到 QQ 的回复——它们在 QQ 上不存在，SnowLuma 认不
     * 出这个 ID，所以转发前去掉。
     *
     * @return 是否改动了 [params]
     */
    private fun stripLocalReply(params: JSONObject): Boolean {
        val segments = params.opt("message") as? JSONArray ?: return false
        val kept = JSONArray()
        var changed = false
        for (index in 0 until segments.length()) {
            val segment = segments.optJSONObject(index)
            val referencedId = segment?.takeIf { it.optString("type") == "reply" }?.optJSONObject("data")?.opt("id")
            val record = referencedId?.let(::longOrNull)?.let(::knownRecord)
            if (record != null && record.localOnly) {
                changed = true
            } else {
                kept.put(segments.get(index))
            }
        }
        if (!changed) return false
        params.put("message", kept)
        return true
    }

    /**
     * 分配一个只在本机有意义的消息 ID。
     *
     * 取负数纯粹为了和常见情形（QQ 的序号）区分着看；QQ 消息的 ID 是带符号的
     * 哈希，也可能是负数，所以判断从来不看正负号，只看在不在这张表里。
     */
    private fun newLocalId(): Int {
        var id: Int
        do {
            id = -Random.nextInt(1, Int.MAX_VALUE)
        } while (known.containsKey(id))
        return id
    }

    private fun trimKnown() {
        while (known.size > KNOWN_LIMIT) known.remove(known.keys.first())
    }

    // ── 内部：镜像 ──

    private fun observeDownstream(frame: String, actions: ProxyActions) {
        val event = JSONObject(frame)
        when (event.optString("post_type")) {
            "message" -> {
                if (event.optString("message_type") == "private" && event.optString("user_id") == ownerQq) {
                    val nickname = event.optJSONObject("sender")?.optString("nickname").orEmpty()
                    if (nickname.isNotBlank()) ownerNickname = nickname
                    actions.message = mirrorOwner(event)
                }
            }
            "meta_event" -> {
                if (event.optString("meta_event_type") == "heartbeat") {
                    val status = event.optJSONObject("status")
                    val online = if (status == null || status.isNull("online")) null else status.optBoolean("online")
                    if (online != qqOnline) {
                        qqOnline = online
                        actions.status = status()
                    }
                }
            }
            else -> noteResponse(event, actions)
        }
    }

    /**
     * SnowLuma 对一次发送的回应到了。带上消息 ID 的话，刚镜像的那条回复在 QQ 上
     * 就有了真正的 ID：记下来，并通知界面换掉。
     */
    private fun noteResponse(response: JSONObject, actions: ProxyActions) {
        if (response.isNull("echo")) return
        val localId = pendingSends.remove(echoKey(response.opt("echo"))) ?: return
        if (response.optString("status") != "ok" || response.optInt("retcode") != 0) return
        val realId = longOrNull(response.optJSONObject("data")?.opt("message_id"))?.takeIf { it != 0L } ?: return
        val record = known[localId] ?: return
        val key = intId(realId) ?: return
        known[key] = record.copy(localOnly = false)
        trimKnown()
        // 缓冲里那条也换掉：窗口重新拉取最近消息时拿到的才是新 ID。
        val index = buffer.indexOfFirst { it.messageId == localId.toLong() && it.messageIdIsLocal }
        if (index >= 0) {
            val updated = ArrayList(buffer)
            updated[index] = updated[index].copy(messageId = realId, messageIdIsLocal = false)
            buffer.clear()
            buffer.addAll(updated)
        }
        actions.messageIdUpdate = MessageIdUpdate(localId.toLong(), realId)
    }

    /** 主人在 QQ 里发给 Bot 的私聊。 */
    private fun mirrorOwner(event: JSONObject): ChatMessage {
        val seconds = event.optLong("time")
        val timeMs = if (seconds > 0) seconds * 1000 else System.currentTimeMillis()
        val mirrored = mirrorSegments(event.opt("message"))
        // QQ 上真有这条消息时，ID 用协议端给的那个；否则现分配一个只在本机有意义的。
        val realId = longOrNull(event.opt("message_id"))?.takeIf { it != 0L }?.let(::intId)
        return remember(
            realId ?: newLocalId(),
            KnownMessage(
                role = "owner",
                senderId = ownerQq.toLongOrNull(),
                nickname = ownerNickname.orEmpty(),
                timeSec = timeMs / 1000,
                text = mirrored.text,
                imageCount = mirrored.imageCount,
                quoteId = mirrored.quoteId,
                localOnly = realId == null,
            ),
            timeMs,
            "qq",
            mirrored.images,
        )
    }

    /**
     * Bot 发给主人的消息（能整体解析的帧）。
     *
     * @param echoKey 这次请求的 echo；响应回来时靠它对上是哪一条
     */
    private fun mirrorBot(message: Any?, echoKey: String?): ChatMessage {
        val mirrored = mirrorSegments(message)
        val nowMs = System.currentTimeMillis()
        val id = newLocalId()
        rememberPending(echoKey, id)
        return remember(
            id,
            KnownMessage(
                role = "bot",
                senderId = botQq.trim().toLongOrNull(),
                nickname = "",
                timeSec = nowMs / 1000,
                text = mirrored.text,
                imageCount = mirrored.imageCount,
                quoteId = mirrored.quoteId,
                localOnly = true,
            ),
            nowMs,
            "bot",
            mirrored.images,
        )
    }

    /** 超长帧：文字来自线性扫描，图片来自另一遍只找 `"file":"base64://…"` 的扫描。 */
    private fun mirrorBotBig(skim: FrameSkim, frame: String, echoKey: String?): ChatMessage {
        val saved = saveInlineImages(frame)
        val nowMs = System.currentTimeMillis()
        val id = newLocalId()
        rememberPending(echoKey, id)
        return remember(
            id,
            KnownMessage(
                role = "bot",
                senderId = botQq.trim().toLongOrNull(),
                nickname = "",
                timeSec = nowMs / 1000,
                text = skim.text,
                imageCount = countOccurrences(skim.text, IMAGE_PLACEHOLDER),
                quoteId = skim.quoteId,
                localOnly = true,
            ),
            nowMs,
            "bot",
            saved,
        )
    }

    private fun rememberPending(echoKey: String?, id: Int) {
        if (echoKey == null) return
        pendingSends[echoKey] = id
        while (pendingSends.size > PENDING_LIMIT) pendingSends.remove(pendingSends.keys.first())
    }

    /** 记进消息表和最近的缓冲。 */
    private fun remember(
        id: Int,
        record: KnownMessage,
        timeMs: Long,
        origin: String,
        images: List<ChatImage>,
    ): ChatMessage {
        known[id] = record
        trimKnown()
        val message = ChatMessage(
            seq = nextSeq++,
            role = record.role,
            text = clip(record.text),
            time = timeMs,
            origin = origin,
            images = images,
            // 代理不记得被引用的那条时（比如它在代理启动之前），就不显示引用条。
            quote = record.quoteId?.let(::describeQuote),
            messageId = id.toLong(),
            messageIdIsLocal = record.localOnly,
        )
        buffer.addLast(message)
        while (buffer.size > BUFFER_LIMIT) buffer.removeFirst()
        return message
    }

    /**
     * 把 OneBot 消息段压成窗口里要的东西。
     *
     * 正文里每个图片段的位置留一个 [图片] 占位，能取到图的（本机文件或地址）另记在
     * [Mirrored.images] 里，顺序和占位一致；取不到的只剩占位。
     */
    private fun mirrorSegments(message: Any?): Mirrored {
        val segments = message as? JSONArray ?: return Mirrored("", emptyList(), 0, null)
        val parts = ArrayList<String>(segments.length())
        val images = ArrayList<ChatImage>()
        var imageCount = 0
        var quoteId: Long? = null
        for (index in 0 until segments.length()) {
            val segment = segments.optJSONObject(index) ?: continue
            val data = segment.optJSONObject("data")
            val type = segment.optString("type")
            when (type) {
                "text" -> parts += data?.optString("text").orEmpty()
                "at" -> parts += "@" + data?.optString("qq").orEmpty()
                // 引用段不显示成正文：它只是一条指向别的消息的指针。
                "reply" -> quoteId = quoteId ?: data?.let { longOrNull(it.opt("id")) }
                "image" -> {
                    val file = data?.optString("file").orEmpty()
                    val url = data?.optString("url").orEmpty()
                    val attached = attachImage(file) ?: attachRemote(url.ifEmpty { file })
                    if (attached != null) images += attached
                    imageCount++
                    parts += IMAGE_PLACEHOLDER
                }
                "face" -> parts += "[表情]"
                "record" -> parts += "[语音]"
                "video" -> parts += "[视频]"
                "file" -> parts += "[文件]"
                else -> Unit
            }
        }
        return Mirrored(parts.joinToString("").trim(), images, imageCount, quoteId)
    }

    private fun countOccurrences(text: String, needle: String): Int {
        var count = 0
        var at = text.indexOf(needle)
        while (at >= 0) {
            count++
            at = text.indexOf(needle, at + needle.length)
        }
        return count
    }

    /** 请求里嵌着 base64 的图片：解码、确认是图片、存下来。 */
    private fun attachImage(file: String): ChatImage? {
        if (!file.startsWith(BASE64_PREFIX)) return null
        val contentStart = BASE64_PREFIX.length
        if (tooLarge(file.length - contentStart)) return null
        val bytes = decodeBase64Region(file, contentStart, file.length) ?: return null
        if (sniffImageExtension(bytes) == null) return null
        return images.put(bytes)?.let { ChatImage(it, null) }
    }

    private fun attachRemote(url: String): ChatImage? =
        if (url.startsWith("http://") || url.startsWith("https://")) ChatImage("", url) else null

    private fun tooLarge(base64Length: Int): Boolean = base64Length / 4 * 3 > MAX_MIRRORED_IMAGE_BYTES

    /**
     * 在一帧里找出所有 `"file":"base64://…"`，是图片的存下来。
     *
     * 与消息段的先后顺序、键的排列无关：base64 字符集里没有引号和反斜杠，
     * 值的结尾就是下一个引号。先只解开头几十个字符认格式，语音、视频这些
     * 同样用 base64 传的段就不必整个解一遍。
     */
    private fun saveInlineImages(frame: String): List<ChatImage> {
        val saved = ArrayList<ChatImage>()
        var from = 0
        while (true) {
            val value = findBase64Value(frame, from) ?: break
            val contentEnd = frame.indexOf('"', value.contentStart)
            if (contentEnd < 0) break
            if (isValueOf(frame, value.quote, FILE_KEY) && !tooLarge(contentEnd - value.contentStart)) {
                val head = decodeBase64Region(frame, value.contentStart, minOf(contentEnd, value.contentStart + SNIFF_CHARS))
                val bytes = if (head == null || sniffImageExtension(head) == null) {
                    null
                } else {
                    decodeBase64Region(frame, value.contentStart, contentEnd)
                }
                if (bytes != null) images.put(bytes)?.let { saved += ChatImage(it, null) }
            }
            from = contentEnd + 1
        }
        return saved
    }

    /** 帧里一个 `base64://` 值在 JSON 原文里的位置。 */
    private class Base64Value(val quote: Int, val contentStart: Int)

    /**
     * 帧里 [from] 之后第一个 `base64://` 值；找不到返回 null。
     *
     * 有的 JSON 库把 `/` 写成 `\/`，前缀在帧里就成了 `base:\/\/`，所以不能拿内容的
     * 位置去倒推开头引号在哪，得从头找。
     */
    private fun findBase64Value(frame: String, from: Int): Base64Value? {
        var at = from
        while (true) {
            val prefix = frame.indexOf("base64:", at)
            if (prefix < 0) return null
            var index = prefix + "base64:".length
            var slashes = 0
            while (slashes < 2 && index < frame.length) {
                if (frame[index] == '\\') index++
                if (index >= frame.length || frame[index] != '/') break
                index++
                slashes++
            }
            if (slashes == 2) return Base64Value(prefix - 1, index)
            at = prefix + 1
        }
    }

    /** [value] 是一个字符串的开头引号：它是不是键 [key]（连引号一起写）的值。 */
    private fun isValueOf(frame: String, value: Int, key: String): Boolean {
        var index = value - 1
        while (index >= 0 && frame[index].isWhitespace()) index--
        if (index < 0 || frame[index] != ':') return false
        index--
        while (index >= 0 && frame[index].isWhitespace()) index--
        return index >= key.length && frame.startsWith(key, index - key.length + 1)
    }

    private fun skipSpace(frame: String, from: Int): Int {
        var index = from
        while (index < frame.length && frame[index].isWhitespace()) index++
        return index
    }

    /** 跳过空白后 [frame] 在 [from] 处以 [text] 开头的话，返回它之后的位置；否则 -1。 */
    private fun after(frame: String, from: Int, text: String): Int {
        val index = skipSpace(frame, from)
        return if (frame.startsWith(text, index)) index + text.length else -1
    }

    /**
     * 超长帧里的引用段：`"type":"reply","data":{"id":…}`。
     *
     * 只认这一种写法（适配器就是这么发的）。认不出就当没有引用：这一帧照常
     * 转发，窗口里只是少显示一条引用。不并进下面的配对逻辑，是因为别的段也带
     * `id` 键（比如表情），混在一起会张冠李戴。
     */
    private fun skimReplyId(frame: String): Long? {
        var from = 0
        while (true) {
            val at = frame.indexOf(REPLY_TYPE, from)
            if (at < 0) return null
            from = at + REPLY_TYPE.length
            if (!isValueOf(frame, at, TYPE_KEY)) continue
            var index = after(frame, from, ",")
            for (expected in listOf("\"data\"", ":", "{", "\"id\"", ":")) {
                index = after(frame, index, expected)
                if (index < 0) break
            }
            if (index < 0) continue
            index = skipSpace(frame, index)
            if (index < frame.length && frame[index] == '"') {
                val end = skipJsonString(frame, index)
                if (end < 0) return null
                return longOrNull(decodeJsonString(frame.substring(index, end)))
            }
            var stop = index
            while (stop < frame.length && frame[stop] != ',' && frame[stop] != '}' && !frame[stop].isWhitespace()) stop++
            return longOrNull(frame.substring(index, stop))
        }
    }

    /** 整数（JSON 数或写着数字的字符串）→ Long；不是整数返回 null。 */
    private fun longOrNull(value: Any?): Long? = when (value) {
        is Number -> value.toLong().takeIf { it.toDouble() == value.toDouble() }
        is String -> value.trim().toLongOrNull()
        else -> null
    }

    /** 32 位以内的消息 ID → Int；越界返回 null。 */
    private fun intId(value: Long): Int? = if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) null else value.toInt()

    /** echo 的规范形态：两边（请求和响应）解析后都变成同一个字符串。 */
    private fun echoKey(value: Any?): String = value?.toString().orEmpty()

    /** 超长帧里 echo 的原文（带引号的字面量或裸值） → 规范形态。 */
    private fun literalEchoKey(literal: String?): String? = literal?.let {
        try {
            echoKey(JSONObject("{\"e\":$it}").opt("e"))
        } catch (_: JSONException) {
            it
        }
    }

    /** 窗口里最多显示这么长的消息，再长的截断：全文在 Bot 的历史和 QQ 里。 */
    private fun clip(text: String): String {
        if (text.length <= MAX_MIRRORED_CHARS) return text
        // 别把一个 emoji（两个 UTF-16 单元）从中间切开。
        val keep = if (Character.isHighSurrogate(text[MAX_MIRRORED_CHARS - 1])) MAX_MIRRORED_CHARS - 1 else MAX_MIRRORED_CHARS
        return text.take(keep) + "…（内容过长，已截断）"
    }

    /** 留下换行、制表、回车，其余控制字符换成空格。 */
    private fun sanitize(text: String): String = buildString(text.length) {
        for (ch in text) {
            append(
                when {
                    ch == '\n' || ch == '\t' || ch == '\r' -> ch
                    ch.code < 0x20 || ch.code == 0x7f -> ' '
                    else -> ch
                },
            )
        }
    }

    /**
     * 没有 SnowLuma 时对一帧请求的回应。
     *
     * 发给主人的私聊回成功：这条消息已经出现在聊天窗口里了。回失败的话，
     * Bot 会认为没发出去，不把它写进自己的聊天历史，多轮对话就接不上。
     * 其余请求（查资料、发群消息……）没有任何人收到，照实回失败。
     *
     * [localId] 是刚镜像那条消息的 ID：Bot 记下的和窗口里显示的是同一个。
     */
    private fun respond(delivered: Boolean, echo: Any?, localId: Int?): String = if (delivered) {
        JSONObject()
            .put("status", "ok")
            .put("retcode", 0)
            .put("data", JSONObject().put("message_id", localId ?: newLocalId()))
            .put("echo", echo)
            .toString()
    } else {
        failureResponse(echo)
    }

    /** 同上，[echo] 是 JSON 原文里的一个字面量（还没解码）。 */
    private fun respondRaw(delivered: Boolean, echo: String, localId: Int?): String = if (delivered) {
        "{\"status\":\"ok\",\"retcode\":0,\"data\":{\"message_id\":${localId ?: newLocalId()}},\"echo\":$echo}"
    } else {
        "{\"status\":\"failed\",\"retcode\":$RETCODE_NO_CLIENT,\"wording\":\"no protocol client connected\",\"data\":null,\"echo\":$echo}"
    }

    private fun failureResponse(echo: Any?): String = JSONObject()
        .put("status", "failed")
        .put("retcode", RETCODE_NO_CLIENT)
        .put("wording", "no protocol client connected")
        .put("data", JSONObject.NULL)
        .put("echo", echo)
        .toString()

    private fun isSendToOwner(action: String, params: JSONObject): Boolean =
        action == ACTION_PRIVATE && params.optString("user_id") == ownerQq

    // ── 内部：base64 与图片格式 ──

    /**
     * 解码帧里的一段 base64（[start] 到 [end]，不含两侧引号）。
     *
     * 一个字符一个字符地走，不整段拷贝：几 MB 的 base64 再拷一份只是白白占内存。
     * 先数一遍再按实际大小分配，解出来的字节只占一份。JSON 里 "/" 可以写成 "\/"，
     * 遇到就还原；别的转义只会出现在认错了位置的时候，这时返回 null。
     */
    private fun decodeBase64Region(frame: String, start: Int, end: Int): ByteArray? {
        var chars = 0
        var index = start
        while (index < end) {
            val ch = frame[index]
            if (ch == '\\') {
                if (index + 1 >= end || frame[index + 1] != '/') return null
                chars++
                index += 2
            } else {
                if (ch != '=' && base64Value(ch) < 0) return null
                if (ch != '=') chars++
                index++
            }
        }
        val out = ByteArray(chars / 4 * 3 + when (chars % 4) {
            2 -> 1
            3 -> 2
            else -> 0
        })
        var position = 0
        var accumulator = 0
        var bits = 0
        index = start
        while (index < end) {
            var ch = frame[index++]
            if (ch == '\\') ch = frame[index++]
            // 填充只在末尾出现；剩下的不足 8 位，本来也要丢掉。
            if (ch == '=') continue
            accumulator = accumulator shl 6 or base64Value(ch)
            bits += 6
            if (bits >= 8) {
                bits -= 8
                out[position++] = (accumulator ushr bits and 0xff).toByte()
            }
        }
        return out
    }

    private fun base64Value(ch: Char): Int = when (ch) {
        in 'A'..'Z' -> ch - 'A'
        in 'a'..'z' -> ch - 'a' + 26
        in '0'..'9' -> ch - '0' + 52
        '+' -> 62
        '/' -> 63
        else -> -1
    }

    // ── 超长帧的线性扫描 ──

    /** 超长帧里代理关心的几样东西。 */
    private class FrameSkim(
        val action: String,
        val userId: String?,
        val text: String,
        /** 被引用消息的 ID；帧里没有引用段时为 null。 */
        val quoteId: Long?,
        /** JSON 原文里的 echo 字面量；找不到时为 null。 */
        val echoLiteral: String?,
    ) {
        fun toOwner(ownerQq: String): Boolean =
            action == ACTION_PRIVATE && userId == ownerQq
    }

    /** 消息段的 data 里代理关心的值：文字段的正文，或艾特段的 QQ 号。 */
    private class SkimData(
        /** 值在帧里的起止位置（字符串的话含两侧引号）。 */
        val valueStart: Int,
        val end: Int,
        val isString: Boolean,
        /** 已经解码的值；太长的字符串先不解码，用到时只解开头一段。 */
        val plain: String?,
    )

    private class Mirrored(
        val text: String,
        /** 取得到的图，顺序和正文里的 [图片] 占位一致。 */
        val images: List<ChatImage>,
        /** 一共几个图片段（含取不到图的）。 */
        val imageCount: Int,
        val quoteId: Long?,
    )

    /** 代理见过的的一条消息。 */
    private data class KnownMessage(
        val role: String,
        val senderId: Long?,
        val nickname: String,
        /** epoch 秒。 */
        val timeSec: Long,
        val text: String,
        /** 带了几个图片段。 */
        val imageCount: Int,
        /** 它引用了谁。 */
        val quoteId: Long?,
        /** 这个 ID 只在本机有意义：QQ 上没有这条消息。 */
        val localOnly: Boolean,
    )

    /**
     * 不解析、只线性扫一遍超长帧，取出动作、目标、消息里的文字、引用和 echo。
     *
     * 整体解析一帧几十 MB 的 JSON 会卡界面、占内存。这里只从头到尾走一遍：
     * 遇到字符串就按转义规则整段跳过，所以没被转义的引号只会出现在字符串的
     * 两头，看它后面跟不跟冒号就知道是键还是值。没有回溯也没有递归，内容再长
     * 也不会失控（正则在这里不行：Java 的正则在长文本上要么回溯失控，要么
     * 递归到栈溢出）。
     *
     * 这个方法在库的读线程上跑，抛出去的异常没有人接，那条连接就废了。所以
     * 认不出来就返回 null（那一帧照常原样转发），不能出错。
     *
     * @return 不是带 echo 的请求时返回 null
     */
    private fun skimBigFrame(frame: String): FrameSkim? {
        var action: String? = null
        var userId: String? = null
        var echo: String? = null
        val parts = ArrayList<String>()
        // 同一个消息段里 type 和 data 谁在前都有可能，所以两头各留一个等着配对。
        var typeEnd = -1
        var typeValue = ""
        var pendingData: SkimData? = null

        var i = 0
        while (i < frame.length) {
            val quote = frame.indexOf('"', i)
            if (quote < 0) break
            val end = skipJsonString(frame, quote)
            if (end < 0) return null
            var j = end
            while (j < frame.length && frame[j].isWhitespace()) j++
            if (j >= frame.length || frame[j] != ':') {
                // 后面没有冒号：它不是键，是数组里一个光秃秃的字符串值。
                i = end
                continue
            }
            j++
            while (j < frame.length && frame[j].isWhitespace()) j++
            val key = when {
                frame.startsWith("\"type\"", quote) -> "type"
                frame.startsWith("\"text\"", quote) -> "text"
                frame.startsWith("\"qq\"", quote) -> "qq"
                frame.startsWith("\"action\"", quote) -> "action"
                frame.startsWith("\"user_id\"", quote) -> "user_id"
                frame.startsWith("\"echo\"", quote) -> "echo"
                else -> ""
            }
            if (key.isEmpty()) {
                i = end
                continue
            }
            val isString = j < frame.length && frame[j] == '"'
            val valueEnd: Int
            var plain: String? = null
            if (isString) {
                valueEnd = skipJsonString(frame, j)
                if (valueEnd < 0) return null
                if (valueEnd - j <= 2 * MAX_MIRRORED_CHARS + 16) plain = decodeJsonString(frame.substring(j, valueEnd))
            } else {
                var k = j
                while (k < frame.length && frame[k] != ',' && frame[k] != '}' && frame[k] != ']' && !frame[k].isWhitespace()) k++
                valueEnd = k
                plain = frame.substring(j, k)
            }
            val data = SkimData(j, valueEnd, isString, plain)
            when (key) {
                "action" -> if (action == null && isString) action = plain
                "user_id" -> if (userId == null) userId = plain
                "echo" -> echo = if (isString) frame.substring(j, valueEnd) else plain
                "type" -> {
                    val type = if (isString) plain.orEmpty() else ""
                    val waiting = pendingData
                    if (waiting != null && waiting.end < quote && gapIs(frame, waiting.end, quote, "},")) {
                        // data 排在 type 前面的消息段：两者之间只隔着 },
                        renderSegment(frame, type, waiting, parts)
                        pendingData = null
                    } else if (type == "text" || type == "at") {
                        // 这几种段的 data 里有要用的东西，等它跟上来
                        typeEnd = valueEnd
                        typeValue = type
                    } else {
                        parts += placeholder(type)
                    }
                }
                "text", "qq" -> {
                    val wanted = if (key == "text") "text" else "at"
                    if (typeValue == wanted && typeEnd >= 0 && typeEnd < quote && gapIs(frame, typeEnd, quote, ",\"data\":{")) {
                        // type 排在 data 前面的消息段：两者之间只隔着 ,"data":{
                        renderSegment(frame, typeValue, data, parts)
                        typeEnd = -1
                    } else {
                        pendingData = data
                    }
                }
            }
            i = valueEnd
        }
        val found = echo ?: return null
        return FrameSkim(action.orEmpty(), userId, parts.joinToString("").trim(), skimReplyId(frame), found)
    }

    /** 从 [quote] 处的引号起跳过一个 JSON 字符串，返回结束引号之后的位置。 */
    private fun skipJsonString(frame: String, quote: Int): Int {
        var i = quote + 1
        while (i < frame.length) {
            when (frame[i]) {
                '\\' -> i += 2
                '"' -> return i + 1
                else -> i++
            }
        }
        return -1
    }

    /** [from] 到 [to] 之间去掉空白后，是不是恰好就是 [expected] 这几个字符。 */
    private fun gapIs(frame: String, from: Int, to: Int, expected: String): Boolean {
        var seen = 0
        for (k in from until to) {
            val ch = frame[k]
            if (ch.isWhitespace()) continue
            if (seen == expected.length || expected[seen] != ch) return false
            seen++
        }
        return seen == expected.length
    }

    /** 一个消息段在窗口里显示成什么。 */
    private fun renderSegment(frame: String, type: String, data: SkimData, parts: MutableList<String>) {
        when {
            type == "text" && data.isString ->
                parts += data.plain ?: decodeTextPrefix(frame, data.valueStart + 1, data.end - 1)
            type == "at" -> parts += "@" + data.plain.orEmpty()
            else -> parts += placeholder(type)
        }
    }

    private fun placeholder(type: String): String = when (type) {
        // 引用段不显示：它只是一条指向别的消息的指针。
        "reply" -> ""
        "image" -> IMAGE_PLACEHOLDER
        "face" -> "[表情]"
        "record" -> "[语音]"
        "video" -> "[视频]"
        "file" -> "[文件]"
        else -> ""
    }

    /**
     * 解码一段很长的文字的开头。反正显示时要截断，没必要为后面几十万字建对象。
     * [contentStart] 是第一个字符的位置，[contentEnd] 是结束引号的位置。
     */
    private fun decodeTextPrefix(frame: String, contentStart: Int, contentEnd: Int): String {
        var cut = minOf(contentEnd, contentStart + 2 * MAX_MIRRORED_CHARS + 16)
        if (cut < contentEnd) {
            // 别把一个转义序列或一个 emoji（两个 UTF-16 单元）从中间切开。
            var backslashes = 0
            while (cut - backslashes > contentStart && frame[cut - backslashes - 1] == '\\') backslashes++
            if (backslashes % 2 == 1) cut--
            if (cut > contentStart && Character.isHighSurrogate(frame[cut - 1])) cut--
        }
        return decodeJsonString(frame.substring(contentStart - 1, cut) + "\"")
    }

    /** 把 JSON 原文里的一个字符串字面量（带引号）解码成文本。 */
    private fun decodeJsonString(literal: String): String = try {
        JSONObject("{\"t\":$literal}").optString("t")
    } catch (_: JSONException) {
        ""
    }

    private companion object {
        const val ACTION_PRIVATE = "send_private_msg"
        const val ACTION_GET_MSG = "get_msg"
        const val RETCODE_NO_CLIENT = 1400
        /** 超过这个长度的帧不做整体解析（多半带图片等媒体），只轻量扫一遍。 */
        const val PARSE_LIMIT = 256 * 1024
        const val BUFFER_LIMIT = 300
        /** 消息表最多记这么多条；被挤出去的旧消息，界面再引用时会带着摘要回来重新登记。 */
        const val KNOWN_LIMIT = 1000
        const val PENDING_LIMIT = 500
        const val MAX_INJECT_CHARS = 8000
        const val MAX_SEND_IMAGES = 4
        const val MAX_MIRRORED_CHARS = 4000
        /** 镜像进窗口的图片最大这么多；再大的只显示占位。 */
        const val MAX_MIRRORED_IMAGE_BYTES = 20 * 1024 * 1024
        /** 认图片格式时先解码这么多个 base64 字符（24 字节）。 */
        const val SNIFF_CHARS = 32
        const val IMAGE_PLACEHOLDER = "[图片]"
        const val BASE64_PREFIX = "base64://"
        const val FILE_KEY = "\"file\""
        const val TYPE_KEY = "\"type\""
        const val REPLY_TYPE = "\"reply\""
        const val FALLBACK_OWNER_NICKNAME = "主人"
        val ROLES = setOf("owner", "bot")
    }
}

/** 聊天图片目录里的文件名：随机串加扩展名。它也是取图地址里唯一的凭据，别放宽。 */
internal fun isChatImageName(name: String): Boolean = CHAT_IMAGE_NAME.matches(name)

private val CHAT_IMAGE_NAME = Regex("[A-Za-z0-9_-]{1,80}\\.(jpg|jpeg|png|gif|webp)")
