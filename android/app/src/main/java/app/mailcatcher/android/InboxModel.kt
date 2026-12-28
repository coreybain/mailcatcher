package app.mailcatcher.android

import android.app.Application
import android.app.NotificationManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.graphics.ImageBitmap
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import java.time.Instant
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.json.JSONArray

internal data class Reader(val mail: Mail, val page: String, val value: String?) {
    companion object {
        suspend fun load(mail: Mail) = withContext(Dispatchers.Default) {
            val page = if (mail.html.isBlank()) "" else safeHtml(mail.html, mail.styles)
            Reader(mail, page, mail.quickValue())
        }
    }
}

internal fun Exception.userMessage() = when (this) {
    is RequestFailure -> message ?: "Relay request failed."
    is SSLException -> "Could not verify this server’s HTTPS connection."
    is IllegalArgumentException -> message ?: "Check the entered values."
    is java.io.IOException -> "Cannot reach the relay. Check your connection and address."
    else -> "Could not open this data. Check the server and try again."
}

internal fun Mail.mappingKey(link: String): String {
    val url = requireNotNull(link.webUrl())
    return org.json.JSONArray(listOf(project, workstation, url.scheme, url.host, url.port)).toString()
}

internal class InboxModel(app: Application) : AndroidViewModel(app) {
    private val vault = Vault(app)
    private val permissions = app.getSharedPreferences("image-permissions", Application.MODE_PRIVATE)
    var trustedImages by mutableStateOf(permissions.getStringSet("hosts", null)?.toSet().orEmpty())
        private set

    fun trustImages(host: String, trust: Boolean) {
        trustedImages = if (trust) trustedImages + host else trustedImages - host
        permissions.edit().putStringSet("hosts", trustedImages).apply()
    }

    suspend fun previewImages(mail: Mail, hosts: List<String>): ImagePreview {
        val account = checkNotNull(connection)
        val result = Relay(account).previewImages(mail.id, hosts)
        val preview = withContext(Dispatchers.Default) {
            ImagePreview(safeHtml(result.getString("html"), mail.styles), result.getInt("failed") > 0)
        }
        check(connection === account)
        return preview
    }

