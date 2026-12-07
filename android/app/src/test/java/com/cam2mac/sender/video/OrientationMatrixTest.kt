package com.cam2mac.sender.video

import org.junit.Assert.assertArrayEquals
import org.junit.Test

/** The crop and orientation of camera frames ([GlFrameRenderer.orientationMatrix]). */
class OrientationMatrixTest {
    /** Where output texture coordinate ([u], [v]) samples the camera buffer, before the SurfaceTexture transform. */
    private fun FloatArray.map(u: Float, v: Float) = floatArrayOf(this[0] * u + this[4] * v + this[12], this[1] * u + this[5] * v + this[13])

    private fun matrix(rotation: Int, width: Int, height: Int, outputAspect: Float, textureTurnsSideways: Boolean = false) =
        FloatArray(16).also {
            GlFrameRenderer.orientationMatrix(it, rotation, mirror = false, width, height, outputAspect, textureTurnsSideways)
        }

    @Test
    fun textureRotatedPortraitFrameIsNotCropped() {
        // A 4:3 landscape sensor buffer that the SurfaceTexture turns upright is 3:4, like the 3:4 output: no crop.
        val m = matrix(rotation = 0, width = 1440, height = 1080, outputAspect = 1080f / 1440, textureTurnsSideways = true)
        assertArrayEquals(floatArrayOf(0f, 0f), m.map(0f, 0f), 1e-6f)
        assertArrayEquals(floatArrayOf(1f, 1f), m.map(1f, 1f), 1e-6f)
    }

    @Test
    fun textureRotatedFrameIsCroppedToAWiderOutput() {
        // Upright 3:4 into a 16:9 output keeps the full width and crops top and bottom.
        val m = matrix(rotation = 0, width = 1440, height = 1080, outputAspect = 16f / 9, textureTurnsSideways = true)
        val crop = (1080f / 1440) / (16f / 9)
        assertArrayEquals(floatArrayOf(0f, 0.5f - crop / 2), m.map(0f, 0f), 1e-6f)
        assertArrayEquals(floatArrayOf(1f, 0.5f + crop / 2), m.map(1f, 1f), 1e-6f)
    }

    @Test
    fun shaderRotatedPortraitFrameIsNotCropped() {
        // Same frame rotated by the shader instead: a quarter turn, still no crop.
        val m = matrix(rotation = 90, width = 1440, height = 1080, outputAspect = 1080f / 1440)
        val corners = listOf(m.map(0f, 0f), m.map(1f, 1f)).flatMap { it.toList() }
        for (value in corners) assert(value in -1e-6f..1f + 1e-6f && (value < 1e-6f || value > 1f - 1e-6f)) { "cropped: $corners" }
    }
}
