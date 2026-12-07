package com.cam2mac.sender.settings

import android.content.Context
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.cam2mac.sender.video.CameraFacing
import com.cam2mac.sender.video.StreamSize
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

/** The stream settings the home screen offers, like the iPhone app's. */
data class StreamSettings(
    val camera: CameraFacing = CameraFacing.FRONT,
    val streamSize: StreamSize = StreamSize.MEDIUM,
    val autoStart: Boolean = false,
    /** Connects here instead of finding the Mac through Bonjour when not blank. */
    val manualHost: String = "",
    val manualPort: String = "",
    /** Sends silence instead of the microphone. */
    val microphoneMuted: Boolean = false,
)

private val Context.settingsDataStore by preferencesDataStore(name = "settings")

class SenderSettings(context: Context) {
    private val dataStore = context.applicationContext.settingsDataStore

    val settings: Flow<StreamSettings> = dataStore.data.map { it.toSettings() }

    suspend fun update(transform: (StreamSettings) -> StreamSettings) {
        dataStore.edit { preferences ->
            val new = transform(preferences.toSettings())
            preferences[Keys.CAMERA] = new.camera.name
            preferences[Keys.SIZE] = new.streamSize.name
            preferences[Keys.AUTO_START] = new.autoStart
            preferences[Keys.HOST] = new.manualHost
            preferences[Keys.PORT] = new.manualPort
            preferences[Keys.MICROPHONE_MUTED] = new.microphoneMuted
        }
    }

    private fun Preferences.toSettings() = StreamSettings(
        camera = this[Keys.CAMERA]?.let { name -> CameraFacing.entries.find { it.name == name } } ?: CameraFacing.FRONT,
        streamSize = this[Keys.SIZE]?.let { name -> StreamSize.entries.find { it.name == name } } ?: StreamSize.MEDIUM,
        autoStart = this[Keys.AUTO_START] ?: false,
        manualHost = this[Keys.HOST] ?: "",
        manualPort = this[Keys.PORT] ?: "",
        microphoneMuted = this[Keys.MICROPHONE_MUTED] ?: false,
    )

    private object Keys {
        val CAMERA = stringPreferencesKey("camera")
        val SIZE = stringPreferencesKey("stream_size")
        val AUTO_START = booleanPreferencesKey("auto_start")
        val HOST = stringPreferencesKey("manual_host")
        val PORT = stringPreferencesKey("manual_port")
        val MICROPHONE_MUTED = booleanPreferencesKey("microphone_muted")
    }
}
