package app.mailcatcher.android

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.jsoup.safety.Cleaner
import org.jsoup.safety.Safelist

internal fun JSONObject.str(key: String) = if (isNull(key)) "" else optString(key)
private fun JSONObject.strings(key: String): List<String> {
    val array = optJSONArray(key) ?: return emptyList()
    return List(array.length()) { array.optString(it) }
}
internal fun JSONObject.objects(key: String): List<JSONObject> {
    val array = optJSONArray(key) ?: return emptyList()
    return List(array.length()) { array.getJSONObject(it) }
}

internal fun String.instant(): Instant? = runCatching { Instant.parse(this) }.getOrNull()
internal fun Instant.localTime(date: Boolean = false): String {
    val local = atZone(ZoneId.systemDefault())
    val format = if (date || local.toLocalDate() != java.time.LocalDate.now()) "MMM d, HH:mm" else "HH:mm"
    return DateTimeFormatter.ofPattern(format).format(local)
}

internal fun Number.quantity(singular: String, plural: String = singular + "s"): String =
    "$this " + if (toLong() == 1L) singular else plural

internal fun Long.asSize(): String = when {
    this < 1_000 -> "$this B"
    this < 1_000_000 -> String.format(Locale.ROOT, "%.1f KB", this / 1_000.0)
    else -> String.format(Locale.ROOT, "%.1f MB", this / 1_000_000.0)
}

internal data class Finding(
    val severity: String,
    val rule: String,
    val location: String,
    val message: String,
    val fix: String,
)

internal data class Attachment(
    val name: String,
    val type: String,
    val size: Long,
    val cid: String,
    val data: String,
)

internal data class Part(val location: String, val type: String, val encoding: String, val charset: String)

internal data class Mail(
    val id: String,
    val project: String,
    val workstation: String,
    val run: String,
    val runName: String,
    val captured: Instant,
    val subject: String,
    val from: String,
    val to: String,
    val replyTo: String,
    val mailFrom: String,
    val recipients: List<String>,
    val template: String,
    val experiment: String,
    val tags: List<String>,
    val headers: Map<String, List<String>>,
    val text: String,
    val html: String,
    val source: String,
    val sourceBytes: String,
    val parts: List<Part>,
    val size: Long,
    val smtpMs: Long,
    val links: List<String>,
    val images: Int,
    val attachments: List<Attachment>,
    val findings: List<Finding>,
    val imageHosts: List<String> = emptyList(),
    val projectSender: String = "",
    val styles: Styles = Styles(),
) {
    val title get() = subject.ifBlank { "No subject" }
    val displayProject get() = project.ifBlank { "Unsorted" }
    val origin get() = listOfNotNull(workstation.takeIf { it.isNotBlank() }, run.takeIf { it.isNotBlank() }?.let { runName.ifBlank { "Run $it" } }).joinToString("  ·  ")
    val issues get() = findings.filter { it.severity == "error" || it.severity == "warning" }
    val errors get() = findings.count { it.severity == "error" }
    val warnings get() = findings.count { it.severity == "warning" }
    val hasExperiment get() = run.isNotBlank() && experiment.isNotBlank()

    companion object {
        fun parse(row: JSONObject): Mail {
            val headers = row.optJSONObject("headers") ?: JSONObject()
            return Mail(
                row.getString("id"), row.str("project"), row.str("workstation"), row.str("run"), row.str("runName"),
                Instant.parse(row.getString("capturedAt")), row.str("subject"), row.str("from"),
                row.str("to"), row.str("replyTo"), row.str("mailFrom"), row.strings("rcptTo"),
                row.str("template"), row.str("experiment"), row.strings("tags"),
                headers.keys().asSequence().associateWith { headers.strings(it) },
                row.str("text"), row.str("html"), row.str("source"), row.str("sourceBytes"),
                row.objects("parts").map { Part(it.str("location"), it.str("type"), it.str("encoding"), it.str("charset")) },
                row.optLong("size"),
                row.optLong("smtpMillis"), row.strings("links").distinct(), row.optInt("images"),
                row.objects("attachments").map { Attachment(it.str("name"), it.str("type"), it.optLong("size"), it.str("cid"), it.str("data")) },
                row.objects("findings").map { Finding(it.str("severity"), it.str("rule"), it.str("location"), it.str("message"), it.str("fix")) },
                row.strings("imageHosts").distinct(), row.str("projectSender"), Styles.parse(row.optJSONObject("styles")),
            )
        }
    }
}

internal data class Station(
    val name: String,
    val seen: Instant?,
    val sync: Instant?,
    val pending: Int,
    val expiredUploads: Long,
    val id: String = name,
)
internal fun JSONObject.projectRules() = optJSONObject("projects")?.let { rules ->
    rules.keys().asSequence().associateWith { rules.strings(it) }
}

private fun JSONObject.projectSettings(): Map<String, ProjectSettings> {
    val rows = optJSONObject("projectSettings") ?: return emptyMap()
    return rows.keys().asSequence().mapNotNull { name ->
        rows.optJSONObject(name)?.let { name to ProjectSettings.parse(it) }
    }.toMap()
}

