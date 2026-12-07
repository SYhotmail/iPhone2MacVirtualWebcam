package com.cam2mac.sender.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.DrawableRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.cam2mac.sender.R
import com.cam2mac.sender.pairing.PairedMac
import com.cam2mac.sender.transport.StreamStatus
import com.cam2mac.sender.video.CameraPipeline
import com.cam2mac.sender.video.StreamSize

/** Colors of the iPhone app's `ViewPalette`. */
private class Palette(dark: Boolean) {
    val background = if (dark) {
        listOf(Color(0.14f, 0.19f, 0.31f), Color(0.09f, 0.17f, 0.28f), Color(0.04f, 0.08f, 0.16f))
    } else {
        listOf(Color(0.97f, 0.98f, 1.0f), Color(0.86f, 0.92f, 0.98f), Color(0.93f, 0.95f, 1.0f))
    }
    val startAction = listOf(Color(0.18f, 0.68f, 0.89f), Color(0.12f, 0.42f, 0.76f))
    val stopAction = listOf(Color(0.87f, 0.21f, 0.28f), Color(0.60f, 0.11f, 0.16f))
    val primaryText = if (dark) Color.White else Color.Black.copy(alpha = 0.88f)
    val secondaryText = if (dark) Color.White.copy(alpha = 0.78f) else Color.Black.copy(alpha = 0.62f)
    val cardBackground = if (dark) Color.White.copy(alpha = 0.10f) else Color.White.copy(alpha = 0.68f)
    val cardBorder = if (dark) Color.White.copy(alpha = 0.14f) else Color.White.copy(alpha = 0.42f)
    val fieldBackground = if (dark) Color.White.copy(alpha = 0.12f) else Color.White.copy(alpha = 0.74f)
    val fieldBorder = if (dark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.06f)
    val link = Color(0xFF0A84FF)
}

/** The stream state as the iPhone app names it (`ContentViewModel.streamStatus`). */
private enum class DisplayStatus(val title: String, val summary: String, val dot: Color, val badge: Color) {
    PAIRING_NEEDED("Pairing Needed", "Scan the pairing code shown on your Mac.", Color.Red, Color.Red.copy(alpha = 0.82f)),
    READY("Ready", "Preview is available and the stream is not running.", Color.Yellow, Color.Black.copy(alpha = 0.45f)),
    CONNECTING("Connecting", "Trying to connect to your Mac receiver.", Color(0xFFFF9500), Color(0xFFFF9500).copy(alpha = 0.85f)),
    WAITING("Waiting for Mac", "The receiver is not accepting connections yet. We will keep retrying in the background.", Color(0xFFFF9500), Color(0xFFFF9500).copy(alpha = 0.85f)),
    LIVE("Live", "Your Mac is receiving the camera feed.", Color.Green, Color.Red),
    ATTENTION("Check Connection", "The Mac receiver did not accept the stream.", Color.Red, Color.Red.copy(alpha = 0.82f)),
}

private fun displayStatus(mac: PairedMac?, status: StreamStatus, isStreaming: Boolean) = when {
    mac == null -> DisplayStatus.PAIRING_NEEDED
    status is StreamStatus.Streaming -> DisplayStatus.LIVE
    status is StreamStatus.Retrying -> DisplayStatus.WAITING
    status is StreamStatus.Failed -> DisplayStatus.ATTENTION
    status is StreamStatus.Connecting || isStreaming -> DisplayStatus.CONNECTING
    else -> DisplayStatus.READY
}

/**
 * The single home screen, laid out like the iPhone app's `ContentView`: header with status, camera / preview /
 * resolution controls, the camera preview, and the pairing and streaming card. In picture-in-picture only the
 * preview shows.
 */
