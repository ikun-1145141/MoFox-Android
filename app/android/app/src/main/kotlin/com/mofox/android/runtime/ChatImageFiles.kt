package com.mofox.android.runtime

import android.util.Log
import java.io.BufferedInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.net.SocketTimeoutException
import java.util.UUID

private const val IMAGE_TAG = "OnebotProxy"

/**
 * 聊天图片在磁盘上的仓库：一个实例一个目录（应用私有目录下的 chat/img/<实例ID>/）。
 *
 * [put] 在库的读线程上调用，写大图要一点时间；[urlFor] 在主线程上调用，所以它不拿锁：
 * 文件先写完再改名，一个名字只在文件完整之后才出现。
 */
internal class DiskImageStore(private val dir: File, private val server: ChatImageServer) : ChatImageStore {

    @Synchronized
    override fun put(bytes: ByteArray): String? = writeChatImage(dir, bytes)

    override fun urlFor(name: String): String? {
        val port = server.port
        if (port <= 0 || !isChatImageName(name) || !File(dir, name).isFile) return null
        return "http://127.0.0.1:$port${ChatImageServer.PATH_PREFIX}$name"
    }
}

/**
 * 把一张图写进聊天图片目录，返回文件名；写不了返回 null。
 *
 * Bot 发来的图和用户选好要发的图都从这里落盘。先写临时文件再改名：名字只在文件
 * 完整之后才出现，别处拿着名字去用（取图、显示）时不会读到半张图。
 */
internal fun writeChatImage(dir: File, bytes: ByteArray): String? {
    val extension = sniffImageExtension(bytes) ?: return null
    val name = "${UUID.randomUUID().toString().replace("-", "")}.$extension"
    val temp = File(dir, "$name.part")
    return try {
        dir.mkdirs()
        temp.writeBytes(bytes)
        if (temp.renameTo(File(dir, name))) name else null
    } catch (e: IOException) {
        Log.w(IMAGE_TAG, "存聊天图片失败", e)
        null
    } finally {
        temp.delete()
    }
}

/**
 * 给 Bot 取图片用的小 HTTP 服务：只监听回环地址，只认 `GET /i/<文件名>`，只读一个目录。
 *
 * Bot 的适配器只会用 HTTP 取图，而窗口发出去的图片都在本机，所以由这里代发。
 * 随 Bot 启停；端口由系统分配。文件名里有随机串，本身也是这个地址唯一的凭据。
 *
 * 不用任何 HTTP 库：请求只有一种形状，自己写比引入一个依赖更小、更可控。
 */
internal class ChatImageServer(private val dir: File) {
    /** 监听起来之后是端口号；没起来是 -1。 */
    @Volatile
    var port: Int = -1
        private set

    private var listener: ServerSocket? = null

    /** @return 是否监听起来 */
    fun start(): Boolean {
        return try {
            val socket = ServerSocket()
            socket.reuseAddress = true
            socket.bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), BACKLOG)
            port = socket.localPort
            listener = socket
            Thread({ acceptLoop(socket) }, "OnebotProxy-image").start()
            true
        } catch (e: IOException) {
            Log.w(IMAGE_TAG, "聊天图片服务没有启动", e)
            listener = null
            port = -1
            false
        }
    }

    fun stop() {
        val socket = listener ?: return
        listener = null
        port = -1
        try {
            socket.close()
        } catch (e: IOException) {
            Log.w(IMAGE_TAG, "关闭聊天图片服务失败", e)
        }
    }

    private fun acceptLoop(socket: ServerSocket) {
        while (true) {
            val client = try {
                socket.accept()
            } catch (_: SocketException) {
                // 监听被关掉了。
                return
            } catch (e: IOException) {
                Log.w(IMAGE_TAG, "聊天图片服务接受连接失败", e)
                try {
                    Thread.sleep(RETRY_DELAY_MS)
                } catch (_: InterruptedException) {
                    return
                }
                continue
            }
            Thread({ serve(client) }, "OnebotProxy-image").start()
        }
    }

    private fun serve(client: Socket) {
        try {
            client.use { socket ->
                socket.soTimeout = REQUEST_TIMEOUT_MS
                val input = BufferedInputStream(socket.getInputStream(), 4096)
                val output = socket.getOutputStream()
                val requestLine = readLine(input)
                // 把请求头读完再回话。客户端还在往一条已经被关掉的连接上写的话，
                // 看到的是"连接被重置"，而不是我们给它的回应。
                drainHeaders(input)
                if (requestLine != null) respond(output, requestLine)
            }
        } catch (_: SocketTimeoutException) {
        } catch (_: IOException) {
            // 客户端中途断开，或者文件刚好被清掉了。不值得记。
        }
    }

    private fun respond(output: OutputStream, requestLine: String) {
        val parts = requestLine.split(' ')
        if (parts.size != 3 || !parts[2].startsWith("HTTP/1.")) {
            reply(output, 400, "Bad Request")
            return
        }
        if (parts[0] != "GET" && parts[0] != "HEAD") {
            reply(output, 405, "Method Not Allowed")
            return
        }
        val file = lookup(parts[1])
        if (file == null) {
            reply(output, 404, "Not Found")
            return
        }
        val head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: ${contentType(file.name)}\r\n" +
            "Content-Length: ${file.length()}\r\n" +
            "Connection: close\r\n" +
            "\r\n"
        output.write(head.toByteArray(Charsets.ISO_8859_1))
        if (parts[0] == "GET") file.inputStream().use { it.copyTo(output, COPY_BUFFER_BYTES) }
        output.flush()
    }

    /** 路径 → 目录里的文件。只认 `/i/<文件名>`，文件名不许带路径。 */
    private fun lookup(path: String): File? {
        if (!path.startsWith(PATH_PREFIX)) return null
        val name = path.removePrefix(PATH_PREFIX)
        if (!isChatImageName(name)) return null
        val file = File(dir, name)
        return if (file.isFile) file else null
    }

    private fun contentType(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "png" -> "image/png"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        else -> "application/octet-stream"
    }

    private fun reply(output: OutputStream, code: Int, reason: String) {
        val body = reason.toByteArray(Charsets.ISO_8859_1)
        output.write(
            ("HTTP/1.1 $code $reason\r\nContent-Type: text/plain\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n")
                .toByteArray(Charsets.ISO_8859_1),
        )
        output.write(body)
        output.flush()
    }

    /** 读一行，去掉结尾的 CR LF。连接断了返回 null。 */
    private fun readLine(input: InputStream): String? {
        val line = StringBuilder(80)
        while (line.length < MAX_LINE_BYTES) {
            val b = input.read()
            if (b < 0) return if (line.isEmpty()) null else line.toString()
            if (b == '\n'.code) return line.toString()
            if (b != '\r'.code) line.append(b.toChar())
        }
        return line.toString()
    }

    private fun drainHeaders(input: InputStream) {
        var total = 0
        while (total < MAX_HEADER_BYTES) {
            val line = readLine(input) ?: return
            if (line.isEmpty()) return
            total += line.length
        }
    }

    companion object {
        const val PATH_PREFIX = "/i/"

        private const val BACKLOG = 8
        private const val REQUEST_TIMEOUT_MS = 10_000
        private const val RETRY_DELAY_MS = 200L
        private const val MAX_LINE_BYTES = 8 * 1024
        private const val MAX_HEADER_BYTES = 32 * 1024
        private const val COPY_BUFFER_BYTES = 64 * 1024
    }
}
