package com.cam2mac.sender.video

import android.util.Size

/**
 * Portrait sizes the phone can stream: the camera's full 4:3 view, upright. The Mac fits any size into its
 * virtual camera.
 */
enum class StreamSize(val width: Int, val height: Int) {
    SMALL(480, 640),
    MEDIUM(720, 960),
    LARGE(1080, 1440);

    val title get() = "$width x $height"

    /** The camera buffer to ask for: the same 4:3 view in the sensor's landscape orientation. */
    val cameraSize get() = Size(height, width)
}

enum class CameraFacing(val title: String) {
    FRONT("Front"),
    BACK("Back"),
}
