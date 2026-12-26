package app.mailcatcher.android

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal const val OPEN_MAIL = "app.mailcatcher.android.OPEN_MAIL"

internal class Notifications(private val ctx: Context) {
    private val manager = ctx.getSystemService(NotificationManager::class.java)

    fun cancel(routes: List<String>) {
        routes.forEach { manager.cancel(it, 1) }
    }

    fun deliver(vault: Vault, account: Connection, generate: (AlertLedger) -> List<Alert>) {
        var ready = emptyList<Alert>()
        vault.update(account, committed = { ready.forEach(::post) }) { options ->
            ready = generate(AlertLedger(options))
        }
    }

    private fun post(alert: Alert) {
        if (Build.VERSION.SDK_INT >= 33 &&
            ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return
        val kind = alert.kind
        manager.createNotificationChannel(NotificationChannel(kind.channel, kind.title, NotificationManager.IMPORTANCE_HIGH))
        val intent = Intent(ctx, MainActivity::class.java).apply {
            action = OPEN_MAIL
            data = Uri.Builder().scheme("mailcatcher").authority("notice").appendPath(alert.route).build()
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val tap = PendingIntent.getActivity(ctx, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT)
        val notification = Notification.Builder(ctx, kind.channel)
            .setContentTitle("Mailcatcher")
            .setContentText(if (kind == AlertKind.MAIL) "New email captured" else "A test run needs attention")
            .setVisibility(Notification.VISIBILITY_PRIVATE).setSmallIcon(R.drawable.ic_notification)
            .setContentIntent(tap).setAutoCancel(true).setOnlyAlertOnce(true).build()
        manager.notify(alert.route, 1, notification)
    }
}

internal fun online() = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

class IssueWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    companion object {
        private const val WORK = "run-issues" // Retain the previous job's name when upgrading.
        fun schedule(context: Context, enabled: Boolean) {
            val jobs = WorkManager.getInstance(context)
            if (!enabled) {
                jobs.cancelUniqueWork(WORK)
                return
            }
            val work = PeriodicWorkRequestBuilder<IssueWorker>(15, TimeUnit.MINUTES)
                .setConstraints(online()).build()
            jobs.enqueueUniquePeriodicWork(WORK, ExistingPeriodicWorkPolicy.UPDATE, work)
        }
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val ctx = applicationContext
        val vault = Vault(ctx)
        try {
            val account = vault.account() ?: return@withContext Result.success()
            val options = vault.settings(account) ?: return@withContext Result.success()
            if (!options.notificationsEnabled) return@withContext Result.success()
            val inbox = Relay(account).inbox()
            val recent = inbox.retained()
            if (inbox.fleet.mode == "relay" && options.optBoolean("newMail") &&
                (options.optBoolean("androidPending") || options.needsRegistration())
            ) DeviceRegistration.schedule(ctx)
            Notifications(ctx).deliver(vault, account) { it.poll(recent, System.currentTimeMillis()) }
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.retry()
        }
    }
}
