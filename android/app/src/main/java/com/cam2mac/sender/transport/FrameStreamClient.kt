package com.cam2mac.sender.transport

import com.cam2mac.sender.pairing.PairingHello
import com.cam2mac.sender.pairing.PairingReply
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.SerializationException
import tech.kwik.core.QuicClientConnection
import tech.kwik.core.QuicStream
import java.io.EOFException
import java.io.IOException
import java.net.InetSocketAddress
import java.time.Duration
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

sealed interface StreamStatus {
    data object Idle : StreamStatus
    data object Connecting : StreamStatus
    /** Authenticated: the control stream carries WebRTC signaling (and media flows over WebRTC). */
    data object Streaming : StreamStatus
    /** Lost or could not reach the Mac; trying again. */
    data class Retrying(val reason: String) : StreamStatus
    /** Retrying cannot help: the Mac rejected this phone. */
    data class Failed(val reason: String) : StreamStatus
}

/**
 * The paired control channel to the Mac, like the iPhone app's: one QUIC connection (ALPN `camera-lan-stream`)
 * with a bidirectional stream for the pairing hello and then [ControlMessage]s (`FramePacket` framing). Video
 * itself goes over WebRTC, signaled through this stream.
 *
 * One connection loop runs on its own thread: resolve, connect, check the certificate pin, send the hello, then
 * read control messages until the connection ends, pinging every second so the Mac keeps the session. Lost
 * connections are retried with backoff. Single use: create a new client after [close].
 */