@Composable
fun HomeScreen(viewModel: SenderViewModel, mac: PairedMac?, inPictureInPicture: Boolean) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val palette = Palette(isSystemInDarkTheme())
    val status by viewModel.status.collectAsStateWithLifecycle()
    val isStreaming by viewModel.isStreaming.collectAsStateWithLifecycle()
    val settings by viewModel.settings.collectAsStateWithLifecycle()
    val isPreviewVisible by viewModel.isPreviewVisible.collectAsStateWithLifecycle()
    var cameraError by remember { mutableStateOf<String?>(null) }
    var isFullScreen by remember { mutableStateOf(false) }
    var hasMicrophone by remember {
        mutableStateOf(ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
    }
    val requestMicrophone = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { hasMicrophone = it }
    // Without the permission the button asks for it; a running stream picks it up with its next session.
    fun toggleMicrophone() {
        if (hasMicrophone) viewModel.toggleMicrophone() else requestMicrophone.launch(Manifest.permission.RECORD_AUDIO)
    }

    // The camera follows the view model's lifecycle, which outlives a stopped activity while streaming. It rebinds
    // when the camera or the size changes.
    DisposableEffect(lifecycleOwner, settings.camera, settings.streamSize) {
        val observer = LifecycleEventObserver { owner, _ ->
            viewModel.setScreenVisible(owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        cameraError = null
        val pipeline = CameraPipeline(context, viewModel.renderer, settings.camera, settings.streamSize)
        pipeline.bind(viewModel.cameraLifecycle) { cameraError = it.message ?: "Could not open the camera" }
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            viewModel.setScreenVisible(false)
            pipeline.unbind()
        }
    }
    LaunchedEffect(Unit) { viewModel.checkAutoStart() }

    // Asked before a stream starts: the microphone (the stream carries video only without it) and, on Android 13+,
    // the streaming notification. Streaming starts whatever the answers.
    val requestPermissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        hasMicrophone = it[Manifest.permission.RECORD_AUDIO] ?: hasMicrophone
        viewModel.toggleStreaming()
    }
    fun toggleStreaming() {
        val missing = buildList {
            add(Manifest.permission.RECORD_AUDIO)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) add(Manifest.permission.POST_NOTIFICATIONS)
        }.filter { ContextCompat.checkSelfPermission(context, it) != PackageManager.PERMISSION_GRANTED }
        if (mac != null && !isStreaming && missing.isNotEmpty()) {
            requestPermissions.launch(missing.toTypedArray())
        } else {
            viewModel.toggleStreaming()
        }
    }

    val display = displayStatus(mac, status, isStreaming)
    val summary = cameraError ?: (status as? StreamStatus.Failed)?.reason
        ?: (status as? StreamStatus.Retrying)?.reason?.let { "${display.summary} ($it)" } ?: display.summary

    if (inPictureInPicture || isFullScreen) {
        BackHandler(enabled = isFullScreen) { isFullScreen = false }
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            CameraPreview(viewModel, Modifier.fillMaxSize())
            if (!inPictureInPicture) {
                RoundIconButton(Icons.Default.Close, "Close", Modifier.align(Alignment.TopEnd).padding(16.dp)) {
                    isFullScreen = false
                }
            }
        }
        return
    }

    Box(Modifier.fillMaxSize().background(Brush.linearGradient(palette.background))) {
        Column(
            Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            Header(
                palette, display, settings.camera.title, settings.streamSize, isPreviewVisible, viewModel,
                microphoneTitle = when {
                    !hasMicrophone -> "Mic Off"
                    settings.microphoneMuted -> "Muted"
                    else -> "Mic On"
                },
                microphoneOn = hasMicrophone && !settings.microphoneMuted,
                onToggleMicrophone = ::toggleMicrophone,
            )
            AnimatedVisibility(isPreviewVisible) {
                PreviewCard(viewModel, display, summary, onFullScreen = { isFullScreen = true })
            }
            ControlsCard(palette, viewModel, mac, display, isStreaming, settings.autoStart,
                settings.manualHost, settings.manualPort, onToggleStreaming = ::toggleStreaming)
            if (!isPreviewVisible) {
                Text(summary, color = palette.secondaryText, fontSize = 13.sp)
            }
        }
    }

    val invitation by viewModel.invitationToConfirm.collectAsStateWithLifecycle()
    invitation?.let { pending ->
        AlertDialog(
            onDismissRequest = viewModel::cancelPairingConfirmation,
            title = { Text("Pair with ${pending.serviceName}?") },
            text = { Text("This phone will send its camera feed to this Mac. Only pair with a Mac you own.") },
            confirmButton = { TextButton(onClick = { viewModel.confirmPairing(pending) }) { Text("Pair") } },
            dismissButton = { TextButton(onClick = viewModel::cancelPairingConfirmation) { Text("Cancel") } },
        )
    }
}

