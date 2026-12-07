package com.cam2mac.sender.video

import android.content.Context
import android.view.Surface
import androidx.camera.core.CameraSelector
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner

/** Feeds the [facing] camera into [renderer]'s SurfaceTexture through a CameraX Preview use case. */
class CameraPipeline(
    private val context: Context,
    private val renderer: GlFrameRenderer,
    private val facing: CameraFacing,
    private val size: StreamSize,
) {
    private var provider: ProcessCameraProvider? = null
    private var preview: Preview? = null
    /** Set by [unbind]; the provider future may complete after that, and must not bind then. */
    private var unbound = false

    fun bind(lifecycleOwner: LifecycleOwner, onError: (Exception) -> Unit) {
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            if (unbound) return@addListener
            try {
                val provider = future.get().also { provider = it }
                val preview = Preview.Builder()
                    .setResolutionSelector(
                        ResolutionSelector.Builder()
                            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
                            .setResolutionStrategy(
                                ResolutionStrategy(
                                    size.cameraSize, // 4:3: the whole sensor; 16:9 crops its top and bottom.
                                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                                )
                            )
                            .build()
                    )
                    .build()
                    .also { preview = it }
                preview.setSurfaceProvider(renderer.executor) { request ->
                    renderer.setCameraInput(request.resolution.width, request.resolution.height)
                    request.setTransformationInfoListener(renderer.executor) { info ->
                        if (info.hasCameraTransform()) {
                            // The camera wrote its orientation into the SurfaceTexture transform: frames come out
                            // upright for portrait, and mirrored for the front camera. The activity is locked to
                            // portrait, so nothing is left to rotate, but the crop must use the upright shape.
                            renderer.setTransform(rotationDegrees = 0, mirror = false, rotatedByTexture = true)
                        } else {
                            // Mirror the front camera like a mirror (and the iPhone app); the back camera as is.
                            renderer.setTransform(info.rotationDegrees, mirror = facing == CameraFacing.FRONT)
                        }
                    }
                    val surface = Surface(renderer.cameraTexture)
                    request.provideSurface(surface, renderer.executor) { surface.release() }
                }
                provider.unbindAll()
                val selector = when (facing) {
                    CameraFacing.FRONT -> CameraSelector.DEFAULT_FRONT_CAMERA
                    CameraFacing.BACK -> CameraSelector.DEFAULT_BACK_CAMERA
                }
                provider.bindToLifecycle(lifecycleOwner, selector, preview)
            } catch (error: Exception) {
                onError(error)
            }
        }, ContextCompat.getMainExecutor(context))
    }

    fun unbind() {
        unbound = true
        preview?.let { provider?.unbind(it) }
        preview = null
    }
}
