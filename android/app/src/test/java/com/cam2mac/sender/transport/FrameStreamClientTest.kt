package com.cam2mac.sender.transport

import com.cam2mac.sender.pairing.PairingHello
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import tech.kwik.core.QuicStream
import java.net.InetSocketAddress
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class FrameStreamClientTest {
    private val mac = TestIdentity()
    private val receiver = QuicTestReceiver(mac)
    private val clientID = UUID.randomUUID()
    private val secret = ByteArray(32) { 7 }
    private var client: FrameStreamClient? = null

    @After
    fun tearDown() {
        client?.close()
        receiver.close()
    }

    private fun makeClient(
        fingerprint: ByteArray = mac.fingerprint,
        hello: () -> PairingHello = { PairingHello.hello(clientID, secret) },
        onAccepted: (PairingHello) -> Unit = {},
        onControlMessage: (ControlMessage) -> Unit = {},
        candidates: () -> Sequence<InetSocketAddress> = { sequenceOf(receiver.address) },
    ) = FrameStreamClient(
        candidates = candidates,
        trust = PinnedTrust(fingerprint),
        hello = hello,
        onAccepted = onAccepted,
        onControlMessage = onControlMessage,
    ).also { client = it }

    /** Accepts the next connection, answers its hello with ok and waits until the client is connected. */
    private fun acceptConnected(streamClient: FrameStreamClient): QuicStream {
        val control = receiver.accept().control()
        control.readHello()
        control.reply("""{"ok":true}""")
        runBlocking { withTimeout(5_000) { streamClient.status.first { it == StreamStatus.Streaming } } }
        return control
    }

    /** The next control message the client sent, skipping pings unless [includePings]. */
    private fun QuicStream.readMessage(includePings: Boolean = false): ControlMessage {
        while (true) {
            val message = checkNotNull(ControlMessage.decode(FramePacket.read(inputStream, ControlMessage.MAXIMUM_ENCODED_SIZE)))
            if (includePings || message != ControlMessage.Ping) return message
        }
    }

    private fun QuicStream.readHello(): JsonObject {
        val payload = FramePacket.read(inputStream, 4096)
        return Json.parseToJsonElement(payload.toString(Charsets.UTF_8)).jsonObject
    }

    private fun QuicStream.reply(payload: ByteArray) {
        FramePacket.write(outputStream, payload)
        outputStream.flush()
    }

    private fun QuicStream.reply(json: String) = reply(json.toByteArray())

    @Test
    fun exchangesControlMessagesAfterHello() {
        val received = LinkedBlockingQueue<ControlMessage>()
        val streamClient = makeClient(onControlMessage = received::put)
        streamClient.start()

        val control = receiver.accept().control()
        val hello = control.readHello()
        assertEquals("hello", hello["type"]?.jsonPrimitive?.content)
        assertEquals(clientID.toString().uppercase(), hello["clientID"]?.jsonPrimitive?.content)
        assertEquals(4, hello["v"]?.jsonPrimitive?.content?.toInt())
        control.reply("""{"ok":true}""")
        runBlocking { withTimeout(5_000) { streamClient.status.first { it == StreamStatus.Streaming } } }

        val offer = ControlMessage.Offer("v=0\r\n")
        streamClient.send(offer)
        assertEquals(offer, control.readMessage())

        // Pings and messages this version doesn't know are not delivered; the rest is, in order.
        control.reply(ControlMessage.Ping.encode())
        control.reply("""{"type":"future"}""")
        val answer = ControlMessage.Answer("v=0\r\na=answer\r\n")
        val candidate = ControlMessage.Candidate("candidate:1 1 udp 1 10.0.0.2 1 typ host", "0", 0)
        control.reply(answer.encode())
        control.reply(candidate.encode())
        assertEquals(answer, received.poll(5, TimeUnit.SECONDS))
        assertEquals(candidate, received.poll(5, TimeUnit.SECONDS))
        assertNull(received.poll(200, TimeUnit.MILLISECONDS))
    }

    @Test
    fun pingsEverySecondWhileConnected() {
        val streamClient = makeClient()
        streamClient.start()
        val control = acceptConnected(streamClient)
        // The Mac drops a sender that is silent for 5 s.
        val started = System.nanoTime()
        repeat(3) { assertEquals(ControlMessage.Ping, control.readMessage(includePings = true)) }
        assertTrue(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started) < 4_000)
    }

    @Test
    fun reconnectsAfterTheMacDropsTheConnection() {
        val streamClient = makeClient()
        streamClient.start()
        acceptConnected(streamClient)
        streamClient.reconnect()
        // A new connection with a new hello: the Mac starts a new WebRTC session on it.
        val control = acceptConnected(streamClient)
        val offer = ControlMessage.Offer("v=0\r\n")
        streamClient.send(offer)
        assertEquals(offer, control.readMessage())
    }

    @Test
    fun switchesToHelloAfterPairing() {
        val token = ByteArray(16) { 1 }
        val accepted = LinkedBlockingQueue<PairingHello>()
        var pendingToken: ByteArray? = token
        makeClient(
            hello = {
                pendingToken?.let { PairingHello.pair(it, clientID, secret, "Test Phone") }
                    ?: PairingHello.hello(clientID, secret)
            },
            onAccepted = { hello ->
                if (hello.kind == PairingHello.Kind.PAIR) pendingToken = null
                accepted.put(hello)
            },
        ).start()

        val first = receiver.accept()
        val control = first.control()
        val hello = control.readHello()
        assertEquals("pair", hello["type"]?.jsonPrimitive?.content)
        assertEquals("Test Phone", hello["name"]?.jsonPrimitive?.content)
        control.reply("""{"ok":true}""")
        assertEquals(PairingHello.Kind.PAIR, accepted.poll(5, TimeUnit.SECONDS)?.kind)
        first.connection.close()

        // The Mac dropped the connection; the client reconnects with a plain hello.
        assertEquals("hello", receiver.accept().control().readHello()["type"]?.jsonPrimitive?.content)
    }

    @Test
    fun rejectionFailsWithoutRetrying() {
        val streamClient = makeClient()
        streamClient.start()
        val control = receiver.accept().control()
        control.readHello()
        control.reply("""{"ok":false,"reason":"Unknown client"}""")
        val status = runBlocking {
            withTimeout(5_000) { streamClient.status.first { it is StreamStatus.Failed } }
        }
        assertEquals(StreamStatus.Failed("Unknown client"), status)
    }

    @Test
    fun notAcceptingConnectionsIsRetried() {
        makeClient().start()
        val control = receiver.accept().control()
        control.readHello()
        control.reply("""{"ok":false,"reason":"Receiver is not accepting connections"}""")
        // Not a final failure: the client comes back with another hello.
        assertEquals("hello", receiver.accept().control().readHello()["type"]?.jsonPrimitive?.content)
    }

    @Test
    fun certificateMismatchSendsNoHelloAndKeepsRetrying() {
        val streamClient = makeClient(fingerprint = TestIdentity().fingerprint)
        streamClient.start()
        // Another Mac with the same name may answer while the paired one is offline: not a final failure.
        val status = runBlocking {
            withTimeout(5_000) { streamClient.status.first { it is StreamStatus.Retrying } }
        }
        assertTrue(status.toString(), (status as StreamStatus.Retrying).reason.contains("not the paired one"))
        // The secret never reaches a Mac that failed the pin.
        val peer = receiver.acceptConnection()
        assertNull(peer.streams.poll(500, TimeUnit.MILLISECONDS))
    }

    @Test
    fun skipsReceiverWithAnotherCertificate() {
        QuicTestReceiver(TestIdentity()).use { impostor ->
            makeClient(candidates = { sequenceOf(impostor.address, receiver.address) }).start()
            assertEquals("hello", receiver.accept().control().readHello()["type"]?.jsonPrimitive?.content)
            assertNull(impostor.acceptConnection().streams.poll(100, TimeUnit.MILLISECONDS))
        }
    }
}
