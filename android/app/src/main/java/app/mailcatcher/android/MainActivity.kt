@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package app.mailcatcher.android

import android.Manifest
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.launch

private val night = darkColorScheme(
    background = Color(0xff0d1929), surface = Color(0xff0d1929), surfaceContainer = Color(0xff18283c),
    surfaceContainerLow = Color(0xff142337), surfaceContainerHigh = Color(0xff1b2b40),
    surfaceContainerHighest = Color(0xff253449), onSurface = Color(0xfff4f6ff),
    onSurfaceVariant = Color(0xffbcc8d9), primary = Color(0xffacd3ff), onPrimary = Color(0xff00335e),
    primaryContainer = Color(0xff224d76), onPrimaryContainer = Color(0xffd5e9ff),
    secondaryContainer = Color(0xff2a4766), onSecondaryContainer = Color(0xffdceaff),
    outline = Color(0xff738399), outlineVariant = Color(0xff38495e)
)
private val day = lightColorScheme(
    background = Color(0xfff9fbff), surface = Color(0xfff9fbff), surfaceContainer = Color(0xffeaf0f8),
    surfaceContainerLow = Color(0xfff0f4fb), surfaceContainerHigh = Color(0xffe4ebf6),
    onSurface = Color(0xff112237), onSurfaceVariant = Color(0xff4b5c70),
    primary = Color(0xff1260ac), onPrimary = Color.White, primaryContainer = Color(0xffd4e8ff),
    onPrimaryContainer = Color(0xff043464), secondaryContainer = Color(0xffdceaff),
    onSecondaryContainer = Color(0xff163e66), outline = Color(0xff708195), outlineVariant = Color(0xffd7e0ec)
)
internal val colors @Composable get() = MaterialTheme.colorScheme
internal val amber @Composable get() = if (isSystemInDarkTheme()) Color(0xffffc775) else Color(0xff8b4b04)
internal val green @Composable get() = if (isSystemInDarkTheme()) Color(0xff76dba6) else Color(0xff08754d)

class MainActivity : ComponentActivity() {
    private val model by viewModels<InboxModel>()

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        readNotification(intent)
    }

    private fun readNotification(incoming: Intent?) {
        if (incoming?.action != OPEN_MAIL) return
        // Never trust an external intent to choose a message ID or server.
        val uri = incoming.data ?: return
        if (uri.scheme != "mailcatcher" || uri.authority != "notice") return
        val route = uri.pathSegments.singleOrNull()?.takeIf { it.length == 36 } ?: return
        setIntent(Intent(this, MainActivity::class.java))
        model.openNotification(route)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        readNotification(intent)
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.STARTED) { model.observe() } }
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) night else day) {
                Surface(Modifier.fillMaxSize()) {
                    Box(Modifier.safeDrawingPadding().imePadding().widthIn(max = 800.dp).fillMaxHeight(),
                        contentAlignment = Alignment.Center) {
                        BackHandler(model.connected && (model.selected != null || model.showingDevices)) {
                            if (model.showingDevices) model.showingDevices = false else model.closeMail()
                        }
                        when {
                            !model.initialized -> CircularProgressIndicator()
                            !model.connected -> PairScreen(model)
                            model.showingDevices -> SettingsScreen(model) { model.showingDevices = false }
                            model.selected != null -> key(model.selected, model.readerVersion) { ReaderScreen(model) }
                            else -> Inbox(model) { model.showingDevices = true }
                        }
                    }
                }
            }
        }
    }
}