internal data class Fleet(
    val name: String,
    val mode: String,
    val smtp: String,
    val pending: Int,
    val expiredUploads: Long,
    val retentionSeconds: Long,
    val workstations: List<Station>,
    val readers: List<Station> = emptyList(),
    val deviceID: String = "",
    val webbuildr: Boolean = false,
    val projects: Map<String, List<String>>? = null,
    val settings: Map<String, ProjectSettings> = emptyMap(),
    val saved: Set<String> = emptySet(),
    val trashed: Set<String> = emptySet(),
) {
    /** Always keep the exact project name for filters and requests. The title is for display. */
    fun title(project: String) = settings[project]?.displayName.orEmpty().ifBlank { project }
    /**
     * Every message expires with the service, including saved mail. The relay applies a project's shorter
     * retention through the trashed IDs, so mail that someone saved or restored stays visible here.
     */
    fun keeps(mail: Mail, now: Long = System.currentTimeMillis()) =
        mail.id !in trashed && mail.captured.toEpochMilli() > now - retentionSeconds * 1000
    val retentionLabel get() = when {
        retentionSeconds % 3600 == 0L -> (retentionSeconds / 3600).quantity("hour")
        retentionSeconds % 60 == 0L -> (retentionSeconds / 60).quantity("minute")
        else -> retentionSeconds.quantity("second")
    }
    val hasExpiredUploads get() = expiredUploads > 0 || workstations.any { it.expiredUploads > 0 }
    val partial get() = hasExpiredUploads || pending > 0 || workstations.any { it.pending > 0 }

    companion object {
        private fun station(it: JSONObject) = Station(
            it.str("name"), it.str("lastSeen").instant(), it.str("lastSync").instant(),
            it.optInt("pending"), it.optLong("expiredUploads").coerceAtLeast(0), it.str("id").ifBlank { it.str("name") }
        )
        fun parse(row: JSONObject) = Fleet(
            row.str("name"), row.str("mode"), row.str("smtp"), row.optInt("pending"),
            row.optLong("expiredUploads").coerceAtLeast(0),
            row.optLong("retentionSeconds", row.optLong("retentionHours", 24).coerceIn(1, 24 * 365) * 3600)
                .coerceIn(0, 365L * 86400),
            row.objects("workstations").map(::station),
            row.objects("readers").map(::station), row.str("deviceID"), row.optBoolean("webbuildr"),
            row.projectRules(), row.projectSettings(),
            row.strings("savedIDs").toSet(), row.strings("trashedIDs").toSet(),
        )
    }
}

internal data class MailFilter(
    val text: String = "",
    val project: String? = null,
    val station: String? = null,
    val tags: Set<String> = emptySet(),
    val issuesOnly: Boolean = false,
) {
    val count get() = tags.size + listOfNotNull(project, station, true.takeIf { issuesOnly }).size
    /** Keeps the other filters unless the edit moves the reader to a different project. */
    fun afterEditing(name: String, removed: Boolean) = when {
        removed -> if (project == name) copy(project = null) else this
        project == name -> this
        else -> MailFilter(project = name)
    }
    fun matches(m: Mail, title: String = m.displayProject): Boolean {
        if (issuesOnly && m.issues.isEmpty()) return false
        if (project != null && project != m.displayProject) return false
        if (station != null && station != m.workstation) return false
        if (!m.tags.containsAll(tags)) return false
        return text.isBlank() || (listOf(m.title, m.to, m.from, title, m.displayProject, m.workstation, m.run, m.runName, m.experiment) + m.tags)
            .any { it.contains(text.trim(), ignoreCase = true) }
    }
}

internal fun matchPair(anchor: Mail, messages: List<Mail>): Pair<Mail, Mail> {
    require(anchor.hasExperiment) { "Choose an email with a run and an experiment." }
    val group = messages.filter {
        it.experiment == anchor.experiment && it.project == anchor.project && it.run == anchor.run && it.workstation == anchor.workstation
    }
    fun variant(tag: String): Mail {
        val found = group.filter { tag in it.tags }
        require(found.size == 1) { "$tag matches ${found.size} messages. Assign that tag to one email in this run." }
        return found.single()
    }
    val a = variant("variant-a")
    val b = variant("variant-b")
    require(a.id != b.id) { "Both variant tags belong to one email. Choose two different emails." }
    return a to b
}

internal fun serverOrigin(raw: String, debug: Boolean = BuildConfig.DEBUG): String {
    val parsed = raw.trim().toHttpUrlOrNull()
    require(parsed != null && parsed.username.isEmpty() && parsed.password.isEmpty() &&
        parsed.query == null && parsed.fragment == null && parsed.encodedPath == "/") {
        "Enter the relay address with its scheme and host, without a path."
    }
    require(parsed.isHttps || (debug && parsed.host in setOf("127.0.0.1", "localhost", "10.0.2.2"))) {
        "Use HTTPS to connect to this server."
    }
    return parsed.toString().trimEnd('/')
}

