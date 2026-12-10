package com.mofox.android.runtime

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 给 Bot 取图的小 HTTP 服务，和图片在磁盘上的仓库。
 *
 * 请求按普通 HTTP 客户端的样子发（Bot 适配器用的是 httpx），回应按字面读。
 */
class ChatImageServerTest {
    private lateinit var dir: File
    private lateinit var server: ChatImageServer

    @Before
    fun setUp() {
        dir = Files.createTempDirectory("mofox-chat-images").toFile()
        server = ChatImageServer(dir)
        assertTrue("测试用的图片服务没能启动", server.start())
    }

    @After
    fun tearDown() {
        server.stop()
        dir.deleteRecursively()
    }

    @Test
    fun `GET 图片，文件原样给人`() {
        val png = writeFile("a.png", pngBytes(300 * 1024))

        val response = request("GET", "/i/a.png")

        assertEquals("HTTP/1.1 200 OK", response.status)
        assertEquals("image/png", response.headers["content-type"])
        assertEquals(png.size.toString(), response.headers["content-length"])
        assertArrayEquals(png, response.body)
    }

    @Test
    fun `四种格式各有各的类型`() {
        writeFile("one.jpg", byteArrayOf(0xff.toByte(), 0xd8.toByte(), 0xff.toByte(), 0xe0.toByte(), 1, 2, 3))
        writeFile("one.jpeg", byteArrayOf(0xff.toByte(), 0xd8.toByte()))
        writeFile("one.gif", byteArrayOf(0x47, 0x49, 0x46, 0x38, 0x39, 0x61))
        writeFile("one.webp", byteArrayOf(0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50))

        assertEquals("image/jpeg", request("GET", "/i/one.jpg").headers["content-type"])
        assertEquals("image/jpeg", request("GET", "/i/one.jpeg").headers["content-type"])
        assertEquals("image/gif", request("GET", "/i/one.gif").headers["content-type"])
        assertEquals("image/webp", request("GET", "/i/one.webp").headers["content-type"])
    }

    @Test
    fun `目录里没有的、名字不规矩的都不给`() {
        writeFile("a.png", pngBytes(64))
        // 目录外面的一个文件，想用 .. 够出来。
        val outside = File(dir.parentFile, "mofox-outside-${System.nanoTime()}.png")
        outside.writeBytes(pngBytes(16))
        // 目录里一个不是图片的文件。
        writeFile("notes.txt", "私人的东西".toByteArray())
        // 名字里带路径分隔符的文件（真建得出来的话）。
        runCatching { File(dir, "sub/b.png").apply { parentFile!!.mkdirs() }.writeBytes(pngBytes(16)) }

        try {
            for (path in listOf("/i/missing.png", "/i/../${outside.name}", "/i/sub/b.png", "/a.png", "/i/a.png?x=1", "/i/notes.txt", "/", "/i/", "/i/a")) {
                assertEquals("[$path] 不该给", "HTTP/1.1 404 Not Found", request("GET", path).status)
            }
        } finally {
            outside.delete()
        }
    }

    @Test
    fun `只认 GET 和 HEAD`() {
        val png = writeFile("a.png", pngBytes(64))

        assertEquals("HTTP/1.1 405 Method Not Allowed", request("POST", "/i/a.png").status)
        assertEquals("HTTP/1.1 405 Method Not Allowed", request("DELETE", "/i/a.png").status)
        val head = request("HEAD", "/i/a.png")
        assertEquals("HTTP/1.1 200 OK", head.status)
        assertEquals(png.size.toString(), head.headers["content-length"])
        assertEquals(0, head.body.size)
    }

    @Test
    fun `认不出的请求行回 400，连接不会被挂着`() {
        assertEquals("HTTP/1.1 400 Bad Request", raw("GET /i/a.png\r\n\r\n"))
        assertEquals("HTTP/1.1 400 Bad Request", raw("随便说点什么\r\n\r\n"))
        assertEquals("HTTP/1.1 400 Bad Request", raw("GET /i/a.png SPAM/1.0\r\n\r\n"))
    }

    @Test
    fun `连上了什么都不说就断开，服务照常`() {
        Socket().use { socket ->
            socket.connect(InetSocketAddress("127.0.0.1", server.port), 5_000)
            // 什么也不发。关掉的时候服务那一头会读到文件尾。
        }
        writeFile("a.png", pngBytes(64))

        assertEquals("HTTP/1.1 200 OK", request("GET", "/i/a.png").status)
    }

    @Test
    fun `停掉之后不再监听`() {
        val port = server.port
        assertTrue(port > 0)
        assertTrue(canConnect(port))

        server.stop()

        assertEquals(-1, server.port)
        assertFalse(canConnect(port))
    }

    // ── 磁盘上的仓库 ──