@Composable internal fun Section(name: String) {
    Text(name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
}

@Composable internal fun Hint(text: String, color: Color = colors.onSurfaceVariant, modifier: Modifier = Modifier) {
    Text(text, color = color, style = MaterialTheme.typography.bodyMedium, modifier = modifier)
}

@Composable internal fun InfoLine(label: String, value: String, mono: Boolean = false) {
    if (value.isBlank()) return
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
        Text(value, fontFamily = if (mono) FontFamily.Monospace else FontFamily.Default,
            style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable internal fun UploadHistory(count: Long) {
    if (count > 0) Hint("${count.quantity("message")} expired before the relay confirmed upload.", amber)
    else Hint("0 expired before upload confirmation")
}

@Composable internal fun BackButton(onBack: () -> Unit) {
    IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
}

private fun emulatorAddress(): String {
    val emulator = Build.PRODUCT.contains("sdk") || Build.MODEL.contains("Emulator") ||
        Build.FINGERPRINT.startsWith("generic") || Build.HARDWARE in setOf("goldfish", "ranchu")
    return if (BuildConfig.DEBUG && emulator) "http://10.0.2.2:1080" else ""
}

@Composable private fun PairScreen(model: InboxModel) {
    val configured = BuildConfig.FLEET_URL
    val browser = LocalUriHandler.current
    var useWebbuildr by rememberSaveable { mutableStateOf(configured.isNotEmpty() || emulatorAddress().isBlank()) }
    var server by rememberSaveable { mutableStateOf(configured.ifBlank { emulatorAddress() }) }
    var name by rememberSaveable { mutableStateOf(Build.MODEL) }
    var useToken by rememberSaveable { mutableStateOf(false) }
    var token by remember { mutableStateOf("") }
    val code = model.pairCode
    BackHandler(model.busy) { model.cancelPair() }
    Column(
        Modifier.widthIn(max = 500.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(28.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)
    ) {
        Image(painterResource(R.drawable.mailcatcher), "Mailcatcher",
            modifier = Modifier.size(76.dp).clip(RoundedCornerShape(20.dp)))
        Text(if (code != null) "Confirm this phone" else "Connect your inbox",
            style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.SemiBold)
        if (code != null) {
            val login = model.signIn
            Hint(if (login != null) "Compare this code in Webbuildr before approving $name."
                else "On a paired Mac or phone, open Devices and approve $name if the codes match.")
            Text(code, fontFamily = FontFamily.Monospace, fontSize = 36.sp, letterSpacing = 5.sp, color = colors.primary)
            LinearProgressIndicator(Modifier.fillMaxWidth())
            if (login != null) {
                var opened by rememberSaveable(login) { mutableStateOf(false) }
                fun open() { runCatching { browser.openUri(login) } }
                LaunchedEffect(login) { if (!opened) { opened = true; open() } }
                Hint("Return here after approval. Your code expires in ten minutes.")
                Button(onClick = { open() }) { Text("Return to Webbuildr") }
            } else Hint("Waiting for approval. This code expires in two minutes.")
            OutlinedButton(onClick = model::cancelPair) { Text("Cancel") }
            return@Column
        }
        Hint(when {
            useWebbuildr && configured.isNotBlank() -> "Sign in with your invited email and compare the codes."
            useWebbuildr -> "Paste the fleet address from a trusted reader’s Fleet map."
            useToken -> "Use the token for a listener or relay you control."
            else -> "A paired Mac or phone will ask you to approve this device."
        })
        if (!useWebbuildr || configured.isBlank()) {
            OutlinedTextField(server, { server = it }, singleLine = true, enabled = !model.busy,
                label = { Text("Fleet address") }, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
        }
        if (useToken) {
            OutlinedTextField(token, { token = it }, singleLine = true, enabled = !model.busy, label = { Text("Access token") },
                visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                modifier = Modifier.fillMaxWidth())
        } else {
            OutlinedTextField(name, { name = it }, singleLine = true, enabled = !model.busy,
                label = { Text("Device name") }, modifier = Modifier.fillMaxWidth())
        }
        model.problem?.let { Hint(it, colors.error) }
        Button(onClick = { model.connect(server, name, token.takeIf { useToken }, useWebbuildr) },
            enabled = !model.busy && server.isNotBlank() && (if (useToken) token else name).isNotBlank(),
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) {
            if (model.busy) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
            else Text(if (useWebbuildr) "Continue with Webbuildr" else if (useToken) "Connect" else "Request approval")
        }
        TextButton(onClick = {
            useWebbuildr = !useWebbuildr
            useToken = false
            token = ""
            if (useWebbuildr && configured.isNotBlank()) server = configured
        }, enabled = !model.busy) { Text(if (useWebbuildr) "Other connection options" else "Use Webbuildr") }
        if (!useWebbuildr) TextButton(onClick = { useToken = !useToken; token = "" }, enabled = !model.busy, modifier = Modifier.align(Alignment.CenterHorizontally)) {
            Text(if (useToken) "Pair with another device" else "Use an access token")
        }
    }
}

@Composable private fun NotificationSwitch(
    checked: Boolean,
    change: (Boolean) -> Unit,
    label: @Composable ColumnScope.() -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp).toggleable(checked, role = Role.Switch, onValueChange = change),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f).padding(end = 12.dp), content = label)
        Switch(checked = checked, onCheckedChange = null)
    }
}

@Composable private fun SettingsScreen(model: InboxModel, back: () -> Unit) {
    var confirm by remember { mutableStateOf<Approval?>(null) }
    var forget by remember { mutableStateOf(false) }
    var permissionDenied by remember { mutableStateOf(false) }
    var requested by rememberSaveable { mutableStateOf(AlertKind.MAIL) }
    val notifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        permissionDenied = !it
        if (it) model.setNotification(requested, true)
    }
    fun toggle(kind: AlertKind, enabled: Boolean) {
        if (enabled && Build.VERSION.SDK_INT >= 33) {
            requested = kind
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else model.setNotification(kind, enabled)
    }
    Column(Modifier.fillMaxSize()) {
        TopAppBar(title = { Text("Devices") }, navigationIcon = { BackButton(back) }, actions = {
            IconButton(onClick = { model.reload() }, enabled = !model.refreshBusy) { Icon(Icons.Outlined.Refresh, "Refresh") }
        })
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)) {
            model.problem?.let { Hint(it, colors.error) }
            if (model.approvals.isNotEmpty() || model.approvalError != null) {
                Section("Pairing requests")
                model.approvalError?.let { Hint(it, colors.error) }
                model.approvals.forEach { request ->
                    OutlinedCard(onClick = { confirm = request }) {
                        Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Section(request.name)
                                Hint(request.role)
                            }
                            Text(request.code, color = colors.primary, fontFamily = FontFamily.Monospace, fontSize = 18.sp)
                            Icon(Icons.Outlined.ChevronRight, "Review pairing")
                        }
                    }
                }
                HorizontalDivider()
            }
            val fleet = model.fleet
            if (fleet?.mode == "relay") {
                FleetMap(fleet, model.offline, model.address)
                HorizontalDivider()
            }
            Section(fleet?.name?.ifBlank { "Server" } ?: "Server")
            InfoLine(if (fleet?.mode == "listener") "Listener" else "Relay", model.address)
            InfoLine("Last refreshed", model.savedAt?.localTime(true) ?: "Never")
            if (fleet != null) {
                InfoLine("SMTP", fleet.smtp)
                Hint("Recent mail stays on the server for ${fleet.retentionLabel}. Opened emails are cached here until they expire or the cache fills.")
                if (fleet.pending > 0) Hint("${fleet.pending} waiting to upload", amber)
                if (fleet.mode == "listener" || fleet.expiredUploads > 0) UploadHistory(fleet.expiredUploads)

            }
            HorizontalDivider()
            NotificationSwitch(model.newMail, { toggle(AlertKind.MAIL, it) }) {
                Section("New mail")
                Hint("Tap an alert to open that email. Notifications hide message details.")
                if (model.newMail) {
                    val delivery = when {
                        fleet?.mode != "relay" -> "Checks for mail while the app is open."
                        model.liveState == LiveState.DEVICE -> "Webbuildr push is registered for this phone."
                        model.offline -> "Offline. Checks resume when the relay reconnects."
                        model.liveState == LiveState.CONNECTED -> "Live updates while the app is open."
                        model.liveState == LiveState.FALLBACK -> "Live updates unavailable. Checking on each refresh."
                        else -> "Connecting to Webbuildr through the relay. Checking on each refresh."
                    }
                    Hint(delivery, colors.primary)
                    if (model.liveState == LiveState.DEVICE) {
                        Hint("New mail can alert you with the app closed. Android also checks periodically.")
                    } else {
                        Hint("In the background, Android checks about every 15 minutes and may delay alerts.")
                    }
                }
            }
            NotificationSwitch(model.alerts, { toggle(AlertKind.ISSUE, it) }) {
                Section("Run notifications")
                Hint("Check for warnings and errors on refresh and about every 15 minutes in the background.")
            }
            if (model.alerts) {
                NotificationSwitch(model.errorsOnly, model::setErrorsOnly) { Text("Errors only") }
                NotificationSwitch(model.watchedOnly, model::setWatchedOnly) {
                    Text("Watched runs only")
                    Hint("Choose runs under Checks in the message inspector.")
                }
            }
            if (permissionDenied) Hint("Allow notifications in Android Settings to receive alerts.", amber)
            OutlinedButton(onClick = { forget = true }, modifier = Modifier.fillMaxWidth()) {
                Text("Disconnect this phone", color = colors.error)
            }
        }
    }
    confirm?.let { request ->
        AlertDialog(onDismissRequest = { confirm = null }, title = { Text("Approve ${request.name}?") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Hint(when (request.role) {
                        "uploader" -> "This uploader can send mail to the relay."
                        "reader" -> "This reader can read and tag all mail, and approve other devices."
                        "fixer" -> "This agent can read fix requests and the emails they point to, and reply to them. Nothing else."
                        else -> "Update Mailcatcher before you approve this. It does not know what this device can do."
                    })
                    Text(request.code, fontFamily = FontFamily.Monospace, fontSize = 26.sp)
                    Text("Only approve if this code matches the one on the new device.")
                }
            }, confirmButton = {
                TextButton(enabled = request in model.approvals, onClick = { model.approve(request); confirm = null }) { Text("Approve") }
            }, dismissButton = { TextButton(onClick = { confirm = null }) { Text("Cancel") } })
    }
    if (forget) AlertDialog(onDismissRequest = { forget = false }, title = { Text("Disconnect this phone?") },
        text = { Text("This removes saved mail, credentials and preview mappings from this phone. Mail on the server stays available.") },
        confirmButton = { TextButton(onClick = { model.disconnect() }) { Text("Disconnect", color = colors.error) } },
        dismissButton = { TextButton(onClick = { forget = false }) { Text("Cancel") } })
}
