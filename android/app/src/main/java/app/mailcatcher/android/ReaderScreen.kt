@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package app.mailcatcher.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.webkit.*
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import java.io.ByteArrayInputStream

internal fun Context.copyMail(value: String) {
    val clip = ClipData.newPlainText("Mailcatcher", value)
    clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
    getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
    if (Build.VERSION.SDK_INT < 33) Toast.makeText(this, "Copied", Toast.LENGTH_SHORT).show()
}

@Composable internal fun ReaderScreen(model: InboxModel) {
    val ctx = LocalContext.current
    var inspect by rememberSaveable { mutableStateOf<Int?>(null) }
    var overflow by remember { mutableStateOf(false) }
    var links by rememberSaveable { mutableStateOf(false) }
    var plain by rememberSaveable { mutableStateOf(false) }
    val reader = model.reader
    val mail = reader?.mail
    var editing by remember { mutableStateOf(false) }
    if (editing && mail != null) {
        val unsorted = mail.displayProject == "Unsorted"
        ProjectEditor(model, if (unsorted) "" else mail.project, mail.projectSender.takeIf { unsorted }) { editing = false }
    }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val compact = maxHeight < 520.dp
        Column(Modifier.fillMaxSize()) {
            TopAppBar(title = {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    val project = mail?.displayProject
                    val settings = project?.let(model::projectSettings)
                    if (project != null && settings?.hasAppearance == true) ProjectBadge(project, settings, model.logos[project], 24.dp)
                    Text(project?.let(model::projectTitle) ?: "Message", maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }, navigationIcon = { BackButton(model::closeMail) }, actions = {
                if (mail != null) {
                    IconButton(onClick = { inspect = 0 }) { Icon(Icons.Outlined.Info, "Inspect email") }
                    Box {
                        IconButton(onClick = { overflow = true }) { Icon(Icons.Outlined.MoreVert, "More actions") }
                        DropdownMenu(expanded = overflow, onDismissRequest = { overflow = false }) {
                            if (mail.text.isNotBlank() && reader.page.isNotBlank()) {
                                DropdownMenuItem(text = { Text(if (plain) "Show HTML" else "Show plain text") },
                                    onClick = { plain = !plain; overflow = false })
                            }
                            if (mail.projectSender.isNotBlank()) {
                                DropdownMenuItem(text = { Text(if (mail.displayProject == "Unsorted") "Assign sender" else "Edit senders") },
                                    onClick = { editing = true; overflow = false })
                            }
                            listOf("Tags" to 1, "Details and files" to 2, "Analytics" to 3, "Message source" to 4).forEach { (name, tab) ->
                                DropdownMenuItem(text = { Text(name) }, onClick = { inspect = tab; overflow = false })
                            }
                            if (mail.hasExperiment) DropdownMenuItem(text = { Text("Compare A/B") }, onClick = { model.compare(); overflow = false })
                        }
                    }
                }
            })
            if (reader == null || mail == null) {
                Column(Modifier.fillMaxSize().padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center) {
                    val error = model.readingError
                    if (error != null) {
                        Hint(error, colors.error)
                        if (model.offline) Hint("Only previously opened messages are saved on this phone.")
                        TextButton(onClick = { model.selected?.let { model.openMail(it, fromAlert = true) } }) { Text("Try again") }
                    } else CircularProgressIndicator()
                }
                return@Column
            }
            Column(Modifier.padding(horizontal = 20.dp)) {
                if (!compact) {
                    Text(mail.title, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold,
                        maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 8.dp))
                    Row(Modifier.fillMaxWidth().padding(top = 5.dp, bottom = 14.dp)) {
                        Text("To  ${mail.to.ifBlank { mail.recipients.joinToString() }}", color = colors.onSurfaceVariant,
                            modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(mail.captured.localTime(), color = colors.onSurfaceVariant)
                    }
                    HorizontalDivider()
                }
                val issue = mail.issues.size
                val count = mail.findings.count { it.severity == "passed" }
                val accent = when { mail.errors > 0 -> colors.error; issue > 0 -> amber; count > 0 -> green; else -> colors.onSurfaceVariant }
                Row(Modifier.fillMaxWidth().clickable { inspect = 0 }.heightIn(min = 44.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    Icon(Icons.Outlined.Computer, null, Modifier.size(18.dp))
                    Text(mail.origin, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f),
                        style = MaterialTheme.typography.bodyMedium)
                    val label = when { issue > 0 -> issue.quantity("issue")
                        count > 0 -> "$count passed"; else -> "Unchecked" }
                    Icon(when { issue > 0 -> Icons.Outlined.WarningAmber; count > 0 -> Icons.Outlined.CheckCircle; else -> Icons.Outlined.Info },
                        null, Modifier.size(18.dp), tint = accent)
                    Hint(label, accent)
                }
                HorizontalDivider()
            }
            MailPreview(model, reader, plain, Modifier.weight(1f).fillMaxWidth().padding(horizontal = 8.dp, vertical = if (compact) 4.dp else 12.dp))
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = if (compact) 0.dp else 12.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                val recipient = mail.recipients.firstOrNull() ?: mail.to.takeIf { it.isNotBlank() }
                val copy = reader.value ?: recipient ?: mail.title
                val copyLabel = reader.value ?: if (recipient == null) "subject" else "recipient"
                OutlinedButton(onClick = { ctx.copyMail(copy) }, modifier = Modifier.weight(1.3f).heightIn(min = 46.dp),
                    contentPadding = PaddingValues(horizontal = 12.dp)) {
                    Icon(Icons.Outlined.ContentCopy, null, Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Copy $copyLabel", maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                val n = mail.links.size
                FilledTonalButton(onClick = { links = true }, enabled = n > 0, modifier = Modifier.weight(1f).heightIn(min = 46.dp),
                    contentPadding = PaddingValues(horizontal = 12.dp)) {
                    Icon(Icons.Outlined.Link, null, Modifier.size(20.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(n.quantity("link"))
                }
            }
        }
    }
    if (reader != null && mail != null) {
        val tab = inspect
        if (tab != null) Inspector(model, reader, tab) { inspect = null }
        if (links) LinkSheet(model, mail) { links = false }
        if (model.comparing) Compare(model)
        if (model.readingError != null && tab == null) AlertDialog(onDismissRequest = model::clearDetailError,
            title = { Text("Could not save") }, text = { Text(model.readingError.orEmpty()) },
            confirmButton = { TextButton(onClick = model::clearDetailError) { Text("OK") } })
    }
}

@Composable internal fun MailPreview(model: InboxModel, reader: Reader, plain: Boolean, modifier: Modifier) {
    val rounded = modifier.clip(RoundedCornerShape(6.dp))
    if (reader.page.isBlank() || plain) {
        SelectionContainer(rounded.background(colors.surfaceContainerLow)) {
            Text(reader.mail.text.ifBlank { "No readable content" },
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(18.dp))
        }
        return
    }
    key(reader.mail.id) {
        if (reader.mail.imageHosts.isEmpty()) {
            StaticPage(reader.page, rounded)
        } else {
            ImageOptions(model, reader, rounded)
        }
    }
}

@Composable internal fun StaticPage(page: String, modifier: Modifier) {
    key(page) {
        AndroidView(modifier = modifier.background(Color.White), factory = { context ->
            WebView(context).apply {
                settings.apply {
                    javaScriptEnabled = false
                    domStorageEnabled = false
                    allowFileAccess = false
                    allowContentAccess = false
                    blockNetworkLoads = true
                    mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                    cacheMode = WebSettings.LOAD_NO_CACHE
                    setSupportMultipleWindows(false)
                    builtInZoomControls = true
                    displayZoomControls = false
                }
                setOnLongClickListener { true }
                setDownloadListener { _, _, _, _, _ -> }
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?) = true
                    override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse? {
                        if (request?.url?.scheme == "data") return null
                        return WebResourceResponse("text/plain", "UTF-8", ByteArrayInputStream(ByteArray(0)))
                    }
                }
                loadDataWithBaseURL(null, page, "text/html", "UTF-8", null)
            }
        }, onRelease = { it.stopLoading(); it.destroy() })
    }
}

@Composable private fun LinkSheet(model: InboxModel, mail: Mail, close: () -> Unit) {
    val ctx = LocalContext.current
    var selected by remember { mutableIntStateOf(if (mail.links.size == 1) 0 else -1) }
    val link = mail.links.getOrNull(selected)
    ModalBottomSheet(onDismissRequest = close, containerColor = colors.surfaceContainer,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 22.dp).padding(bottom = 20.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                if (mail.links.size > 1 && link != null) BackButton { selected = -1 }
                else Icon(Icons.Outlined.Link, null)
                Text(if (link == null) "Links" else "View link", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
            }
            if (link == null) {
                mail.links.forEachIndexed { index, url ->
                    Row(Modifier.fillMaxWidth().clickable { selected = index }.padding(vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Text(url, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.weight(1f), maxLines = 3, overflow = TextOverflow.Ellipsis)
                        Icon(Icons.Outlined.ChevronRight, "View link")
                    }
                    HorizontalDivider()
                }
                return@Column
            }
            val local = link.isLocalLink()
            val original = link.webUrl()
            val saved = if (local) model.mapping(mail, link) else ""
            var edit by remember(link) { mutableStateOf(saved.isBlank()) }
            var origin by remember(link) { mutableStateOf(saved) }
            val target = if (local) mappedPreview(link, saved) else original?.toString()
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f)) { InfoLine("Original link", link, true) }
                IconButton(onClick = { ctx.copyMail(link) }) { Icon(Icons.Outlined.ContentCopy, "Copy URL") }
            }
            HorizontalDivider()
            if (local) {
                if (edit) {
                    Hint("Use a trusted HTTPS address that reaches ${mail.workstation}. Opening the preview sends the full path and query to that server.")
                    OutlinedTextField(origin, { origin = it }, label = { Text("Preview server") },
                        placeholder = { Text("https://dev.example.com") }, singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), modifier = Modifier.fillMaxWidth())
                    Button(onClick = { model.setMapping(mail, link, serverOrigin(origin, false)); edit = false },
                        enabled = mappedPreview(link, origin) != null, modifier = Modifier.fillMaxWidth()) { Text("Save preview server") }
                    if (saved.isNotEmpty()) TextButton(onClick = { model.setMapping(mail, link, ""); origin = "" }) { Text("Remove mapping") }
                } else {
                    InfoLine("Preview on ${mail.workstation}", target.orEmpty(), true)
                    TextButton(onClick = { edit = true }) { Text("Change preview server") }
                }
            } else if (target != null) {
                InfoLine("Open in browser", target, true)
                if (original?.isHttps != true) Hint("This link uses unencrypted HTTP.", amber)
            } else Hint("Only HTTP and HTTPS links without embedded credentials can open in a browser.")
            if (target != null && (!local || !edit)) Button(
                onClick = {
                    val opened = runCatching { ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(target)).addCategory(Intent.CATEGORY_BROWSABLE)) }
                    if (opened.isFailure) Toast.makeText(ctx, "No browser available", Toast.LENGTH_SHORT).show()
                }, modifier = Modifier.fillMaxWidth().heightIn(min = 50.dp)) { Text(if (local) "Open preview" else "Open in browser") }
            TextButton(onClick = { ctx.copyMail(link) }, modifier = Modifier.fillMaxWidth()) { Text("Copy original link") }
        }
    }
}