    private val refreshLock = Mutex()
    private val optionLock = Mutex()
    private var pendingRoute: String? = null
    private var routeJob: Job? = null
    var showingDevices by mutableStateOf(false)
    var readerVersion by mutableStateOf(0)
        private set
    var liveState by mutableStateOf(LiveState.CONNECTING)
        private set
    val newMail get() = options.optBoolean("newMail")
    private var connection by mutableStateOf<Connection?>(null)
    private var pairing: Job? = null
    private var detailJob: Job? = null
    private var compareJob: Job? = null
    private var approveJob: Job? = null
    private var lastStatus: JSONObject? = null
    private var options by mutableStateOf(JSONObject())
    var initialized by mutableStateOf(false)
        private set
    var busy by mutableStateOf(false)
        private set
    var refreshBusy by mutableStateOf(false)
        private set
    var signIn by mutableStateOf<String?>(null)
        private set
    var pairCode by mutableStateOf<String?>(null)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    var offline by mutableStateOf(false)
        private set
    var savedAt by mutableStateOf<Instant?>(null)
        private set
    var fleet by mutableStateOf<Fleet?>(null)
        private set
    var messages by mutableStateOf(emptyList<Mail>())
        private set
    var logos by mutableStateOf(emptyMap<String, ImageBitmap?>())
        private set
    val projects get() = (messages.map { it.displayProject } + fleet?.projects.orEmpty().keys).distinct()
        .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER, ::projectTitle))
    fun projectTitle(name: String) = fleet?.title(name) ?: name
    fun projectSettings(name: String) = fleet?.settings?.get(name)
    var approvals by mutableStateOf(emptyList<Approval>())
        private set
    var approvalError by mutableStateOf<String?>(null)
        private set
    var selected by mutableStateOf<String?>(null)
        private set
    var reader by mutableStateOf<Reader?>(null)
        private set
    var readingError by mutableStateOf<String?>(null)
        private set
    var savingTags by mutableStateOf(false)
        private set
    var comparing by mutableStateOf(false)
        private set
    var variants by mutableStateOf<Pair<Reader, Reader>?>(null)
        private set
    var compareError by mutableStateOf<String?>(null)
        private set
    var filter by mutableStateOf(MailFilter())
    val connected get() = connection != null
    val address get() = connection?.server.orEmpty()
    val alerts get() = options.optBoolean("alerts")
    val errorsOnly get() = options.optBoolean("errorsOnly")
    val watchedOnly get() = options.optBoolean("watchedOnly")
    private val watched: List<String> get() {
        val values = options.optJSONArray("watch") ?: return emptyList()
        return List(values.length()) { values.getString(it) }
    }

    init {
        viewModelScope.launch {
            try {
                val active = withContext(Dispatchers.IO) { vault.account() }
                if (active != null) {
                    options = withContext(Dispatchers.IO) { vault.options() }
                    connection = active
                    val cached = withContext(Dispatchers.IO) { vault.inbox() }
                    if (cached != null) applySnapshot(cached, true)
                    if (options.notificationsEnabled) IssueWorker.schedule(app, true)
                    if (options.list("deletePush").isNotEmpty()) UnsubscribeWorker.schedule(app)
                }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = "Could not restore local data. Reconnect if this persists."
            } finally {
                initialized = true
                pendingRoute?.let(::openNotification)
            }
        }
    }

    private suspend fun applySnapshot(snapshot: Snapshot, cached: Boolean) {
        val active = connection
        val known = fleet?.settings.orEmpty()
        val decoded = logos
        val (retained, images) = withContext(Dispatchers.Default) {
            snapshot.retained() to snapshot.fleet.settings.filterValues { it.logo.isNotEmpty() }.mapValues { (name, next) ->
                if (name in decoded && known[name]?.logo == next.logo) decoded[name] else decodeLogo(next.logo)
            }
        }
        if (connection !== active) return
        logos = images
        lastStatus = snapshot.status
        fleet = snapshot.fleet
        messages = retained
        if (filter.project != null && filter.project !in projects) filter = filter.copy(project = null)
        savedAt = Instant.ofEpochMilli(snapshot.time)
        offline = cached
    }

    private fun liveSession(): LiveSession? {
        val c = connection ?: return null
        val id = options.str("installationId")
        return if (initialized && newMail && fleet?.mode == "relay" && id.isNotBlank()) LiveSession(c, id) else null
    }

    private suspend fun listen(session: LiveSession) = coroutineScope {
        val (account, id) = session
        try {
            val cursor = withContext(Dispatchers.IO) { vault.settings(account)?.str("liveCursor") }
            followLive(
                Relay(account), id, cursor,
                register = { DeliveryRegistrations.register(vault, session) },
                status = { if (liveSession() == session) liveState = it },
                onPage = { page ->
                    withContext(Dispatchers.IO) {
                        Notifications(getApplication()).deliver(vault, account) { it.live(id, page) }
                    }
                    if (liveSession() == session && page.messageIds.any { target -> messages.none { it.id == target } }) {
                        launch { refresh() }
                    }
                },
            )
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (liveSession() == session) liveState = LiveState.FALLBACK
        } finally {
            if (liveSession() == session && !isActive) liveState = LiveState.CONNECTING
        }
    }

    suspend fun observe() = coroutineScope {
        launch {
            snapshotFlow { liveSession() }.collectLatest { session ->
                if (session == null) return@collectLatest
                DeviceRegistration.schedule(getApplication())
                DeviceRegistration.modes(vault, session).collectLatest { mode ->
                    when (mode) {
                        DeliveryMode.DEVICE -> liveState = LiveState.DEVICE
                        DeliveryMode.LIVE -> listen(session)
                        DeliveryMode.PENDING -> {
                            liveState = LiveState.CONNECTING
                            // A delayed job must not prevent foreground events indefinitely.
                            delay(4_000)
                            listen(session)
                        }
                        null -> Unit
                    }
                }
            }
        }
        while (isActive) {
            if (!initialized || connection == null) {
                delay(500)
                continue
            }
            refresh()
            if (!offline) loadApprovals()
            delay(if (offline) 20_000 else if (options.notificationsEnabled) 4_000 else 8_000)
        }
    }

    private suspend fun refresh() {
        val c = connection ?: return
        if (!refreshLock.tryLock()) return
        refreshBusy = true
        try {
            val snap = Relay(c).inbox(lastStatus)
            withContext(Dispatchers.IO) { vault.saveList(c, snap) }
            if (c !== connection) return
            applySnapshot(snap, false)
            if (connection !== c) return
            problem = null
            if (options.notificationsEnabled) {
                val current = messages
                withContext(Dispatchers.IO) {
                    runCatching {
                        Notifications(getApplication()).deliver(vault, c) { it.poll(current, System.currentTimeMillis()) }
                    }
                }
                if (connection !== c) return
            }
            if (selected in snap.fleet.trashed) closeMail()
            val visible = reader
            if (visible != null) {
                val summary = messages.find { it.id == visible.mail.id }
                if (summary == null && !snap.fleet.keeps(visible.mail)) {
                    closeMail()
                } else if (summary != null && (summary.tags != visible.mail.tags || summary.project != visible.mail.project)) {
                    reader = visible.copy(mail = visible.mail.copy(tags = summary.tags, project = summary.project, projectSender = summary.projectSender))
                }
            }
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            if (connection !== c) return
            if (e is RequestFailure && e.code in setOf(401, 403)) {
                forget()
            } else {
                offline = true
                val retained = messages.filter { fleet?.keeps(it) != false }
                if (retained.size < messages.size) {
                    if (selected != null && retained.none { it.id == selected }) closeMail()
                    messages = retained
                    withContext(Dispatchers.IO) { runCatching { vault.inbox() } }
                }
            }
            problem = e.userMessage()
        } finally {
            refreshBusy = false
            refreshLock.unlock()
        }
    }

    suspend fun saveProject(name: String, senders: List<String>, previous: List<String>?, remove: Boolean) {
        val account = checkNotNull(connection)
        refreshLock.withLock {
            check(connection === account)
            val rules = Relay(account).editProject(name, senders, previous, remove)
            check(connection === account)
            fleet = fleet?.copy(projects = rules)
            filter = filter.afterEditing(name, remove)
        }
        // Only the relay knows its domain, recipient and keyword rules. Fetch its assignments instead of guessing here.
        refresh()
    }

    fun reload() = viewModelScope.launch {
        refresh()
        loadApprovals()
    }

    fun connect(url: String, name: String, token: String?, webbuildr: Boolean = false) {
        if (busy || connection != null) return
        problem = null
        busy = true
        pairing = viewModelScope.launch {
            try {
                val server = serverOrigin(url)
                val secret = if (token != null) {
                    require(token.isNotBlank()) { "Enter your relay token." }
                    token.trim()
                } else {
                    require(name.isNotBlank()) { "Give this phone a name." }
                    val relay = Relay(Connection(server, ""))
                    val pair = relay.requestPair(name.trim(), webbuildr)
                    signIn = pair.signIn
                    pairCode = pair.code
                    val deadline = System.nanoTime() + TimeUnit.MINUTES.toNanos(if (webbuildr) 10 else 2)
                    var result: String? = null
                    while (System.nanoTime() < deadline && result == null) {
                        delay(2_000)
                        result = relay.poll(pair)
                    }
                    requireNotNull(result) { "Pairing expired. Start a new request." }
                }
                val c = Connection(server, secret)
                val snapshot = Relay(c).inbox()
                withContext(Dispatchers.IO) {
                    vault.connect(c)
                    vault.saveList(c, snapshot)
                }
                connection = c
                applySnapshot(snapshot, false)
                loadApprovals()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = e.userMessage()
            } finally {
                busy = false
                signIn = null
                pairCode = null
            }
        }
    }

    fun cancelPair() {
        pairing?.cancel()
    }

    private suspend fun forget() {
        val former = connection
        pendingRoute = null
        routeJob?.cancel()
        showingDevices = false
        liveState = LiveState.CONNECTING
        closeMail()
        approveJob?.cancel()
        connection = null
        messages = emptyList()
        options = JSONObject()
        approvals = emptyList()
        approvalError = null
        savedAt = null
        lastStatus = null
        fleet = null
        logos = emptyMap()
        offline = false
        filter = MailFilter()
        problem = null
        IssueWorker.schedule(getApplication(), false)
        val ids = withContext(NonCancellable + Dispatchers.IO) {
            val previous = former?.let { vault.settings(it) }
            val installed = previous?.registeredInstallations().orEmpty()
            vault.clear()
            DeviceRegistration.stop(getApplication(), previous?.optBoolean("androidAttempted") == true)
            getApplication<Application>().getSystemService(NotificationManager::class.java).cancelAll()
            installed
        }
        if (former != null && ids.isNotEmpty()) viewModelScope.launch(Dispatchers.IO) {
            ids.forEach { id -> runCatching { DeliveryRegistrations.remove(former, id) } }
        }
    }

    fun disconnect() = viewModelScope.launch {
        busy = true
        try { forget() } catch (e: Exception) {
            if (e is CancellationException) throw e
            problem = "Could not remove saved data. Clear this app’s storage in Android Settings."
        } finally { busy = false }
    }

    private suspend fun loadApprovals() {
        val c = connection ?: return
        try {
            val result = Relay(c).requests()
            if (c === connection) {
                approvals = result
                approvalError = null
            }
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            if (c === connection) approvalError = e.userMessage()
        }
    }

    fun approve(request: Approval) {
        val c = connection ?: return
        if (approveJob?.isActive == true) return
        approveJob = viewModelScope.launch {
            try {
                Relay(c).approve(request.id)
                approvals = approvals - request
                loadApprovals()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                approvalError = e.userMessage()
            }
        }
    }

    fun openNotification(route: String) {
        if (!initialized) {
            pendingRoute = route
            return
        }
        pendingRoute = null
        val c = connection ?: return
        routeJob?.cancel()
        routeJob = viewModelScope.launch {
            var id: String? = null
            try {
                withContext(Dispatchers.IO) {
                    vault.update(c) { id = AlertLedger(it).consume(route) }
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { return@launch }
            val target = id ?: return@launch
            if (connection !== c) return@launch
            showingDevices = false
            readerVersion++
            openMail(target, fromAlert = true)
        }
    }

    fun openMail(id: String, fromAlert: Boolean = false) {
        val c = connection ?: return
        if (!id.validCaptureId()) return
        val summary = messages.firstOrNull { it.id == id }
        closeMail()
        selected = id
        detailJob = viewModelScope.launch {
            try {
                require(id !in fleet?.trashed.orEmpty()) { "This message is in Trash." }
                val retentionSeconds = fleet?.retentionSeconds ?: 86400L
                val cached = summary?.let { withContext(Dispatchers.IO) { vault.body(c, it) } }
                if (!fromAlert && cached != null) {
                    reader = Reader.load(cached.ensureTarget(id, retentionSeconds))
                    return@launch
                }
                // Check the exact target before falling back to the phone cache. A 404 is authoritative.
                val (raw, full) = try {
                    Relay(c).target(id, retentionSeconds)
                } catch (e: java.io.IOException) {
                    if (cached == null || e is RequestFailure || e is SSLException) throw e
                    reader = Reader.load(cached.ensureTarget(id, retentionSeconds))
                    return@launch
                }
                reader = Reader.load(full)
                withContext(Dispatchers.IO) { vault.saveBody(c, raw, messages) }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                readingError = e.userMessage()
            }
        }
    }

    fun closeMail() {
        detailJob?.cancel()
        selected = null
        reader = null
        readingError = null
        closeCompare()
    }

    fun clearDetailError() { readingError = null }

    fun setTags(tags: List<String>) {
        val c = connection ?: return
        val active = reader ?: return
        if (savingTags) return
        savingTags = true
        viewModelScope.launch {
            try {
                val raw = Relay(c).tags(active.mail.id, tags.distinct())
                val updated = Mail.parse(raw)
                if (c !== connection) return@launch
                messages = messages.map { if (it.id == updated.id) it.copy(tags = updated.tags) else it }
                if (selected == updated.id) reader = active.copy(mail = updated)
                withContext(Dispatchers.IO) { vault.saveBody(c, raw, messages) }
                refreshLock.withLock { } // Let any pre-edit refresh finish before fetching authoritative tags.
                refresh()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (selected == active.mail.id) readingError = e.userMessage()
            } finally { savingTags = false }
        }
    }

    fun compare() {
        val c = connection ?: return
        val current = reader?.mail ?: return
        closeCompare()
        comparing = true
        compareJob = viewModelScope.launch {
            try {
                val relay = Relay(c)
                val pair = matchPair(current, relay.experiment(current).filter { it.id !in fleet?.trashed.orEmpty() })
                suspend fun read(id: String) = Reader.load(Mail.parse(relay.detail(id)))
                val first = read(pair.first.id)
                val second = read(pair.second.id)
                require(matchPair(current, listOf(first.mail, second.mail)).first.id == first.mail.id) {
                    "The variant tags changed. Try again."
                }
                variants = first to second
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                compareError = e.userMessage()
            }
        }
    }

    fun closeCompare() {
        compareJob?.cancel()
        comparing = false
        variants = null
        compareError = null
    }

    private fun setOption(key: String, value: Any) {
        val c = connection ?: return
        options = JSONObject(options.toString()).put(key, value)
        viewModelScope.launch {
            try {
                optionLock.withLock {
                    withContext(Dispatchers.IO) { vault.update(c) { it.put(key, value) } }
                }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = "Could not save this preference."
            }
        }
    }

    fun setNotification(kind: AlertKind, enabled: Boolean) {
        val c = connection ?: return
        val recent = messages
        val now = System.currentTimeMillis()
        viewModelScope.launch {
            try {
                optionLock.withLock {
                    if (connection !== c) return@withLock
                    var unregister = false
                    val saved = withContext(Dispatchers.IO) {
                        var cancel = emptyList<String>()
                        var current: JSONObject? = null
                        vault.update(c, committed = { Notifications(getApplication()).cancel(cancel) }) {
                            unregister = it.optBoolean("androidAttempted")
                            cancel = AlertLedger(it).change(kind, enabled, recent, now)
                            current = it
                        }
                        current
                    }
                    if (connection !== c || saved == null) return@withLock
                    options = JSONObject(options.toString())
                        .put(kind.option, enabled)
                        .put("installationId", saved.str("installationId"))
                    IssueWorker.schedule(getApplication(), options.notificationsEnabled)
                    if (kind == AlertKind.MAIL) {
                        liveState = LiveState.CONNECTING
                        if (!enabled) DeviceRegistration.stop(getApplication(), unregister)
                        else if (fleet?.mode == "relay") DeviceRegistration.schedule(getApplication())
                        if (saved.list("deletePush").isNotEmpty()) UnsubscribeWorker.schedule(getApplication())
                    }
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) {
                if (connection === c) problem = "Could not update notification settings."
            }
        }
    }
    fun setErrorsOnly(enabled: Boolean) = setOption("errorsOnly", enabled)
    fun setWatchedOnly(enabled: Boolean) = setOption("watchedOnly", enabled)
    fun isWatched(mail: Mail) = mail.runKey in watched
    fun watch(mail: Mail, enable: Boolean) {
        val list = if (enable) (listOf(mail.runKey) + watched).distinct().take(100) else watched - mail.runKey
        setOption("watch", JSONArray(list))
    }
    fun mapping(mail: Mail, link: String): String = options.str(mail.mappingKey(link))
    fun setMapping(mail: Mail, link: String, origin: String) = setOption(mail.mappingKey(link), origin)
}
