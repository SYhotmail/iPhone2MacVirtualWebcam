package com.cam2mac.sender.transport

import tech.kwik.core.QuicConnection
import tech.kwik.core.QuicStream
import tech.kwik.core.log.NullLogger
import tech.kwik.core.server.ApplicationProtocolConnection
import tech.kwik.core.server.ApplicationProtocolConnectionFactory
import tech.kwik.core.server.ServerConnectionConfig
import tech.kwik.core.server.ServerConnector
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** An in-process Kwik QUIC server speaking the Mac's ALPN, standing in for the Mac's QUIC listener. */
class QuicTestReceiver(identity: TestIdentity = TestIdentity()) : AutoCloseable {
    /** One accepted connection with what the client sent on it. */
    class Peer(val connection: QuicConnection) {
        val streams = LinkedBlockingQueue<QuicStream>()
        val datagrams = LinkedBlockingQueue<ByteArray>()
        @Volatile private var control: QuicStream? = null

        /** The control stream: the first stream the client opened. Set for peers returned by [accept]. */
        fun control(): QuicStream = checkNotNull(control) { "No control stream" }

        internal fun opened(stream: QuicStream): Boolean {
            streams.put(stream)
            if (control != null) return false
            control = stream
            return true
        }
    }

    private val socket = DatagramSocket(0, InetAddress.getLoopbackAddress())
    val address = InetSocketAddress(InetAddress.getLoopbackAddress(), socket.localPort)
    val peers = LinkedBlockingQueue<Peer>()
    private val controlPeers = LinkedBlockingQueue<Peer>()

    private val connector = ServerConnector.builder()
        .withPort(socket.localPort) // Required even with a socket; the socket wins.
        .withSocket(socket)
        .withSupportedVersion(QuicConnection.QuicVersion.V1)
        .withLogger(NullLogger())
        .withKeyStore(identity.keyStore(), TestIdentity.ALIAS, CharArray(0), "secp256r1")
        .withConfiguration(
            ServerConnectionConfig.builder()
                .maxIdleTimeoutInSeconds(30)
                .maxOpenPeerInitiatedBidirectionalStreams(4)
                .maxBidirectionalStreamBufferSize(1_000_000)
                .maxConnectionBufferSize(10_000_000)
                .build()
        )
        .build()
        .apply {
            registerApplicationProtocol("camera-lan-stream", object : ApplicationProtocolConnectionFactory {
                override fun createConnection(protocol: String, connection: QuicConnection): ApplicationProtocolConnection {
                    val peer = Peer(connection)
                    connection.setDatagramHandler { peer.datagrams.put(it) }
                    peers.put(peer)
                    return object : ApplicationProtocolConnection {
                        override fun acceptPeerInitiatedStream(stream: QuicStream) {
                            if (peer.opened(stream)) controlPeers.put(peer)
                        }
                    }
                }

                override fun enableDatagramExtension() = true
                override fun maxConcurrentPeerInitiatedBidirectionalStreams() = 4
            })
            start()
        }

    /**
     * The next connection that opened its control stream. A client may abandon a connection before that (a
     * handshake that timed out on its side, then a retry), so this skips connections that never open one.
     */
    fun accept(): Peer = checkNotNull(controlPeers.poll(10, TimeUnit.SECONDS)) { "No connection opened a control stream" }

    /** The next connection, whether or not it opens a stream. */
    fun acceptConnection(): Peer = checkNotNull(peers.poll(10, TimeUnit.SECONDS)) { "No connection" }

    override fun close() {
        connector.close()
        socket.close()
    }
}