class FrameStreamClient(
    /**
     * Blocking, lazy lookup of addresses that may be the Mac, best first; the certificate pin picks the first
     * real one. Throws [IOException] when nothing is found.
     */
    private val candidates: () -> Sequence<InetSocketAddress>,
    private val trust: PinnedTrust,
    /** The hello for the next connection attempt. */
    private val hello: () -> PairingHello,
    /** The Mac accepted [hello]. */
    private val onAccepted: (PairingHello) -> Unit,
    /** A message from the Mac (pings excluded). Called on the connection thread. */
    private val onControlMessage: (ControlMessage) -> Unit,
    private val connectTimeoutMillis: Long = 5_000,
) {
    private val _status = MutableStateFlow<StreamStatus>(StreamStatus.Idle)
    val status: StateFlow<StreamStatus> = _status.asStateFlow()

    @Volatile private var running = false
    /** The current connection; other threads only call its non-blocking `close()`. */
    @Volatile private var connection: QuicClientConnection? = null
    /** Set while authenticated; [send] writes to it. */
    @Volatile private var control: ControlWriter? = null
    private var thread: Thread? = null

    fun start() {
        check(thread == null) { "FrameStreamClient is single use" }
        running = true
        thread = Thread(::runConnectionLoop, "FrameStreamClient").apply { start() }
    }

    /** Safe on the main thread: Kwik's `close()` only queues a CONNECTION_CLOSE for its sender thread. */
    fun close() {
        running = false
        control = null
        runCatching { connection?.close() }
        thread?.interrupt()
        _status.value = StreamStatus.Idle
    }

    /** Sends [message] to the Mac; dropped while not authenticated. Safe from any thread. */
    fun send(message: ControlMessage) {
        control?.write(message)
    }

    /** Drops the current connection; the loop connects again (after a WebRTC failure, say). */
    fun reconnect() {
        runCatching { connection?.close() }
    }

    private fun runConnectionLoop() {
        var attempt = 0
        while (running) {
            try {
                _status.value = StreamStatus.Connecting
                val quic = connectToPinnedReceiver()
                try {
                    val control = authenticate(quic)
                    attempt = 0
                    stream(quic, control)
                } finally {
                    control = null
                    quic.close()
                }
            } catch (error: RejectedException) {
                fail(error.message ?: "The Mac rejected the connection")
                return
            } catch (error: Exception) {
                // RuntimeException included: Kwik reports some failures unchecked, and none may kill the loop.
                if (error is InterruptedException || !running) break
                // A mismatch may be another Mac with the same name while ours is offline, so keep trying.
                val reason = if (error.hasCause<FingerprintMismatchException>()) {
                    "Found a Mac with this name, but not the paired one. If you reset the Mac app, pair again."
                } else {
                    error.message ?: error.javaClass.simpleName
                }
                _status.value = StreamStatus.Retrying(reason)
                try {
                    Thread.sleep(backoffMillis(attempt++))
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
        if (!running) _status.value = StreamStatus.Idle
    }

    private fun fail(reason: String) {
        if (running) _status.value = StreamStatus.Failed(reason)
        running = false
    }

    /** Connects to the first candidate whose certificate passes the pin. */
    private fun connectToPinnedReceiver(): QuicClientConnection {
        var failure: Exception? = null
        // Prefer reporting a mismatch: it tells the user a same-named Mac was found.
        fun record(error: Exception) {
            if (failure?.hasCause<FingerprintMismatchException>() != true) failure = error
        }
        val addresses = candidates().iterator()
        while (true) {
            val address = try {
                if (!addresses.hasNext()) break
                addresses.next()
            } catch (error: IOException) {
                record(error)
                break
            }
            try {
                return connect(address)
            } catch (error: Exception) {
                if (!running || error is InterruptedException) throw error
                record(error)
            }
        }
        throw failure ?: IOException("Could not find the Mac on this network")
    }

    private fun connect(address: InetSocketAddress): QuicClientConnection {
        val quic = QuicClientConnection.newBuilder()
            .host(address.address.hostAddress)
            .port(address.port)
            .applicationProtocol(APPLICATION_PROTOCOL)
            // Kwik has no hook for a custom trust manager, so the certificate is pinned right after the handshake
            // instead (below). This is safe: the pin compares the whole leaf certificate, whose key signed the
            // handshake (TLS 1.3 CertificateVerify, which Kwik verifies even without a certificate check), and
            // the hello with the pairing token or secret is only sent after the pin matched.
            .noServerCertificateCheck()
            .connectTimeout(Duration.ofMillis(connectTimeoutMillis))
            .maxIdleTimeout(Duration.ofMillis(IDLE_TIMEOUT_MILLIS))
            .build()
        connection = quic
        try {
            if (!running) throw IOException("Stopped")
            quic.connect()
            trust.check(quic.serverCertificateChain)
            return quic
        } catch (error: Exception) {
            quic.close()
            throw error
        }
    }

    private fun authenticate(quic: QuicClientConnection): QuicStream {
        val hello = hello()
        val control = quic.createStream(true)
        FramePacket.write(control.outputStream, hello.encode())
        control.outputStream.flush()
        val reply = withReplyDeadline(quic) {
            try {
                PairingReply.decode(FramePacket.read(control.inputStream, MAXIMUM_CONTROL_PACKET_BYTES))
            } catch (error: SerializationException) {
                throw IOException("Unreadable reply from the Mac", error)
            } catch (error: IOException) {
                throw if (error is EOFException) IOException("The Mac closed the connection") else error
            }
        }
        if (!reply.ok) {
            val reason = reply.reason ?: "The Mac rejected the connection"
            // The Mac app is starting up or between sessions: worth retrying.
            if (reason == NOT_ACCEPTING_REASON) throw IOException(reason)
            throw RejectedException(reason)
        }
        onAccepted(hello)
        return control
    }

    /**
     * Runs [read] with a deadline that closes [quic] when it passes, since Kwik stream reads have no timeout.
     * Whichever comes first wins: a reply that arrived in time is never followed by a late close.
     */
    private fun <T> withReplyDeadline(quic: QuicClientConnection, read: () -> T): T {
        val decided = AtomicBoolean(false)
        val timer = Executors.newSingleThreadScheduledExecutor { Thread(it, "FrameStreamClient-deadline").apply { isDaemon = true } }
        try {
            timer.schedule({ if (decided.compareAndSet(false, true)) quic.close() }, connectTimeoutMillis, TimeUnit.MILLISECONDS)
            val result = try {
                read()
            } catch (error: IOException) {
                if (decided.compareAndSet(false, true)) throw error
                throw IOException("The Mac did not answer the hello", error)
            }
            if (!decided.compareAndSet(false, true)) throw IOException("The Mac did not answer the hello")
            return result
        } finally {
            timer.shutdownNow()
        }
    }

    /** Reads control messages until the connection ends, pinging the Mac meanwhile. */
    private fun stream(quic: QuicClientConnection, stream: QuicStream) {
        val writer = ControlWriter(stream)
        val keepalive = Executors.newSingleThreadScheduledExecutor { Thread(it, "FrameStreamClient-keepalive").apply { isDaemon = true } }
        control = writer
        _status.value = StreamStatus.Streaming
        try {
            // The Mac closes authenticated connections that are silent for 5 s.
            keepalive.scheduleWithFixedDelay({ writer.write(ControlMessage.Ping) }, 0, KEEPALIVE_INTERVAL_MILLIS, TimeUnit.MILLISECONDS)
            while (running) {
                val message = ControlMessage.decode(FramePacket.read(stream.inputStream, ControlMessage.MAXIMUM_ENCODED_SIZE))
                if (message != null && message != ControlMessage.Ping) onControlMessage(message)
            }
        } catch (error: IOException) {
            if (!running) return
            throw if (error is EOFException) IOException("The Mac closed the connection") else error
        } finally {
            control = null
            keepalive.shutdownNow()
        }
    }

    /** Serializes writes from the keepalive thread and the caller's threads. */
    private class ControlWriter(private val stream: QuicStream) {
        @Synchronized
        fun write(message: ControlMessage) {
            try {
                FramePacket.write(stream.outputStream, message.encode())
                stream.outputStream.flush()
            } catch (_: IOException) {
                // The connection is closing; the connection loop reports it.
            } catch (_: RuntimeException) {
            }
        }
    }

    private class RejectedException(reason: String) : IOException(reason)

    private companion object {
        const val APPLICATION_PROTOCOL = "camera-lan-stream"
        const val MAXIMUM_CONTROL_PACKET_BYTES = 4096
        /** `FrameStreamClient.keepaliveInterval` on the iPhone. */
        const val KEEPALIVE_INTERVAL_MILLIS = 1_000L
        /** Notices a Mac that vanished; pings keep the connection busy, so this never fires while connected. */
        const val IDLE_TIMEOUT_MILLIS = 5_000L
        /** `FrameStreamServer` sends this while it has no hello authorizer yet. */
        const val NOT_ACCEPTING_REASON = "Receiver is not accepting connections"

        fun backoffMillis(attempt: Int): Long = (500L shl attempt.coerceAtMost(4)).coerceAtMost(5_000L)

        inline fun <reified T : Throwable> Throwable.hasCause(): Boolean =
            generateSequence(this) { it.cause }.any { it is T }
    }
}
