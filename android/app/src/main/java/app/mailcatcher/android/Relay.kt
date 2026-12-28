package app.mailcatcher.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Response
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.TimeUnit

internal class Connection(address: String, val token: String, val pairing: String = java.util.UUID.randomUUID().toString()) {
    val server = serverOrigin(address)
}

internal class RequestFailure(val code: Int) : IOException(when (code) {
    401, 403 -> "Access denied. Check the token or pair this phone again."
    404 -> "The request or message is no longer available."
    410 -> "This pairing request expired. Start a new one."
    429 -> "Too many requests. Please try again shortly."
    else -> "The relay could not complete the request (HTTP $code)."
})

internal data class Approval(val id: String, val name: String, val role: String, val code: String)
internal class Pairing(val id: String, val secret: String, val code: String, val signIn: String? = null)

internal fun webbuildrURL(raw: String, id: String, code: String): String {
    val url = raw.webUrl()
    require(url != null && url.isHttps && url.encodedPath == "/signin/" && url.fragment == null &&
        url.encodedQuery == "request=$id" && id.matches(Regex("[a-zA-Z0-9_-]{22}")) &&
        code.matches(Regex("[0-9]{6}"))) { "Check the Webbuildr sign-in address on your relay." }
    return url.toString()
}
internal class Snapshot(val messages: JSONArray, val status: JSONObject, val time: Long) {
    val fleet = Fleet.parse(status)
    fun retained(now: Long = System.currentTimeMillis()) = messages.toMails()
        .filter { fleet.keeps(it, now) }
}

// No cookies, redirects or HTTP disk cache. The relay token goes only to the configured origin.
internal class Relay(private val connection: Connection) {
    companion object {
        private val client = OkHttpClient.Builder()
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(10, TimeUnit.SECONDS)
            .callTimeout(20, TimeUnit.SECONDS)
            .build()
        // A normal poll may sit at the relay for 15 seconds without receiving any bytes.
        private val liveClient = client.newBuilder()
            .readTimeout(25, TimeUnit.SECONDS)
            .callTimeout(30, TimeUnit.SECONDS)
            .build()
        private const val LIMIT = 24L * 1024 * 1024
    }

    private suspend fun request(
        vararg path: String,
        body: JSONObject? = null,
        method: String = if (body == null) "GET" else "POST",
        bearer: String = connection.token,
        query: Map<String, String> = emptyMap(),
        longPoll: Boolean = false,
    ): JSONObject = suspendCancellableCoroutine { continuation ->
        val url = connection.server.toHttpUrl().newBuilder().addPathSegment("v1")
        path.forEach {
            require(it.isNotEmpty() && it != "." && it != "..") { "Missing or invalid message ID." }
            url.addPathSegment(it)
        }
        query.forEach { (key, value) -> url.addQueryParameter(key, value) }
        val req = Request.Builder().url(url.build())
        if (bearer.isNotEmpty()) {
            require(bearer.all { it.code in 33..126 }) { "The token contains an invalid character." }
            req.header("Authorization", "Bearer $bearer")
        }
        req.method(method, body?.toString()?.toRequestBody("application/json".toMediaType()))
        val call = (if (longPoll) liveClient else client).newCall(req.build())
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                continuation.resumeWith(Result.failure(e))
            }

