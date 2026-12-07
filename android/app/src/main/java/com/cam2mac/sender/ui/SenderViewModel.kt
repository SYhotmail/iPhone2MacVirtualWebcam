package com.cam2mac.sender.ui

import android.Manifest
import android.app.Application
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.viewModelScope
import com.cam2mac.sender.StreamingService
import com.cam2mac.sender.media.MediaSender
import com.cam2mac.sender.media.MediaSessionState
import com.cam2mac.sender.pairing.PairedMac
import com.cam2mac.sender.pairing.PairingHello
import com.cam2mac.sender.pairing.PairingInvitation
import com.cam2mac.sender.pairing.PairingStore
import com.cam2mac.sender.settings.SenderSettings
import com.cam2mac.sender.settings.StreamSettings
import com.cam2mac.sender.transport.FrameStreamClient
import com.cam2mac.sender.transport.PinnedTrust
import com.cam2mac.sender.transport.ReceiverDiscovery
import com.cam2mac.sender.transport.StreamStatus
import com.cam2mac.sender.video.GlFrameRenderer
import com.cam2mac.sender.video.CameraFacing
import com.cam2mac.sender.video.StreamSize
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import tech.kwik.agent15.env.PlatformMapping
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicReference

sealed interface PairingState {
    data object Loading : PairingState
    data object Unpaired : PairingState
    class Paired(val mac: PairedMac) : PairingState
}

class SenderViewModel(application: Application) : AndroidViewModel(application) {
    init {
        // Kwik's TLS engine (agent15) uses JDK algorithm names unless told otherwise; Android calls RSASSA-PSS
        // "SHA256withRSA/PSS", and the handshake fails without this. Global and idempotent; JVM tests keep the
        // JDK names.
        PlatformMapping.usePlatformMapping(PlatformMapping.Platform.Android)
    }

    private val store = PairingStore(application)
    private val settingsStore = SenderSettings(application)
    private val discovery = ReceiverDiscovery(application)
    val renderer = GlFrameRenderer()

    val pairing: StateFlow<PairingState> = store.pairedMac
        .map { mac -> if (mac == null) PairingState.Unpaired else PairingState.Paired(mac) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, PairingState.Loading)

    val settings: StateFlow<StreamSettings> = settingsStore.settings
        .stateIn(viewModelScope, SharingStarted.Eagerly, StreamSettings())

    /** The pairing-code scanner is open. */
    private val _isScanning = MutableStateFlow(false)
    val isScanning: StateFlow<Boolean> = _isScanning.asStateFlow()

    /** A scanned code waiting for the user's "Pair" (like the iPhone app's confirmation). */
    private val _invitationToConfirm = MutableStateFlow<PairingInvitation?>(null)
    val invitationToConfirm: StateFlow<PairingInvitation?> = _invitationToConfirm.asStateFlow()

    private val _isPreviewVisible = MutableStateFlow(true)
    val isPreviewVisible: StateFlow<Boolean> = _isPreviewVisible.asStateFlow()

    private var autoStartChecked = false

    private val _status = MutableStateFlow<StreamStatus>(StreamStatus.Idle)
    val status: StateFlow<StreamStatus> = _status.asStateFlow()

    private val _isStreaming = MutableStateFlow(false)
    val isStreaming: StateFlow<Boolean> = _isStreaming.asStateFlow()

    /**
     * The camera's lifecycle: started while the stream screen is visible or a stream is running, so streaming goes
     * on in the background (with [StreamingService] in the foreground). Only touched on the main thread.
     */
    val cameraLifecycle: LifecycleOwner = object : LifecycleOwner {
        override val lifecycle = LifecycleRegistry(this)
    }
    private var screenVisible = false

    @Volatile private var client: FrameStreamClient? = null
    private var media: MediaSender? = null
    private var startJob: Job? = null
    private var statusJob: Job? = null

    fun beginPairingScan() {
        // The scanner needs the camera, and a new pairing replaces the Mac being streamed to.
        stop()
        _isScanning.value = true
    }

    fun cancelPairingScan() {
        _isScanning.value = false
    }

    fun onPairingCodeScanned(invitation: PairingInvitation) {
        _isScanning.value = false
        _invitationToConfirm.value = invitation
    }

    fun cancelPairingConfirmation() {
        _invitationToConfirm.value = null
    }

    fun confirmPairing(invitation: PairingInvitation) {
        _invitationToConfirm.value = null
        _status.value = StreamStatus.Idle
        viewModelScope.launch {
            // Create the identity first, so a pairing saved below is never discarded by an identity reset.
            store.identity()
            store.save(invitation)
        }
    }

    fun unpair() {
        stop()
        _status.value = StreamStatus.Idle
        viewModelScope.launch { store.forgetMac() }
    }

    /** The primary button: pair when no Mac is paired, otherwise start or stop the stream. */
    fun toggleStreaming() {
        when {
            pairing.value is PairingState.Unpaired -> beginPairingScan()
            _isStreaming.value -> stop()
            else -> start()
        }
    }

    fun togglePreviewVisibility() {
        _isPreviewVisible.value = !_isPreviewVisible.value
    }

    fun toggleCamera() = updateSettings {
        it.copy(camera = if (it.camera == CameraFacing.FRONT) CameraFacing.BACK else CameraFacing.FRONT)
    }

    /** A new size needs a new video pipeline: a running stream restarts with it. */
    fun setStreamSize(size: StreamSize) {
        viewModelScope.launch {
            settingsStore.update { it.copy(streamSize = size) }
            if (_isStreaming.value) {
                stop()
                start()
            }
        }
    }

