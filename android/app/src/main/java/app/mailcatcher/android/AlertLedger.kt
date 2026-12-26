package app.mailcatcher.android

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal enum class AlertKind(val option: String, val channel: String, val title: String) {
    MAIL("newMail", "new-mail", "New mail"),
    ISSUE("alerts", "run-issues", "Run issues"),
}

internal data class Alert(val route: String, val message: String, val kind: AlertKind)

internal fun JSONObject.list(key: String): List<String> {
    val array = optJSONArray(key) ?: return emptyList()
    return List(array.length()) { array.getString(it) }
}

internal val JSONObject.notificationsEnabled get() = AlertKind.entries.any { optBoolean(it.option) }

private val captureId = Regex("[A-Za-z0-9_-]{1,64}")
internal fun String.validCaptureId() = captureId.matches(this)

internal val Mail.runKey: String
    get() = JSONArray(listOf(project, workstation, run)).toString()

internal fun Mail.matchesIssue(options: JSONObject): Boolean =
    run.isNotBlank() && (!options.optBoolean("watchedOnly") || runKey in options.list("watch")) &&
        (errors > 0 || (!options.optBoolean("errorsOnly") && warnings > 0))

internal fun List<Mail>.alertRuns(options: JSONObject): List<String> =
    filter { it.matchesIssue(options) }.map { it.runKey }.distinct()

/** Mutate only inside a Vault.update transaction. Device alerts, live updates, polling and taps share this pairing's ledger. */
internal class AlertLedger(private val options: JSONObject) {
    private val routes = options.objects("routes").toMutableList()

    fun change(kind: AlertKind, enabled: Boolean, recent: List<Mail>, now: Long): List<String> {
        if (options.optBoolean(kind.option) == enabled) return emptyList()
        options.put(kind.option, enabled)
        val since = kind.option + "Since"
        if (enabled) {
            options.put(since, now)
            remember("seenMessages", recent.map { it.id })
            if (kind == AlertKind.ISSUE) remember("seenRuns", recent.alertRuns(options))
            else options.put("installationId", UUID.randomUUID().toString())
            return emptyList()
        }

        options.remove(since)
        if (kind == AlertKind.MAIL) {
            val old = options.str("installationId")
            if (old.isNotBlank() && options.optBoolean("pushAttempted")) {
                options.put("deletePush", JSONArray((listOf(old) + options.list("deletePush")).distinct().take(16)))
            }
            options.remove("installationId")
            options.remove("pushAttempted")
            options.remove("liveCursor")
            options.clearDeviceRegistration()
        }
        val removed = routes.filter { it.str("kind") == kind.option }
        routes.removeAll(removed.toSet())
        options.put("routes", JSONArray(routes))
        return removed.map { it.str("route") }
    }

    private fun remember(key: String, newest: List<String>) {
        if (newest.isNotEmpty()) options.put(key, JSONArray((newest + options.list(key)).distinct().take(4096)))
    }

    private fun route(message: String, kind: AlertKind): Alert {
        val id = UUID.randomUUID().toString()
        routes.add(0, JSONObject().put("route", id).put("message", message).put("kind", kind.option))
        // Routes live independently of the inbox window. Intents never contain a message ID.
        options.put("routes", JSONArray(routes.take(4096)))
        return Alert(id, message, kind)
    }

    fun poll(recent: List<Mail>, now: Long): List<Alert> {
        if (!options.notificationsEnabled) return emptyList()
        // Older builds had only an issue switch. Seed those installations without replaying old mail.
        for (kind in AlertKind.entries) {
            val key = kind.option + "Since"
            if (options.optBoolean(kind.option) && !options.has(key)) options.put(key, now)
        }
        val mailSince = options.optLong("newMailSince", Long.MAX_VALUE)
        val issueSince = options.optLong("alertsSince", Long.MAX_VALUE)
        val seen = options.list("seenMessages").toHashSet()
        val runs = options.list("seenRuns").toHashSet()
        val addedRuns = mutableListOf<String>()
        val alerts = mutableListOf<Alert>()
        for (m in recent) {
            if (!m.id.validCaptureId()) continue
            val issue = options.optBoolean("alerts") && m.matchesIssue(options) && runs.add(m.runKey)
            if (issue) addedRuns += m.runKey
            if (!seen.add(m.id)) continue
            val captured = m.captured.toEpochMilli()
            when {
                issue && captured >= issueSince -> alerts += route(m.id, AlertKind.ISSUE)
                options.optBoolean("newMail") && captured >= mailSince -> alerts += route(m.id, AlertKind.MAIL)
            }
        }
        remember("seenRuns", addedRuns)
        remember("seenMessages", recent.map { it.id })
        return alerts
    }

    private fun newMessages(ids: List<String>): List<Alert> {
        val seen = options.list("seenMessages").toHashSet()
        val fresh = ids.filter { it.validCaptureId() && seen.add(it) }
        remember("seenMessages", fresh)
        return fresh.map { route(it, AlertKind.MAIL) }
    }

    fun live(installation: String, page: LivePage): List<Alert> {
        if (!options.acceptsInstallation(installation) || options.optBoolean("androidRegistered")) return emptyList()
        // The cursor, deduplication history and routes commit in the same vault transaction.
        options.put("liveCursor", page.cursor)
        return newMessages(page.messageIds)
    }

    fun device(payload: DeviceAlert): List<Alert> {
        if (!options.acceptsInstallation(payload.installation) || !options.optBoolean("androidRegistered")) {
            return emptyList()
        }
        return newMessages(listOf(payload.message))
    }

    fun consume(route: String): String? {
        val record = routes.find { it.str("route") == route } ?: return null
        routes.remove(record)
        options.put("routes", JSONArray(routes))
        val id = record.str("message")
        return id.takeIf { it.validCaptureId() && options.optBoolean(record.str("kind")) }
    }
}