            override fun onResponse(call: Call, response: Response) {
                continuation.resumeWith(runCatching {
                    response.use {
                        if (!it.isSuccessful) throw RequestFailure(it.code)
                        if (it.code == 204 && method == "DELETE") return@use JSONObject()
                        val data = it.body ?: throw IOException("Missing relay response")
                        if (data.contentLength() > LIMIT || data.source().request(LIMIT + 1)) {
                            throw IllegalArgumentException("This message is too large to open on the phone.")
                        }
                        JSONObject(data.string())
                    }
                })
            }
        })
    }

    suspend fun inbox(previous: JSONObject? = null): Snapshot {
        val query = mutableMapOf("projects" to "1")
        val revision = previous?.optString("projectRevision").orEmpty()
        if (revision.isNotEmpty() && previous?.has("projects") == true && previous.has("projectSettings")) {
            query["projectRevision"] = revision
        }
        val status = request("status", query = query)
        if (previous != null && revision.isNotEmpty() && status.optString("projectRevision") == revision && !status.has("projects")) {
            status.put("projects", previous.getJSONObject("projects"))
            status.put("projectSettings", previous.getJSONObject("projectSettings"))
        }
        val rows = request("messages", query = mapOf("limit" to "100")).optJSONArray("messages") ?: JSONArray()
        return Snapshot(rows, status, System.currentTimeMillis())
    }

    // The body omits shared settings on purpose. Their absence tells the relay to leave them alone.
    suspend fun editProject(name: String, senders: List<String>, previous: List<String>?, remove: Boolean): Map<String, List<String>> {
        val body = JSONObject().put("name", name).put("senders", JSONArray(senders)).put("remove", remove)
        if (previous != null) body.put("previous", JSONArray(previous))
        try {
            return checkNotNull(request("projects", method = "PUT", body = body).projectRules())
        } catch (e: RequestFailure) {
            when (e.code) {
                409 -> throw IllegalArgumentException("Project settings changed. Refresh the inbox and reopen the project.")
                400 -> throw IllegalArgumentException("Check the project name and sender addresses. Each address can belong to one project.")
                else -> throw e
            }
        }
    }

    suspend fun experiment(anchor: Mail): List<Mail> {
        val reply = request("messages", query = mapOf(
            "project" to anchor.project, "experiment" to anchor.experiment, "run" to anchor.run, "limit" to "500"
        ))
        val rows = reply.optJSONArray("messages") ?: JSONArray()
        require(rows.length() < 500) { "This experiment is too large to compare unambiguously." }
        return rows.toMails()
    }

    suspend fun registerAndroid(installation: String, fid: String) {
        require(fid.isNotBlank())
        // The relay's cross-platform field remains "token". Webbuildr targets the FID.
        val body = JSONObject().put("platform", "android").put("token", fid)
        check(request("push", installation, method = "PUT", body = body).optBoolean("registered"))
    }

    suspend fun registerLive(installation: String) {
        val body = JSONObject().put("platform", "live")
        check(request("push", installation, method = "PUT", body = body).optBoolean("registered"))
    }

    suspend fun events(installation: String, after: String?): LivePage {
        val query = if (after.isNullOrEmpty()) emptyMap() else mapOf("after" to after)
        val result = request("push", installation, "events", query = query, longPoll = true)
        val cursor = result.get("cursor") as? String ?: throw IOException("Invalid event cursor.")
        val ids = result.optJSONArray("messageIds") ?: JSONArray()
        return LivePage(cursor, List(ids.length()) { ids.opt(it) as? String ?: "" })
    }

    suspend fun removePush(installation: String) {
        request("push", installation, method = "DELETE")
    }

    suspend fun detail(id: String) = request("messages", id)
    suspend fun previewImages(id: String, hosts: List<String>) = request(
        "messages", id, "images", body = JSONObject().put("hosts", JSONArray(hosts))
    )

    suspend fun target(id: String, retentionSeconds: Long): Pair<JSONObject, Mail> {
        require(id.validCaptureId()) { "Missing or invalid message ID." }
        val row = detail(id)
        return withContext(Dispatchers.Default) { row to Mail.parse(row).ensureTarget(id, retentionSeconds) }
    }

    suspend fun tags(id: String, tags: List<String>) = request(
        "messages", id, method = "PATCH", body = JSONObject().put("tags", JSONArray(tags))
    )

    suspend fun requestPair(name: String, webbuildr: Boolean = false): Pairing {
        val body = JSONObject().put("name", name).put("role", "reader")
        if (webbuildr) body.put("webbuildr", true)
        val row = request("pair", bearer = "", body = body)
        val id = row.getString("id")
        val code = row.getString("code")
        val login = if (webbuildr) webbuildrURL(row.str("signIn"), id, code) else null
        return Pairing(id, row.getString("secret"), code, login)
    }

    suspend fun poll(pair: Pairing): String? {
        val row = request("pair", pair.id, bearer = pair.secret)
        if (row.str("state") == "pending") return null
        require(row.str("state") == "approved" && row.str("token").isNotBlank()) { "Pairing ended. Start a new request." }
        return row.getString("token")
    }

    suspend fun requests(): List<Approval> = request("pair").objects("requests").map {
        Approval(it.getString("id"), it.getString("name"), it.getString("role"), it.getString("code"))
    }

    suspend fun approve(id: String) {
        check(request("pair", id, "approve", body = JSONObject()).optBoolean("ok"))
    }
}