    @Test
    fun `存进去的图用随机文件名，取图地址指向服务`() {
        val store = DiskImageStore(dir, server)
        val png = pngBytes(64)

        val name = store.put(png)!!

        assertTrue(name, isChatImageName(name))
        assertEquals("png", name.substringAfter('.'))
        assertArrayEquals(png, File(dir, name).readBytes())
        assertEquals("http://127.0.0.1:${server.port}/i/$name", store.urlFor(name))
        // 用这个地址真的取得回来。
        assertArrayEquals(png, request("GET", "/i/$name").body)
        // 没有的是不给地址的。
        assertNull(store.urlFor("nope.png"))
        assertNull(store.urlFor("../$name"))
        assertNull(store.urlFor(""))
    }

    @Test
    fun `服务停了就取不到地址`() {
        val store = DiskImageStore(dir, server)
        val name = store.put(pngBytes(64))!!

        server.stop()

        assertNull(store.urlFor(name))
    }

    @Test
    fun `认不出格式的数据不存`() {
        val store = DiskImageStore(dir, server)

        assertNull(store.put(ByteArray(10)))
        assertNull(store.put("这不是图片".toByteArray()))
        assertEquals(listOf<String>(), dir.list()?.toList())
    }

    @Test
    fun `目录还不存在时自己建`() {
        val nested = File(dir, "chat/img/inst-1")
        val store = DiskImageStore(nested, server)

        val name = store.put(pngBytes(64))

        assertTrue(File(nested, name!!).isFile)
    }

    @Test
    fun `同时存很多张，名字不撞车`() {
        val store = DiskImageStore(dir, server)
        val threads = 16
        val ready = CountDownLatch(threads)
        val go = CountDownLatch(1)
        val names = java.util.Collections.synchronizedList(ArrayList<String>())

        repeat(threads) { index ->
            Thread {
                ready.countDown()
                go.await()
                repeat(5) { store.put(pngBytes(1024 + index + it))?.let(names::add) }
            }.start()
        }
        ready.await(5, TimeUnit.SECONDS)
        go.countDown()
        assertTrue("等所有线程存完", await { names.size == threads * 5 })

        assertEquals(threads * 5, names.distinct().size)
        assertEquals(threads * 5, dir.listFiles()!!.count { it.name.endsWith(".png") })
        assertEquals("不留临时文件", 0, dir.listFiles()!!.count { it.name.endsWith(".part") })
    }

    @Test
    fun `取图地址里只有随机串`() {
        val first = DiskImageStore(dir, server).put(pngBytes(64))!!
        val second = DiskImageStore(dir, server).put(pngBytes(64))!!

        assertNotEquals(first, second)
        // 32 位十六进制的随机串，加上扩展名。
        assertTrue(first, Regex("[0-9a-f]{32}\\.png").matches(first))
    }

    // ── 工具 ──

    private class Response(val status: String, val headers: Map<String, String>, val body: ByteArray)

    /** 一张 PNG：文件头加一段零。 */
    private fun pngBytes(size: Int): ByteArray = ByteArray(size).also { bytes ->
        byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a).copyInto(bytes)
    }

    private fun writeFile(name: String, bytes: ByteArray): ByteArray {
        File(dir, name).writeBytes(bytes)
        return bytes
    }

    /**
     * 照 httpx 的样子发一个请求。请求行和请求头分成两次写：确认服务会把请求头
     * 读完再回话，而不是读到请求行就关连接。
     */
    private fun request(method: String, path: String, port: Int = server.port): Response = Socket().use { socket ->
        socket.connect(InetSocketAddress("127.0.0.1", port), 5_000)
        socket.soTimeout = 5_000
        val output = socket.getOutputStream()
        val host = "127.0.0.1:$port"
        output.write("$method $path HTTP/1.1\r\nhost: $host\r\nuser-agent: python-httpx/0.27.0\r\n".toByteArray(Charsets.ISO_8859_1))
        output.flush()
        output.write("accept: */*\r\naccept-encoding: gzip, deflate\r\nconnection: keep-alive\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
        output.flush()
        val input = socket.getInputStream()
        val status = readLine(input) ?: error("服务没有回话")
        val headers = LinkedHashMap<String, String>()
        while (true) {
            val line = readLine(input) ?: break
            if (line.isEmpty()) break
            headers[line.substringBefore(':').lowercase()] = line.substringAfter(':').trim()
        }
        Response(status, headers, input.readBytes())
    }

    /** 原样发一段文字，只读回状态行。 */
    private fun raw(text: String): String = Socket().use { socket ->
        socket.connect(InetSocketAddress("127.0.0.1", server.port), 5_000)
        socket.soTimeout = 5_000
        socket.getOutputStream().apply {
            write(text.toByteArray(Charsets.ISO_8859_1))
            flush()
        }
        readLine(socket.getInputStream()) ?: error("服务没有回话")
    }

    private fun readLine(input: InputStream): String? {
        val line = StringBuilder()
        while (true) {
            val b = input.read()
            if (b < 0) return if (line.isEmpty()) null else line.toString()
            if (b == '\n'.code) return line.toString()
            if (b != '\r'.code) line.append(b.toChar())
        }
    }

    private fun canConnect(port: Int): Boolean = try {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 800) }
        true
    } catch (_: IOException) {
        false
    }

    private fun await(condition: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + 5_000
        while (System.currentTimeMillis() < deadline) {
            if (condition()) return true
            Thread.sleep(20)
        }
        return condition()
    }
}
