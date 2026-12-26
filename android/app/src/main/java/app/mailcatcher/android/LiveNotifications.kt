package app.mailcatcher.android

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal enum class LiveState { CONNECTING, CONNECTED, FALLBACK, DEVICE }
internal data class LivePage(val cursor: String, val messageIds: List<String>)
internal data class LiveSession(val account: Connection, val installation: String)

internal fun JSONObject.acceptsInstallation(id: String) =
    id.isNotBlank() && optBoolean("newMail") && id == str("installationId")

internal fun JSONObject.registeredInstallations(): List<String> {
    val current = str("installationId").takeIf { it.isNotBlank() && optBoolean("pushAttempted") }
    return (listOfNotNull(current) + list("deletePush")).distinct()
}

// This loop belongs to the visible activity. It has no background service or scheduled live job.
internal suspend fun followLive(
    relay: Relay,
    installation: String,
    initialCursor: String?,
    register: suspend () -> Boolean,
    onPage: suspend (LivePage) -> Unit,
    status: (LiveState) -> Unit,
    pause: suspend (Long) -> Unit = { delay(it) },
) {
    var cursor = initialCursor
    var registered = false
    var retry = 2_000L
    var idle = 1_000L
    status(LiveState.CONNECTING)
    while (currentCoroutineContext().isActive) {
        try {
            if (!registered) {
                if (!register()) return
                currentCoroutineContext().ensureActive()
                registered = true
                status(LiveState.CONNECTED)
            }
            val start = System.nanoTime()
            val page = relay.events(installation, cursor)
            val elapsed = (System.nanoTime() - start) / 1_000_000
            currentCoroutineContext().ensureActive()
            onPage(page)
            status(LiveState.CONNECTED)
            val noProgress = page.messageIds.isEmpty() || page.cursor == cursor
            cursor = page.cursor
            retry = 2_000L
            if (noProgress && elapsed < 1_000) {
                // A relay or proxy that answers immediately must not cause a tight polling loop.
                pause(idle)
                idle = (idle * 2).coerceAtMost(8_000L)
            } else {
                idle = 1_000L
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            status(LiveState.FALLBACK)
            val code = (e as? RequestFailure)?.code
            if (registered && code == 400 && !cursor.isNullOrEmpty()) {
                // Retry an expired cursor from the beginning. Keep the existing message ledger.
                cursor = null
                onPage(LivePage("", emptyList()))
            } else if (code != 429) {
                registered = false
            }
            if (code in setOf(404, 405, 503)) retry = retry.coerceAtLeast(15_000L)
            pause(retry)
            retry = (retry * 2).coerceAtMost(60_000L)
        }
    }
}

/** PUT and DELETE share a lock, including removal after a pairing has been cleared. */
internal object DeliveryRegistrations {
    private val lock = Mutex()

    suspend fun register(vault: Vault, session: LiveSession): Boolean = withContext(Dispatchers.IO) {
        val (account, id) = session
        lock.withLock {
            currentCoroutineContext().ensureActive()
            var active = false
            vault.update(account) {
                active = it.acceptsInstallation(id) && it.deliveryMode(PushAdapter.enabled) != DeliveryMode.DEVICE
                if (active) {
                    it.put("pushAttempted", true)
                    if (!PushAdapter.enabled) it.clearDeviceRegistration()
                }
            }
            if (!active) return@withLock false
            // Finish this single bounded PUT before another coroutine can issue the matching DELETE.
            withContext(NonCancellable) {
                Relay(account).registerLive(id)
                val retained = vault.settings(account)?.acceptsInstallation(id) == true
                if (!retained) runCatching { Relay(account).removePush(id) }
                retained
            }
        }
    }

    suspend fun registerAndroid(context: Context, vault: Vault, session: LiveSession): Boolean = lock.withLock {
        val (account, id) = session
        var active = false
        vault.update(account) {
            active = it.acceptsInstallation(id) && it.needsRegistration()
            if (active) it.put("androidAttempted", true)
        }
        if (!active) return@withLock true
        try {
            // register() completes without a target. Only onRegistered can provide the FID.
            PushAdapter.register(context)
            val current = vault.settings(account)
            // WorkManager retries if the process stops before the asynchronous callback arrives.
            current == null || !current.acceptsInstallation(id) || !current.needsRegistration()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            vault.update(account) { it.recordRegistration(id, false) }
            DeviceRegistration.changed()
            false
        }
    }

    suspend fun uploadFid(vault: Vault, session: LiveSession): Boolean = lock.withLock {
        val (account, id) = session
        var fid = ""
        vault.update(account) {
            if (it.acceptsInstallation(id) && it.optBoolean("androidPending")) {
                fid = it.str("androidFid")
                if (fid.isNotBlank()) it.put("pushAttempted", true)
            }
        }
        if (fid.isBlank()) return@withLock true
        try {
            withContext(NonCancellable) {
                Relay(account).registerAndroid(id, fid)
                var retained = false
                vault.update(account) {
                    retained = it.acceptsInstallation(id)
                    // A rotated FID has its own upload queued. Don't acknowledge it prematurely.
                    if (retained) it.finishFidUpload(id, fid, true)
                }
                if (!retained) runCatching { Relay(account).removePush(id) }
            }
            true
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            vault.update(account) { it.finishFidUpload(id, fid, false) }
            false
        } finally {
            DeviceRegistration.changed()
        }
    }

    suspend fun unregister(context: Context, vault: Vault) = lock.withLock {
        // A newer pairing may have opted in since this cleanup job was enqueued.
        if (!vault.options().optBoolean("newMail")) PushAdapter.unregister(context)
    }

    suspend fun remove(account: Connection, id: String) = lock.withLock {
        try {
            Relay(account).removePush(id)
        } catch (e: RequestFailure) {
            if (e.code != 404) throw e
        }
    }
}

// Only removal can be deferred after opting out. This job never registers or opens an event feed.
class UnsubscribeWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    companion object {
        fun schedule(context: Context) {
            val work = OneTimeWorkRequestBuilder<UnsubscribeWorker>().setConstraints(online()).build()
            WorkManager.getInstance(context).enqueueUniqueWork("remove-installations", ExistingWorkPolicy.REPLACE, work)
        }
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        try {
            val vault = Vault(applicationContext)
            val c = vault.account() ?: return@withContext Result.success()
            val options = vault.settings(c) ?: return@withContext Result.success()
            for (old in options.list("deletePush")) {
                if (options.acceptsInstallation(old)) continue
                DeliveryRegistrations.remove(c, old)
                vault.update(c) { it.put("deletePush", JSONArray(it.list("deletePush") - old)) }
            }
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Result.retry()
        }
    }
}
