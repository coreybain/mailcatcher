package app.mailcatcher.android

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.concurrent.TimeUnit

internal enum class DeliveryMode { PENDING, DEVICE, LIVE }

internal fun JSONObject.deliveryMode(configured: Boolean): DeliveryMode = when {
    !configured -> DeliveryMode.LIVE
    !has("androidRegistered") -> DeliveryMode.PENDING
    optBoolean("androidRegistered") -> DeliveryMode.DEVICE
    else -> DeliveryMode.LIVE
}

internal fun JSONObject.recordRegistration(installation: String, registered: Boolean): Boolean {
    if (!acceptsInstallation(installation)) return false
    put("androidRegistered", registered)
    put("androidUpdated", System.currentTimeMillis())
    if (registered) remove("liveCursor")
    return true
}

internal fun JSONObject.clearDeviceRegistration() {
    remove("androidRegistered")
    remove("androidAttempted")
    remove("androidUpdated")
    remove("androidFid")
    remove("androidPending")
    remove("androidReceived")
}

internal enum class FidUpload { NONE, KEEP, REPLACE }

private val refreshInterval = TimeUnit.HOURS.toMillis(12)

internal fun JSONObject.needsRegistration(now: Long = System.currentTimeMillis()) =
    str("androidFid").isBlank() || now - optLong("androidReceived") !in 0L until refreshInterval

/** Only an opted-in pairing that requested SDK registration can accept its callback. */
internal fun JSONObject.acceptFid(fid: String, now: Long = System.currentTimeMillis()): FidUpload {
    val installation = str("installationId")
    if (!acceptsInstallation(installation) || !optBoolean("androidAttempted") || fid.isBlank()) return FidUpload.NONE
    val rotated = fid != str("androidFid")
    put("androidReceived", now)
    if (!rotated && !optBoolean("androidPending") && optBoolean("androidRegistered") &&
        now - optLong("androidUpdated") in 0L until refreshInterval) return FidUpload.NONE
    put("androidFid", fid)
    put("androidPending", true)
    return if (rotated) FidUpload.REPLACE else FidUpload.KEEP
}

internal fun JSONObject.finishFidUpload(installation: String, fid: String, success: Boolean): Boolean {
    if (fid != str("androidFid") || !recordRegistration(installation, success)) return false
    put("androidPending", !success)
    return true
}

internal data class DeviceAlert(val installation: String, val message: String) {
    companion object {
        fun parse(fields: Map<*, *>): DeviceAlert? {
            if (fields.size != 2) return null
            val id = fields["installationId"] as? String ?: return null
            val message = fields["messageId"] as? String ?: return null
            if (id.isBlank() || !message.validCaptureId()) return null
            return DeviceAlert(id, message)
        }
    }
}

// The service's callback runs on a worker thread. Keep the cold path local and short.
internal fun receiveDeviceAlert(context: Context, fields: Map<*, *>) {
    val payload = DeviceAlert.parse(fields) ?: return
    try {
        val vault = Vault(context)
        val account = vault.account() ?: return
        Notifications(context).deliver(vault, account) { it.device(payload) }
    } catch (_: Exception) {
        // The next scheduled inbox check can recover a capture if the vault was unavailable.
    }
}

/** Job data names the operation. Identifiers and credentials stay in the encrypted vault. */
class DeviceRegistration(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    companion object {
        private const val WORK = "android-delivery"
        private const val UPLOAD = "android-delivery-upload"
        private const val CLEAR = "android-delivery-unregister"
        private val revision = MutableStateFlow(0L)

        internal fun changed() = revision.update { it + 1 }

        internal fun modes(vault: Vault, session: LiveSession) = revision.map {
            withContext(Dispatchers.IO) {
                vault.settings(session.account)?.takeIf { it.acceptsInstallation(session.installation) }
                    ?.deliveryMode(PushAdapter.enabled)
            }
        }.distinctUntilChanged()

        private fun queue(context: Context, name: String, policy: ExistingWorkPolicy) {
            if (!PushAdapter.enabled) return
            val work = OneTimeWorkRequestBuilder<DeviceRegistration>()
                .setInputData(workDataOf("action" to name)).setConstraints(online()).build()
            WorkManager.getInstance(context).enqueueUniqueWork(name, policy, work)
        }

        internal fun schedule(context: Context) = queue(context, WORK, ExistingWorkPolicy.KEEP)

        internal fun received(context: Context, fid: String) {
            try {
                val vault = Vault(context)
                val c = vault.account() ?: return
                var upload = FidUpload.NONE
                vault.update(c) { upload = it.acceptFid(fid) }
                when (upload) {
                    FidUpload.NONE -> Unit
                    FidUpload.KEEP -> queue(context, UPLOAD, ExistingWorkPolicy.KEEP)
                    FidUpload.REPLACE -> queue(context, UPLOAD, ExistingWorkPolicy.REPLACE)
                }
            } catch (_: Exception) {
                // A pending registration job and periodic sync recover interrupted callbacks.
            }
        }

        internal fun stop(context: Context, unregister: Boolean) {
            if (!PushAdapter.enabled) return
            val jobs = WorkManager.getInstance(context)
            jobs.cancelUniqueWork(WORK)
            jobs.cancelUniqueWork(UPLOAD)
            if (unregister) queue(context, CLEAR, ExistingWorkPolicy.REPLACE)
        }
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        if (!PushAdapter.enabled) return@withContext Result.success()
        val vault = Vault(applicationContext)
        try {
            val action = inputData.getString("action")
            if (action == CLEAR) {
                DeliveryRegistrations.unregister(applicationContext, vault)
                return@withContext Result.success()
            }
            val account = vault.account() ?: return@withContext Result.success()
            val options = vault.settings(account) ?: return@withContext Result.success()
            val id = options.str("installationId")
            if (!options.acceptsInstallation(id) || vault.inbox()?.fleet?.mode != "relay") {
                return@withContext Result.success()
            }
            val session = LiveSession(account, id)
            if (action == UPLOAD) {
                return@withContext if (DeliveryRegistrations.uploadFid(vault, session)) Result.success() else Result.retry()
            }
            if (options.optBoolean("androidPending")) queue(applicationContext, UPLOAD, ExistingWorkPolicy.KEEP)
            if (!options.needsRegistration()) return@withContext Result.success()
            if (DeliveryRegistrations.registerAndroid(applicationContext, vault, session)) Result.success() else Result.retry()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Result.retry()
        }
    }
}