    fun toggleMicrophone() = updateSettings { it.copy(microphoneMuted = !it.microphoneMuted) }

    private fun hasMicrophonePermission() =
        getApplication<Application>().checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun setAutoStart(enabled: Boolean) = updateSettings { it.copy(autoStart = enabled) }
    fun setManualHost(host: String) = updateSettings { it.copy(manualHost = host.trim()) }
    fun setManualPort(port: String) = updateSettings { it.copy(manualPort = port.filter(Char::isDigit).take(5)) }

    private fun updateSettings(transform: (StreamSettings) -> StreamSettings) {
        viewModelScope.launch { settingsStore.update(transform) }
    }

    /** "Start streaming on app launch": once per launch, when a Mac is paired. */
    fun checkAutoStart() {
        if (autoStartChecked) return
        autoStartChecked = true
        viewModelScope.launch {
            val paired = store.pairedMac.first() != null
            if (paired && settingsStore.settings.first().autoStart) start()
        }
    }

    /** The stream screen became visible or hidden (activity started or stopped). */
    fun setScreenVisible(visible: Boolean) {
        screenVisible = visible
        updateCameraLifecycle()
    }

    private fun updateCameraLifecycle() {
        (cameraLifecycle.lifecycle as LifecycleRegistry).currentState =
            if (screenVisible || _isStreaming.value) Lifecycle.State.RESUMED else Lifecycle.State.CREATED
    }

    fun start() {
        if (_isStreaming.value) return
        _isStreaming.value = true
        updateCameraLifecycle()
        StreamingService.start(getApplication())
        // stop() cancels this job, so a Stop during these suspensions never leaves a second pipeline behind.
        startJob = viewModelScope.launch {
            val identity = store.identity()
            val mac = store.pairedMac.first()
            val settings = settingsStore.settings.first()
            ensureActive()
            if (mac == null) {
                _isStreaming.value = false
                return@launch
            }
            val pendingToken = AtomicReference(mac.pendingToken)

            val media = try {
                MediaSender(
                    context = getApplication(),
                    width = settings.streamSize.width,
                    height = settings.streamSize.height,
                    onSignal = { message -> client?.send(message) },
                    // A fresh control connection starts a fresh WebRTC session.
                    onStateChanged = { state -> if (state == MediaSessionState.FAILED) client?.reconnect() },
                )
            } catch (error: Exception) {
                fail(error.message ?: "Could not start WebRTC")
                return@launch
            }
            this@SenderViewModel.media = media
            renderer.setEncoderSurface(media.inputSurface, media.width, media.height)
            launch {
                settingsStore.settings.map { it.microphoneMuted }.distinctUntilChanged().collect(media::setMicrophoneMuted)
            }

            val client = FrameStreamClient(
                candidates = { candidates(mac.serviceName, settings) },
                trust = PinnedTrust(mac.fingerprint),
                hello = {
                    pendingToken.get()
                        ?.let { PairingHello.pair(it, identity.clientID, identity.secret, deviceName()) }
                        ?: PairingHello.hello(identity.clientID, identity.secret)
                },
                onAccepted = { hello ->
                    if (hello.kind == PairingHello.Kind.PAIR) {
                        pendingToken.set(null)
                        viewModelScope.launch { store.markPaired() }
                    }
                },
                onControlMessage = media::handle,
            )
            this@SenderViewModel.client = client
            statusJob = launch {
                client.status.collect { status ->
                    when (status) {
                        is StreamStatus.Failed -> return@collect fail(status.reason)
                        // Each authenticated connection offers a new WebRTC session.
                        StreamStatus.Streaming -> media.start(sendsAudio = hasMicrophonePermission())
                        else -> media.stop()
                    }
                    _status.value = status
                }
            }
            client.start()
        }
    }

    fun stop() {
        _isStreaming.value = false
        updateCameraLifecycle()
        StreamingService.stop(getApplication())
        startJob?.cancel()
        startJob = null
        statusJob?.cancel()
        statusJob = null
        client?.close()
        client = null
        renderer.setEncoderSurface(null)
        media?.release()
        media = null
        _status.value = StreamStatus.Idle
    }

    /** The manual address when one is set (like the iPhone app's), otherwise the Mac found through Bonjour. */
    private fun candidates(serviceName: String, settings: StreamSettings): Sequence<InetSocketAddress> {
        if (settings.manualHost.isBlank()) return discovery.candidates(serviceName)
        val port = settings.manualPort.toIntOrNull()?.takeIf { it in 1..65535 } ?: DEFAULT_PORT
        return sequence {
            val address = try {
                InetAddress.getByName(settings.manualHost)
            } catch (error: IOException) {
                throw IOException("Could not find ${settings.manualHost}", error)
            }
            yield(InetSocketAddress(address, port))
        }
    }

    private fun fail(reason: String) {
        stop()
        _status.value = StreamStatus.Failed(reason)
    }

    private fun deviceName(): String =
        Settings.Global.getString(getApplication<Application>().contentResolver, Settings.Global.DEVICE_NAME)
            ?: Build.MODEL

    private companion object {
        /** The Mac's QUIC listener port (`FrameStreamServer`). */
        const val DEFAULT_PORT = 9999
    }

    override fun onCleared() {
        stop()
        (cameraLifecycle.lifecycle as LifecycleRegistry).currentState = Lifecycle.State.DESTROYED
        renderer.release()
    }
}
