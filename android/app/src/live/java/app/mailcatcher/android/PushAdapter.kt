package app.mailcatcher.android

import android.content.Context

/** No transport SDK is linked in live-only builds. */
internal object PushAdapter {
    val enabled = false
    fun register(@Suppress("UNUSED_PARAMETER") context: Context) = Unit
    fun unregister(@Suppress("UNUSED_PARAMETER") context: Context) = Unit
}