@Composable
private fun Header(
    palette: Palette,
    display: DisplayStatus,
    cameraTitle: String,
    streamSize: StreamSize,
    isPreviewVisible: Boolean,
    viewModel: SenderViewModel,
    microphoneTitle: String,
    microphoneOn: Boolean,
    onToggleMicrophone: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.Top) {
            Text(
                "Send Camera to Mac",
                Modifier.weight(1f),
                color = palette.primaryText,
                fontSize = 28.sp,
                fontWeight = FontWeight.Bold,
                lineHeight = 34.sp,
            )
            Spacer(Modifier.width(8.dp))
            Row(
                Modifier.background(palette.cardBackground, CircleShape).padding(horizontal = 14.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(Modifier.size(10.dp).background(display.dot, CircleShape))
                Spacer(Modifier.width(8.dp))
                Text(display.title, color = palette.primaryText, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            }
        }
        Text(
            "Frame your shot on your phone, then send the camera feed straight to your Mac in one tap.",
            color = palette.secondaryText,
            fontSize = 15.sp,
        )
        Row(Modifier.fillMaxWidth().padding(top = 4.dp), verticalAlignment = Alignment.Top) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                ChipLabel(palette, "Camera", R.drawable.ic_photo_camera)
                FieldButton(palette, cameraTitle, leading = Icons.Default.Refresh, onClick = viewModel::toggleCamera)
                FieldButton(
                    palette,
                    microphoneTitle,
                    leadingDrawable = if (microphoneOn) R.drawable.ic_mic else R.drawable.ic_mic_off,
                    onClick = onToggleMicrophone,
                )
            }
            Spacer(Modifier.weight(1f))
            Column(verticalArrangement = Arrangement.spacedBy(10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                ChipLabel(palette, "Preview", null)
                Box(
                    Modifier.clip(CircleShape).background(palette.cardBackground)
                        .border(1.dp, palette.cardBorder, CircleShape)
                        .clickable(onClick = viewModel::togglePreviewVisibility)
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                ) {
                    Icon(
                        painterResource(if (isPreviewVisible) R.drawable.ic_collapse else R.drawable.ic_expand),
                        contentDescription = if (isPreviewVisible) "Hide Preview" else "Show Preview",
                        tint = palette.primaryText,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
            Spacer(Modifier.weight(1f))
            Column(verticalArrangement = Arrangement.spacedBy(10.dp), horizontalAlignment = Alignment.End) {
                ChipLabel(palette, "Resolution", R.drawable.ic_viewfinder)
                var expanded by remember { mutableStateOf(false) }
                Box {
                    FieldButton(palette, streamSize.title, trailing = Icons.Default.KeyboardArrowDown) { expanded = true }
                    DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
                        StreamSize.entries.forEach { size ->
                            DropdownMenuItem(
                                text = { Text(size.title, fontWeight = if (size == streamSize) FontWeight.Bold else null) },
                                onClick = {
                                    expanded = false
                                    viewModel.setStreamSize(size)
                                },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChipLabel(palette: Palette, title: String, @DrawableRes icon: Int?) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (icon != null) {
            Icon(painterResource(icon), contentDescription = null, tint = palette.primaryText, modifier = Modifier.size(16.dp))
            Spacer(Modifier.width(6.dp))
        }
        Text(title, color = palette.primaryText, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun FieldButton(
    palette: Palette,
    title: String,
    leading: ImageVector? = null,
    trailing: ImageVector? = null,
    @DrawableRes leadingDrawable: Int? = null,
    onClick: () -> Unit,
) {
    val shape = RoundedCornerShape(18.dp)
    Row(
        Modifier.clip(shape).background(palette.fieldBackground).border(1.dp, palette.fieldBorder, shape)
            .clickable(onClick = onClick).padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (leading != null) {
            Icon(leading, contentDescription = null, tint = palette.primaryText, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(6.dp))
        }
        if (leadingDrawable != null) {
            Icon(painterResource(leadingDrawable), contentDescription = null, tint = palette.primaryText, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(6.dp))
        }
        Text(title, color = palette.primaryText, fontSize = 17.sp)
        if (trailing != null) {
            Spacer(Modifier.width(4.dp))
            Icon(trailing, contentDescription = null, tint = palette.primaryText, modifier = Modifier.size(18.dp))
        }
    }
}

/** The live preview with the status summary and full-screen button over it, like the iPhone's preview section. */
@Composable
private fun PreviewCard(viewModel: SenderViewModel, display: DisplayStatus, summary: String, onFullScreen: () -> Unit) {
    val shape = RoundedCornerShape(30.dp)
    Box(
        Modifier.fillMaxWidth().height(360.dp).clip(shape).background(Color.Black)
            .border(1.dp, Color.White.copy(alpha = 0.18f), shape),
    ) {
        CameraPreview(viewModel, Modifier.fillMaxSize())
        Column(
            Modifier.align(Alignment.BottomStart).padding(16.dp)
                .background(Color.Black.copy(alpha = 0.34f), RoundedCornerShape(18.dp))
                .padding(horizontal = 14.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(display.title, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            Text(summary, color = Color.White.copy(alpha = 0.82f), fontSize = 15.sp)
        }
        Row(
            Modifier.align(Alignment.TopEnd).padding(16.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            RoundIconButton(painterIcon = R.drawable.ic_expand, contentDescription = "Full Screen Preview", onClick = onFullScreen)
            Text(
                display.title.uppercase(),
                Modifier.background(display.badge, CircleShape).padding(horizontal = 12.dp, vertical = 7.dp),
                color = Color.White,
                fontSize = 12.sp,
                fontWeight = FontWeight.Bold,
            )
        }
    }
}

/** The camera preview surface; the renderer draws the same frames the Mac receives into it. */
@Composable
private fun CameraPreview(viewModel: SenderViewModel, modifier: Modifier) {
    AndroidView(
        factory = { viewContext ->
            SurfaceView(viewContext).apply {
                holder.addCallback(object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) = Unit

                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                        viewModel.renderer.setPreviewSurface(holder.surface, width, height)
                    }

                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        viewModel.renderer.detachPreviewSurface(holder.surface)
                    }
                })
            }
        },
        modifier = modifier,
    )
}

@Composable
private fun RoundIconButton(
    icon: ImageVector? = null,
    contentDescription: String,
    modifier: Modifier = Modifier,
    @DrawableRes painterIcon: Int? = null,
    onClick: () -> Unit,
) {
    Box(
        modifier.size(38.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.34f)).clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        if (icon != null) {
            Icon(icon, contentDescription, tint = Color.White, modifier = Modifier.size(20.dp))
        } else if (painterIcon != null) {
            Icon(painterResource(painterIcon), contentDescription, tint = Color.White, modifier = Modifier.size(18.dp))
        }
    }
}

@Composable
private fun ControlsCard(
    palette: Palette,
    viewModel: SenderViewModel,
    mac: PairedMac?,
    display: DisplayStatus,
    isStreaming: Boolean,
    autoStart: Boolean,
    manualHost: String,
    manualPort: String,
    onToggleStreaming: () -> Unit,
) {
    val shape = RoundedCornerShape(28.dp)
    Column(
        Modifier.fillMaxWidth().clip(shape).background(palette.cardBackground).border(1.dp, palette.cardBorder, shape)
            .padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        PairedMacRow(palette, viewModel, mac)
        ManualAddress(palette, viewModel, manualHost, manualPort)

        val (title, icon) = when {
            mac == null -> "Pair with Mac" to R.drawable.ic_qr_scan
            isStreaming -> "Stop Stream" to R.drawable.ic_stop
            display == DisplayStatus.ATTENTION -> "Retry Stream" to null
            else -> "Start Stream" to R.drawable.ic_bolt
        }
        val colors = if (isStreaming) palette.stopAction else palette.startAction
        val buttonShape = RoundedCornerShape(20.dp)
        Row(
            Modifier.fillMaxWidth().shadow(20.dp, buttonShape, ambientColor = Color.Black.copy(alpha = 0.22f))
                .clip(buttonShape).background(Brush.horizontalGradient(colors))
                .clickable(onClick = onToggleStreaming).padding(vertical = 18.dp),
            horizontalArrangement = Arrangement.Center,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (icon != null) {
                Icon(painterResource(icon), contentDescription = null, tint = Color.White, modifier = Modifier.size(20.dp))
            } else {
                Icon(Icons.Default.Refresh, contentDescription = null, tint = Color.White, modifier = Modifier.size(20.dp))
            }
            Spacer(Modifier.width(10.dp))
            Text(title, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
        }

        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Start streaming on app launch", Modifier.weight(1f), color = palette.secondaryText, fontSize = 13.sp)
            Switch(
                checked = autoStart,
                onCheckedChange = viewModel::setAutoStart,
                colors = SwitchDefaults.colors(checkedTrackColor = palette.startAction.first()),
            )
        }
    }
}

@Composable
private fun PairedMacRow(palette: Palette, viewModel: SenderViewModel, mac: PairedMac?) {
    var confirmingUnpair by remember { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(
            painterResource(if (mac == null) R.drawable.ic_add_link else R.drawable.ic_computer),
            contentDescription = null,
            tint = palette.primaryText,
            modifier = Modifier.size(22.dp),
        )
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(mac?.serviceName ?: "No Mac paired", color = palette.primaryText, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            Text(
                if (mac == null) "Scan the code from the Mac app" else "Found automatically nearby",
                color = palette.secondaryText,
                fontSize = 12.sp,
            )
        }
        if (mac == null) {
            TextButton(onClick = viewModel::beginPairingScan) {
                Text("Pair", color = palette.link, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            }
        } else {
            IconButton(onClick = viewModel::beginPairingScan) {
                Icon(painterResource(R.drawable.ic_qr_scan), "Pair with Another Mac", tint = palette.link)
            }
            IconButton(onClick = { confirmingUnpair = true }) {
                Icon(painterResource(R.drawable.ic_cancel), "Unpair", tint = Color(0xFFFF3B30))
            }
        }
    }
    if (confirmingUnpair && mac != null) {
        AlertDialog(
            onDismissRequest = { confirmingUnpair = false },
            title = { Text("Unpair from ${mac.serviceName}?") },
            text = { Text("You'll need to scan a new code from the Mac app to stream again.") },
            confirmButton = {
                TextButton(onClick = {
                    confirmingUnpair = false
                    viewModel.unpair()
                }) { Text("Unpair", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { confirmingUnpair = false }) { Text("Cancel") } },
        )
    }
}

/** The iPhone's "Manual Address" disclosure: connect to an address instead of finding the Mac through Bonjour. */
@Composable
private fun ManualAddress(palette: Palette, viewModel: SenderViewModel, host: String, port: String) {
    var expanded by remember { mutableStateOf(false) }
    Column {
        Row(
            Modifier.fillMaxWidth().clickable { expanded = !expanded }.padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Manual Address", Modifier.weight(1f), color = palette.secondaryText, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            Icon(
                if (expanded) Icons.Default.KeyboardArrowDown else Icons.Default.KeyboardArrowRight,
                contentDescription = null,
                tint = palette.link,
            )
        }
        AnimatedVisibility(expanded) {
            Column(Modifier.padding(top = 10.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                AddressField(palette, "Mac Address (optional)", R.drawable.ic_computer, "Found automatically", host,
                    KeyboardType.Uri, viewModel::setManualHost)
                AddressField(palette, "Port", null, "9999", port, KeyboardType.Number, viewModel::setManualPort)
            }
        }
    }
}

@Composable
private fun AddressField(
    palette: Palette,
    title: String,
    @DrawableRes icon: Int?,
    prompt: String,
    value: String,
    keyboardType: KeyboardType,
    onChange: (String) -> Unit,
) {
    // Edited locally, saved as typed; the saved value is only the starting point.
    var text by remember { mutableStateOf(value) }
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        ChipLabel(palette, title, icon)
        OutlinedTextField(
            value = text,
            onValueChange = {
                text = it
                onChange(it)
            },
            placeholder = { Text(prompt) },
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = keyboardType),
            shape = RoundedCornerShape(18.dp),
            colors = OutlinedTextFieldDefaults.colors(
                focusedContainerColor = palette.fieldBackground,
                unfocusedContainerColor = palette.fieldBackground,
                unfocusedBorderColor = palette.fieldBorder,
                focusedTextColor = palette.primaryText,
                unfocusedTextColor = palette.primaryText,
            ),
            modifier = Modifier.fillMaxWidth(),
        )
    }
}