internal fun String.webUrl() = toHttpUrlOrNull()?.takeIf { it.username.isEmpty() && it.password.isEmpty() }
internal fun String.isLocalLink() = webUrl()?.host?.let { it == "localhost" || it == "127.0.0.1" || it == "::1" } == true
internal fun mappedPreview(link: String, origin: String): String? {
    val original = link.webUrl() ?: return null
    if (!link.isLocalLink()) return null
    val server = runCatching { serverOrigin(origin, false) }.getOrNull()?.webUrl() ?: return null
    return server.newBuilder().encodedPath(original.encodedPath).encodedQuery(original.encodedQuery)
        .encodedFragment(original.encodedFragment).build().toString()
}

// What the email's own style blocks and body tag add. The relay has already dropped anything that could load or cover something.
internal data class Styles(val css: String = "", val body: Map<String, String> = emptyMap()) {
    companion object {
        fun parse(row: JSONObject?): Styles {
            val body = row?.optJSONObject("body") ?: JSONObject()
            // A style block cannot hold a "<", so nothing in it can close it early.
            return Styles(row?.str("css").orEmpty().takeUnless { '<' in it }.orEmpty(),
                body.keys().asSequence().filter { it in setOf("align", "bgcolor", "class", "dir", "id", "style") }.associateWith { body.str(it) })
        }
    }
}

// Only the relay fragment goes into the body. Do not inherit a sender's base URL or document policy.
internal fun safeHtml(fragment: String, styles: Styles = Styles()): String {
    val allowed = Safelist.relaxed()
        .addTags("div", "span", "center", "section", "header", "footer", "main", "article", "figure", "figcaption", "small", "font")
        .addAttributes(":all", "style", "align", "width", "height", "bgcolor", "valign", "dir", "class", "id")
        .addAttributes("table", "cellpadding", "cellspacing", "role")
        .addAttributes("font", "color", "size", "face")
        .removeAttributes("a", "href")
        .addProtocols("img", "src", "data")
    val cleaned = Cleaner(allowed).clean(Jsoup.parseBodyFragment(fragment))
    cleaned.select("img").forEach {
        val src = it.attr("src")
        if (!Regex("^data:image/(?:jpeg|png|gif|webp);base64,", RegexOption.IGNORE_CASE).containsMatchIn(src)) it.removeAttr("src")
    }
    cleaned.outputSettings().prettyPrint(false)
    styles.body.forEach { (key, value) -> cleaned.body().attr(key, value) }
    return """<!doctype html><html><head><meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <style>html{color-scheme:light}body{margin:0;background:white;color:#172037;font:16px/1.45 system-ui;overflow-wrap:anywhere}img{max-width:100%;height:auto}table{max-width:100%}a{color:#1155aa}</style>
      <style>${styles.css}</style><style>@layer app{html,body{height:auto!important;min-height:0!important;max-height:none!important;overflow:visible!important}}</style>
      </head>${cleaned.body().outerHtml()}</html>"""
}

internal fun Mail.readableText(): String = text.ifBlank { Jsoup.parseBodyFragment(html).text() }

internal fun Mail.quickValue(): String? {
    val content = readableText()
    return Regex("""(?i)\b(?:booking reference|reference|order number|order id)\s*[:#]?\s*([a-z0-9-]{3,32})\b""")
        .find(content)?.groupValues?.get(1)
}

internal fun JSONArray.toMails() = List(length()) { Mail.parse(getJSONObject(it)) }

// This is an estimate for the preview only. It never rewrites or submits the original MIME source.
internal data class FixPreview(val text: String, val previews: List<Pair<String, String>>, val estimatedBytes: Long)

internal fun simulateFixes(mail: Mail, mappings: Map<String, String>): FixPreview {
    val previews = mail.links.mapNotNull { link ->
        val origin = mappings[link] ?: return@mapNotNull null
        mappedPreview(link, origin)?.let { link to it }
    }
    val text = if (mail.text.isBlank() && mail.html.isNotBlank()) {
        Jsoup.parseBodyFragment(mail.html).body().wholeText().lines()
            .map(String::trim).filter(String::isNotBlank).joinToString("\r\n").ifEmpty { mail.readableText() }
    } else ""
    val textBytes = if (text.isNotEmpty()) {
        ("Content-Type: text/plain; charset=utf-8\r\n\r\n" + text + "\r\n").toByteArray().size
    } else 0
    val difference = previews.sumOf { (url, replacement) ->
        replacement.toByteArray().size - url.toByteArray().size
    }
    return FixPreview(text, previews, (mail.size + textBytes + difference).coerceAtLeast(0))
}


internal fun Mail.ensureTarget(expected: String, retentionSeconds: Long, now: Instant = Instant.now()): Mail {
    if (id != expected || !captured.plusSeconds(retentionSeconds).isAfter(now)) throw RequestFailure(404)
    return this
}
