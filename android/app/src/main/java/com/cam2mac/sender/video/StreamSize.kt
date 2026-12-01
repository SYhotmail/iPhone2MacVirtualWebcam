package com.cam2mac.sender.video

import android.media.MediaCodecInfo.CodecProfileLevel
import android.util.Size

/**
 * Portrait sizes the phone can stream: the camera's full 4:3 view, upright. The Mac fits any size into its
 * virtual camera.
 */
enum class StreamSize(val width: Int, val height: Int, val hevcLevel: Int) {
    SMALL(480, 640, CodecProfileLevel.HEVCMainTierLevel3),
    MEDIUM(720, 960, CodecProfileLevel.HEVCMainTierLevel31),
    LARGE(1080, 1440, CodecProfileLevel.HEVCMainTierLevel4);

    val title get() = "$width x $height"

    /** The camera buffer to ask for: the same 4:3 view in the sensor's landscape orientation. */
    val cameraSize get() = Size(height, width)

    /** `VideoEncoder.targetBitRate` for 720x1280 on the iPhone (2.8 Mbps), scaled by pixel count. */
    val bitRate get() = (2_800_000L * width * height / (720 * 1280)).toInt().coerceAtLeast(1_000_000)
}

enum class CameraFacing(val title: String) {
    FRONT("Front"),
    BACK("Back"),
}
