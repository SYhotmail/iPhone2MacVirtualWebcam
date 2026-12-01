package com.cam2mac.sender.video

import android.content.Context
import android.util.Size
import android.view.Surface
import androidx.camera.core.CameraSelector
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner

/** Feeds the front camera into [renderer]'s SurfaceTexture through a CameraX Preview use case. */
class CameraPipeline(private val context: Context, private val renderer: GlFrameRenderer) {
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
                                    Size(1280, 960), // 4:3: the whole sensor; 16:9 crops its top and bottom.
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
                            // portrait, so nothing is left to rotate.
                            renderer.setTransform(rotationDegrees = 0, mirror = false)
                        } else {
                            renderer.setTransform(info.rotationDegrees, mirror = true)
                        }
                    }
                    val surface = Surface(renderer.cameraTexture)
                    request.provideSurface(surface, renderer.executor) { surface.release() }
                }
                provider.unbindAll()
                provider.bindToLifecycle(lifecycleOwner, CameraSelector.DEFAULT_FRONT_CAMERA, preview)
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
