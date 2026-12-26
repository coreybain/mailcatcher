package app.mailcatcher.android

import android.annotation.SuppressLint
import android.content.Context
import com.google.android.gms.tasks.Tasks
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.util.concurrent.TimeUnit

/** Receive-only adapter. All registration and delivery decisions belong to the app. */
internal object PushAdapter {
    val enabled = true

    private fun client(context: Context): FirebaseMessaging {
        checkNotNull(FirebaseApp.initializeApp(context.applicationContext))
        return FirebaseMessaging.getInstance()
    }

    fun register(context: Context) {
        Tasks.await(client(context).register(), 15, TimeUnit.SECONDS)
    }

    fun unregister(context: Context) {
        Tasks.await(client(context).unregister(), 15, TimeUnit.SECONDS)
    }
}

// This lint rule predates FID support. onRegistered handles initial registration and rotation.
@SuppressLint("MissingFirebaseInstanceTokenRefresh")
class WebbuildrMessageService : FirebaseMessagingService() {
    override fun onRegistered(installationId: String) {
        // This callback supplies the opaque FID. It never triggers another SDK registration.
        DeviceRegistration.received(applicationContext, installationId)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        if (message.notification != null || message.originalPriority != RemoteMessage.PRIORITY_HIGH) return
        receiveDeviceAlert(applicationContext, message.data)
    }
}
