package com.cam2mac.sender.transport

import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put

/**
 * A message on the control stream after `PairingReply` ok: WebRTC signaling and keepalive pings. The JSON matches
 * `ControlMessage` in `Transport/Sources/Transport/ControlMessage.swift` (see `ProtocolFixtures/control-message.json`).
 */
sealed interface ControlMessage {
    data class Offer(val sdp: String) : ControlMessage
    data class Answer(val sdp: String) : ControlMessage
    data class Candidate(val sdp: String, val sdpMid: String?, val sdpMLineIndex: Int) : ControlMessage
    data object Ping : ControlMessage

    fun encode(): ByteArray {
        val json = buildJsonObject {
            when (val message = this@ControlMessage) {
                is Offer -> {
                    put("type", "offer")
                    put("sdp", message.sdp)
                }
                is Answer -> {
                    put("type", "answer")
                    put("sdp", message.sdp)
                }
                is Candidate -> {
                    put("type", "candidate")
                    put("candidate", message.sdp)
                    message.sdpMid?.let { put("sdpMid", it) }
                    put("sdpMLineIndex", message.sdpMLineIndex)
                }
                Ping -> put("type", "ping")
            }
        }
        return json.toString().toByteArray(Charsets.UTF_8)
    }

    companion object {
        /** The Mac's limit (`ControlMessage.maximumEncodedSize`); SDP fits well below it. */
        const val MAXIMUM_ENCODED_SIZE = 64 * 1024

        /** Null for messages this version doesn't understand; they are skipped, not fatal. */
        fun decode(bytes: ByteArray): ControlMessage? {
            val json = try {
                Json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject
            } catch (_: SerializationException) {
                return null
            } catch (_: IllegalArgumentException) {
                return null
            }
            return when (json.string("type")) {
                "offer" -> json.string("sdp")?.let(::Offer)
                "answer" -> json.string("sdp")?.let(::Answer)
                "candidate" -> {
                    val sdp = json.string("candidate") ?: return null
                    val index = (json["sdpMLineIndex"] as? JsonPrimitive)?.intOrNull ?: return null
                    Candidate(sdp, json.string("sdpMid"), index)
                }
                "ping" -> Ping
                else -> null
            }
        }

        private fun JsonObject.string(key: String): String? =
            (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
    }
}
