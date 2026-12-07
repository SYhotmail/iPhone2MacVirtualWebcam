package com.cam2mac.sender.media

import android.content.Context
import android.util.Log
import android.view.Surface
import com.cam2mac.sender.transport.ControlMessage
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpParameters
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.SurfaceTextureHelper
import org.webrtc.VideoSource
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/** Connection state of a [MediaSender] session, like `MediaSessionState` in the Apple apps. */
enum class MediaSessionState { IDLE, CONNECTING, CONNECTED, FAILED }

/**
 * The phone side of the WebRTC session, like `MediaSender` in the Apple apps' Media package: it offers a
 * send-only H.264 video track and a microphone track, and signals through [ControlMessage]s. Hand the Mac's messages to [handle] and send
 * what `onSignal` produces. LAN only: no STUN or TURN, so ICE uses host candidates.
 *
 * Frames come in through [inputSurface]: draw upright, mirrored camera frames of [width] x [height] into it.
 * Each [start] begins a new session; frames drawn while no session is connected are dropped. All session state
 * is confined to one thread; callbacks run on it.
 */
class MediaSender(
    context: Context,
    val width: Int,
    val height: Int,
    private val onSignal: (ControlMessage) -> Unit,
    private val onStateChanged: (MediaSessionState) -> Unit,
) {
    private val executor = Executors.newSingleThreadScheduledExecutor { Thread(it, "MediaSender") }
    private val eglBase = EglBase.create()
    private val factory: PeerConnectionFactory
    private val videoSource: VideoSource
    private val videoTrack: VideoTrack
    private val audioDeviceModule: JavaAudioDeviceModule
    private val audioSource: AudioSource
    private val audioTrack: AudioTrack
    private val textureHelper: SurfaceTextureHelper

    /** Camera frames go here. */
    val inputSurface: Surface

    // Confined to `executor`.
    private var session: Session? = null
    private var released = false

    init {
        initialize(context.applicationContext)
        // Records the voice-call input, with hardware echo cancellation and noise suppression where available.
        audioDeviceModule = JavaAudioDeviceModule.builder(context.applicationContext)
            .setUseHardwareAcousticEchoCanceler(true)
            .setUseHardwareNoiseSuppressor(true)
            .createAudioDeviceModule()
        factory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(audioDeviceModule)
            .setVideoEncoderFactory(DefaultVideoEncoderFactory(eglBase.eglBaseContext, true, true))
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(eglBase.eglBaseContext))
            .createPeerConnectionFactory()
        videoSource = factory.createVideoSource(false)
        videoTrack = factory.createVideoTrack(VIDEO_TRACK_ID, videoSource)
        audioSource = factory.createAudioSource(MediaConstraints())
        audioTrack = factory.createAudioTrack(AUDIO_TRACK_ID, audioSource)
        textureHelper = SurfaceTextureHelper.create("MediaSenderInput", eglBase.eglBaseContext)
        textureHelper.setTextureSize(width, height)
        textureHelper.surfaceTexture.setDefaultBufferSize(width, height)
        inputSurface = Surface(textureHelper.surfaceTexture)
        videoSource.capturerObserver.onCapturerStarted(true)
        textureHelper.startListening { frame -> videoSource.capturerObserver.onFrameCaptured(frame) }
    }

    /**
     * Ends any current session and offers a new one. With [sendsAudio] false (no microphone permission) the offer
     * has video only.
     */
    fun start(sendsAudio: Boolean) = executor.execute {
        if (released) return@execute
        closeSession()
        onStateChanged(MediaSessionState.CONNECTING)
        val session = Session.create(this) ?: return@execute onStateChanged(MediaSessionState.FAILED)
        this.session = session
        session.offer(sendsAudio)
    }

    /** Mutes the microphone: the audio track keeps running but sends silence. Kept across sessions. */
    fun setMicrophoneMuted(muted: Boolean) = executor.execute {
        if (!released) audioTrack.setEnabled(!muted)
    }

    fun stop() = executor.execute {
        if (released) return@execute
        closeSession()
        onStateChanged(MediaSessionState.IDLE)
    }

    /** Handles the Mac's answer and ICE candidates. */
    fun handle(message: ControlMessage) = executor.execute {
        val session = session ?: return@execute
        when (message) {
            is ControlMessage.Answer -> session.acceptAnswer(message.sdp)
            is ControlMessage.Candidate -> session.addRemoteCandidate(IceCandidate(message.sdpMid, message.sdpMLineIndex, message.sdp))
            is ControlMessage.Offer, ControlMessage.Ping -> Unit
        }
    }

    /** Stops the session and frees WebRTC. Detach [inputSurface] from the renderer first. */
    fun release() {
        executor.execute {
            released = true
            closeSession()
            textureHelper.stopListening()
            videoSource.capturerObserver.onCapturerStopped()
            inputSurface.release()
            textureHelper.dispose()
            videoTrack.dispose()
            videoSource.dispose()
            audioTrack.dispose()
            audioSource.dispose()
            factory.dispose()
            audioDeviceModule.release()
            eglBase.release()
        }
        executor.shutdown()
    }

    private fun closeSession() {
        session?.close()
        session = null
    }

    /**
     * One peer connection. Remote candidates are held until the answer is set; nothing is reported after
     * [close]. WebRTC calls the observers on its own threads; they hop onto the sender's executor.
     */
    private class Session private constructor(private val sender: MediaSender) : PeerConnection.Observer {
        lateinit var connection: PeerConnection
        private var transceiver: RtpTransceiver? = null
        private val pendingCandidates = mutableListOf<IceCandidate>()
        private var hasRemoteDescription = false
        private var closed = false
        private var connectTimeout: ScheduledFuture<*>? = null

        companion object {
            fun create(sender: MediaSender): Session? {
                val session = Session(sender)
                session.connection = sender.factory.createPeerConnection(rtcConfiguration(), session) ?: return null
                session.connectTimeout = sender.executor.schedule({
                    if (!session.closed) session.report(MediaSessionState.FAILED)
                }, CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                return session
            }
        }

        fun offer(sendsAudio: Boolean) {
            val sendOnly = RtpTransceiver.RtpTransceiverInit(RtpTransceiver.RtpTransceiverDirection.SEND_ONLY)
            val transceiver = connection.addTransceiver(sender.videoTrack, sendOnly) ?: return fail("add the video track")
            preferH264(transceiver)
            this.transceiver = transceiver
            if (sendsAudio && connection.addTransceiver(sender.audioTrack, sendOnly) == null) return fail("add the audio track")
            connection.createOffer(observer("create the offer") { description ->
                connection.setLocalDescription(observer("set the local description") {
                    sender.onSignal(ControlMessage.Offer(description!!.description))
                }, description)
            }, MediaConstraints())
        }

        fun acceptAnswer(sdp: String) {
            connection.setRemoteDescription(observer("set the remote description") {
                hasRemoteDescription = true
                pendingCandidates.forEach(connection::addIceCandidate)
                pendingCandidates.clear()
                transceiver?.sender?.let(::applyVideoSenderParameters)
            }, SessionDescription(SessionDescription.Type.ANSWER, sdp))
        }

        fun addRemoteCandidate(candidate: IceCandidate) {
            if (hasRemoteDescription) connection.addIceCandidate(candidate) else pendingCandidates.add(candidate)
        }

        fun close() {
            if (closed) return
            closed = true
            connectTimeout?.cancel(false)
            pendingCandidates.clear()
            connection.dispose()
        }

        private fun onExecutor(body: () -> Unit) {
            try {
                sender.executor.execute { if (!closed) body() }
            } catch (_: java.util.concurrent.RejectedExecutionException) {
                // Released.
            }
        }

        private fun report(state: MediaSessionState) = sender.onStateChanged(state)

        private fun fail(step: String, error: String? = null) {
            Log.w(TAG, "WebRTC failed to $step: ${error ?: "unknown error"}")
            report(MediaSessionState.FAILED)
        }

        /** An SdpObserver whose success and failure run on the executor (create results carry the description). */
        private fun observer(step: String, onSuccess: (SessionDescription?) -> Unit) = object : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) = onExecutor { onSuccess(description) }
            override fun onSetSuccess() = onExecutor { onSuccess(null) }
            override fun onCreateFailure(error: String?) = onExecutor { fail(step, error) }
            override fun onSetFailure(error: String?) = onExecutor { fail(step, error) }
        }

        /** Puts H.264 (hardware on Android, iOS and macOS) first; the Mac decodes it with VideoToolbox. */
        private fun preferH264(transceiver: RtpTransceiver) {
            val codecs = sender.factory.getRtpSenderCapabilities(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO).codecs
            val (h264, others) = codecs.partition { it.mimeType.equals("video/H264", ignoreCase = true) }
            if (h264.isNotEmpty()) transceiver.setCodecPreferences(h264 + others)
        }

        /**
         * Keeps resolution under congestion (frame rate drops instead) and sets a bitrate floor, so the stream is
         * full size from the first frame instead of ramping up while bandwidth estimation warms up.
         */
        private fun applyVideoSenderParameters(rtpSender: org.webrtc.RtpSender) {
            val parameters = rtpSender.parameters
            parameters.degradationPreference = RtpParameters.DegradationPreference.MAINTAIN_RESOLUTION
            for (encoding in parameters.encodings) {
                encoding.minBitrateBps = MINIMUM_VIDEO_BITRATE
                encoding.maxBitrateBps = MAXIMUM_VIDEO_BITRATE
            }
            if (!rtpSender.setParameters(parameters)) Log.w(TAG, "WebRTC rejected the video sender parameters")
        }

        // PeerConnection.Observer (WebRTC's signaling thread)

        override fun onIceCandidate(candidate: IceCandidate) {
            val message = ControlMessage.Candidate(candidate.sdp, candidate.sdpMid, candidate.sdpMLineIndex)
            onExecutor { sender.onSignal(message) }
        }

        override fun onConnectionChange(newState: PeerConnection.PeerConnectionState) = onExecutor {
            when (newState) {
                PeerConnection.PeerConnectionState.CONNECTED -> {
                    connectTimeout?.cancel(false)
                    report(MediaSessionState.CONNECTED)
                }
                PeerConnection.PeerConnectionState.FAILED -> report(MediaSessionState.FAILED)
                // `DISCONNECTED` can recover; ICE turns it into `FAILED` if it doesn't.
                PeerConnection.PeerConnectionState.NEW,
                PeerConnection.PeerConnectionState.CONNECTING,
                PeerConnection.PeerConnectionState.DISCONNECTED -> report(MediaSessionState.CONNECTING)
                PeerConnection.PeerConnectionState.CLOSED -> Unit
            }
        }

        override fun onSignalingChange(state: PeerConnection.SignalingState) {}
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {}
        override fun onIceConnectionReceivingChange(receiving: Boolean) {}
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {}
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) {}
        override fun onAddStream(stream: org.webrtc.MediaStream) {}
        override fun onRemoveStream(stream: org.webrtc.MediaStream) {}
        override fun onDataChannel(channel: org.webrtc.DataChannel) {}
        override fun onRenegotiationNeeded() {}
    }

    private companion object {
        const val TAG = "MediaSender"
        const val VIDEO_TRACK_ID = "camera"
        const val AUDIO_TRACK_ID = "microphone"
        /** `MediaConfiguration` in the Apple apps. */
        const val MINIMUM_VIDEO_BITRATE = 2_000_000
        const val MAXIMUM_VIDEO_BITRATE = 6_000_000
        /** A session that hasn't connected by then is reported as failed, so the phone reconnects. */
        const val CONNECT_TIMEOUT_SECONDS = 10L

        @Volatile private var initialized = false

        @Synchronized
        fun initialize(context: Context) {
            if (initialized) return
            PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions.builder(context).createInitializationOptions())
            initialized = true
        }

        fun rtcConfiguration() = PeerConnection.RTCConfiguration(emptyList()).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
            rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
            tcpCandidatePolicy = PeerConnection.TcpCandidatePolicy.DISABLED
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }
    }
}
