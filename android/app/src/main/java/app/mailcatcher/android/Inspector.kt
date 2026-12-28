@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)

package app.mailcatcher.android

import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable internal fun Inspector(model: InboxModel, reader: Reader, initial: Int, close: () -> Unit) {
    var tab by rememberSaveable { mutableIntStateOf(initial) }
    val mail = reader.mail
    ModalBottomSheet(onDismissRequest = close, containerColor = colors.surfaceContainerLow,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().fillMaxHeight(.9f)) {
            Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Inspect", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f))
                if (mail.hasExperiment) TextButton(onClick = { close(); model.compare() }) { Text("Compare A/B") }
                IconButton(onClick = close) { Icon(Icons.Outlined.Close, "Close inspector") }
            }
            ScrollableTabRow(selectedTabIndex = tab, edgePadding = 8.dp, containerColor = colors.surfaceContainerLow) {
                listOf("Checks", "Tags", "Details", "Analytics", "Source").forEachIndexed { i, title ->
                    Tab(selected = i == tab, onClick = { tab = i }, text = { Text(title) })
                }
            }
            if (tab == 4) {
                Source(mail)
            } else key(tab) {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    when (tab) {
                        0 -> Findings(model, mail)
                        1 -> TagEditor(model, mail)
                        2 -> Details(model, mail)
                        3 -> Analytics(model, mail)
                    }
                }
            }
        }
    }
}

@Composable private fun Findings(model: InboxModel, mail: Mail) {
    Section("${mail.errors.quantity("error")} · ${mail.warnings.quantity("warning")}")
    Hint("${mail.findings.count { it.severity == "passed" }} passed · ${mail.findings.count { it.severity == "unchecked" }} unchecked")
    if (mail.run.isNotBlank()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f).padding(end = 10.dp)) {
                Text("Watch this run")
                if (!model.alerts) Hint("Turn on run notifications in Devices for alerts.")
                else if (!model.watchedOnly) Hint("Alerts currently cover all runs. Change this in Devices.")
            }
            Switch(checked = model.isWatched(mail), onCheckedChange = { model.watch(mail, it) })
        }
    }
    if ((mail.text.isBlank() && mail.html.isNotBlank()) || mail.links.any { it.isLocalLink() }) {
        Fixes(model, mail)
    }
    if (mail.findings.isEmpty()) Hint("No checks were reported for this email.")
    mail.findings.sortedBy { listOf("error", "warning", "unchecked", "passed").indexOf(it.severity) }.forEach {
        HorizontalDivider()
        val color = when (it.severity) {
            "passed" -> green
            "error" -> colors.error
            "warning" -> amber
            else -> colors.onSurfaceVariant
        }
        Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Hint("${it.severity.replaceFirstChar(Char::uppercase)} · ${it.rule}", color)
            Text(it.message, style = MaterialTheme.typography.bodyLarge)
            if (it.location.isNotBlank()) Hint(it.location)
            if (it.fix.isNotBlank()) InfoLine("Suggested fix", it.fix)
        }
    }
}

@Composable private fun Fixes(model: InboxModel, mail: Mail) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    OutlinedButton(onClick = { expanded = !expanded }) {
        Text(if (expanded) "Hide simulation" else "Preview fixes")
    }
    if (!expanded) return
    val local = mail.links.filter { it.isLocalLink() }
    val origins = local.associateWith { model.mapping(mail, it) }
    var preview by remember(mail.id, origins) { mutableStateOf<FixPreview?>(null) }
    LaunchedEffect(mail.id, origins) {
        preview = withContext(Dispatchers.Default) { simulateFixes(mail, origins) }
    }
    val result = preview
    if (result == null) {
        LinearProgressIndicator(Modifier.fillMaxWidth())
        return
    }
    OutlinedCard {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Section("Simulated changes")
            Hint("The original email stays unchanged. Send a revised template to verify these fixes.")
            if (result.text.isNotBlank()) {
                InfoLine("Suggested plain text", result.text.take(3000))
                if (result.text.length > 3000) Hint("Showing the first 3,000 characters.")
            }
            result.previews.forEach { (original, target) ->
                InfoLine("Local link", original, true)
                InfoLine("Preview link", target, true)
            }
            if (local.size > result.previews.size) Hint("Map local destinations under Links to preview replacements.")
            if (result.text.isNotBlank() || result.previews.isNotEmpty()) {
                InfoLine("Approximate size", "${mail.size.asSize()} → ${result.estimatedBytes.asSize()}")
                Hint("Estimate includes one replacement per distinct link and excludes changes to MIME boundaries and encoding.")
            }
        }
    }
}

@Composable private fun TagEditor(model: InboxModel, mail: Mail) {
    var draft by remember(mail.tags) { mutableStateOf(mail.tags) }
    var adding by remember { mutableStateOf("") }
    val values = adding.split(',').map { it.trim().lowercase() }.filter { it.isNotBlank() }
    fun add() { draft = (draft + values).distinct(); adding = "" }
    Section("Message tags")
    Hint("Tag this capture to find it in the inbox or in a run. The original email stays unchanged.")
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        draft.forEach { tag ->
            InputChip(selected = true, onClick = { draft = draft - tag }, enabled = !model.savingTags,
                label = { Text(tag) }, trailingIcon = { Icon(Icons.Outlined.Close, "Remove $tag", Modifier.size(16.dp)) })
        }
    }
    OutlinedTextField(adding, { adding = it }, modifier = Modifier.fillMaxWidth(), label = { Text("Add tags") },
        placeholder = { Text("checkout, variant-a") }, singleLine = true, enabled = !model.savingTags,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { add() }),
        trailingIcon = { IconButton(onClick = { add() }, enabled = values.isNotEmpty()) { Icon(Icons.Outlined.Add, "Add") } })
    model.readingError?.let { Hint(it, colors.error) }
    val next = (draft + values).distinct()
    val valid = next.size <= 32 && next.all { it.toByteArray().size <= 64 && !it.any(Char::isISOControl) }
    if (!valid) Hint("Use up to 32 tags of 64 bytes each, with no control characters.", colors.error)
    Button(onClick = { add(); model.clearDetailError(); model.setTags(next) }, enabled = valid && next != mail.tags && !model.savingTags,
        modifier = Modifier.fillMaxWidth()) { Text(if (model.savingTags) "Saving…" else "Save tags") }
    if (mail.hasExperiment) {
        InfoLine("Experiment", mail.experiment)
        Hint("Assign variant-a to one message and variant-b to another in this run, then choose Compare A/B.")
    } else Hint("A/B comparison needs two messages from the same test run with an experiment name.")
}

@Composable private fun Details(model: InboxModel, mail: Mail) {
    Section("Delivery")
    SelectionContainer {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            InfoLine("Subject", mail.title)
            InfoLine("Captured", mail.captured.toString())
            InfoLine("From", mail.from)
            InfoLine("To", mail.to)
            InfoLine("Reply-To", mail.replyTo)
            InfoLine("MAIL FROM", mail.mailFrom.ifBlank { "<>" }, true)
            InfoLine("RCPT TO", mail.recipients.joinToString("\n"), true)
            InfoLine("Workstation", mail.workstation)
            model.fleet?.workstations?.find { it.name == mail.workstation }?.let {
                InfoLine("Last sync", it.sync?.localTime(true) ?: "Unknown")
                UploadHistory(it.expiredUploads)
            }
            InfoLine("Run name", mail.runName)
            InfoLine("Run ID", mail.run, true)
            InfoLine("Capture ID", mail.id, true)
            InfoLine("Template", mail.template)
            InfoLine("Experiment", mail.experiment)
        }
    }
    HorizontalDivider()
    Section("MIME parts")
    mail.parts.forEach { part ->
        InfoLine(part.location, listOf(part.type, part.charset, part.encoding).filter(String::isNotBlank).joinToString(" · "), true)
    }
    Hint("${mail.images.quantity("image")} · ${mail.links.size.quantity("distinct link")} · ${mail.attachments.size.quantity("file")}")
    mail.attachments.forEachIndexed { index, file ->
        val name = file.name.ifBlank { "attachment-${index + 1}" }
        InfoLine(name, listOf(file.type, file.size.asSize(), file.cid).filter(String::isNotBlank).joinToString(" · "))
        if (file.data.isNotBlank() || file.size == 0L) SaveFile(name, "Save file") {
            Base64.getDecoder().decode(file.data)
        }
    }
    HorizontalDivider()
    Section("Headers")
    SelectionContainer {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            for ((name, values) in mail.headers.toSortedMap()) InfoLine(name, values.joinToString("\n"), true)
        }
    }
}

@Composable private fun SaveFile(filename: String, title: String, bytes: () -> ByteArray) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        if (uri != null) scope.launch {
            val ok = withContext(Dispatchers.IO) {
                runCatching { requireNotNull(ctx.contentResolver.openOutputStream(uri)).use { it.write(bytes()) } }.isSuccess
            }
            Toast.makeText(ctx, if (ok) "File saved" else "Could not save the file.", Toast.LENGTH_SHORT).show()
        }
    }
    OutlinedButton(onClick = { save.launch(filename.substringAfterLast('/').substringAfterLast('\\').ifBlank { "attachment" }) }) {
        Text(title)
    }
}

@Composable private fun Source(mail: Mail) {
    val ctx = LocalContext.current
    Row(Modifier.padding(horizontal = 18.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        SaveFile("message.eml", "Save original") {
            if (mail.sourceBytes.isNotEmpty()) Base64.getDecoder().decode(mail.sourceBytes) else mail.source.toByteArray()
        }
        if (mail.source.length < 200_000) TextButton(onClick = { ctx.copyMail(mail.source) }) { Text("Copy source") }
    }
    if (mail.sourceBytes.isNotEmpty()) Hint("Some bytes cannot display as UTF-8. Save the original to keep them.", amber, Modifier.padding(16.dp))
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 18.dp)) {
        items((mail.source.length + 4095) / 4096) { i ->
            SelectionContainer {
                Text(mail.source.substring(i * 4096, minOf(mail.source.length, (i + 1) * 4096)),
                    fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

@Composable private fun Analytics(model: InboxModel, mail: Mail) {
    Section("This capture")
    InfoLine("Size", "${mail.size.asSize()} · ${mail.size.quantity("byte")}")
    InfoLine("SMTP transaction", "${mail.smtpMs} ms")
    InfoLine("Content", "${mail.links.size.quantity("link")} · ${mail.images.quantity("image")} · ${mail.attachments.size.quantity("file")}")
    InfoLine("Plain text", if (mail.text.isBlank()) "Missing" else "Present")
    HorizontalDivider()
    when {
        model.fleet?.hasExpiredUploads == true ->
            Hint("Partial history. Some mail expired before upload confirmation. See Devices for counts.", amber)
        model.offline -> Hint("Partial history. Showing emails saved on this phone.", amber)
        model.fleet?.partial == true -> Hint("Partial history. Some mail is waiting to sync.", amber)
    }
    if (mail.template.isBlank()) {
        Hint("This message has no template name. Template history needs X-Mailcatcher-Template on each send.")
        return
    }
    val samples = model.messages.filter { it.project == mail.project && it.template == mail.template }
    Section(mail.template)
    if (samples.isEmpty()) { Hint("No recent captures for this template."); return }
    val largest = samples.maxOf { it.size }.coerceAtLeast(1)
    val times = samples.map { it.smtpMs }.sorted()
    val median = (times[(times.size - 1) / 2] + times[times.size / 2]) / 2
    Hint("${samples.size.quantity("recent capture")} in ${model.projectTitle(mail.displayProject)} · ${samples.count { it.issues.isNotEmpty() }} with issues · median SMTP $median ms")
    Hint("Message sizes, newest first. The longest bar is ${largest.asSize()}.")
    samples.take(20).forEach { sample ->
        val missing = sample.findings.any { it.rule == "mime.no_plain_text" && it in sample.issues }
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Hint("${sample.captured.localTime(true)} · ${sample.size.asSize()} · ${sample.issues.size.quantity("issue")}")
            LinearProgressIndicator(progress = { sample.size.toFloat() / largest }, modifier = Modifier.fillMaxWidth(),
                color = if (sample.errors > 0) colors.error else if (sample.warnings > 0) amber else colors.primary)
            Hint(sample.origin + if (missing) " · Missing plain text" else "")
        }
    }
}

@Composable internal fun Compare(model: InboxModel) {
    val pair = model.variants
    ModalBottomSheet(onDismissRequest = model::closeCompare, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp).padding(bottom = 18.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Compare A/B", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                IconButton(onClick = model::closeCompare) { Icon(Icons.Outlined.Close, "Close comparison") }
            }
            if (pair == null) {
                val error = model.compareError
                if (error == null) LinearProgressIndicator(Modifier.fillMaxWidth()) else Hint(error, colors.error)
                return@Column
            }
            val a = pair.first.mail
            val b = pair.second.mail
            var expected by remember { mutableStateOf(pair.first.value.orEmpty()) }
            var checked by remember { mutableStateOf<String?>(null) }
            var previewB by remember { mutableStateOf(false) }
            Section(a.experiment)
            Hint(a.origin)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                listOf("A" to a, "B" to b).forEach { (label, m) ->
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Section("Variant $label")
                        Text(m.title)
                        Hint("${m.size.asSize()} · ${m.issues.size.quantity("issue")}", if (m.issues.isNotEmpty()) amber else colors.onSurfaceVariant)
                        Hint("${m.links.size.quantity("link")} · ${m.attachments.size.quantity("file")}")
                        Hint(m.tags.joinToString(" · "))
                        InfoLine("Capture ID", m.id, true)
                    }
                }
            }
            OutlinedTextField(expected, { expected = it; checked = null }, singleLine = true,
                label = { Text("Expected text") }, modifier = Modifier.fillMaxWidth())
            Button(onClick = { checked = expected }, enabled = expected.isNotBlank(), modifier = Modifier.fillMaxWidth()) { Text("Check both emails") }
            checked?.let { needle ->
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    listOf("A" to a, "B" to b).forEach { (label, m) ->
                        var results by remember(m.id, needle) { mutableStateOf<Map<String, Boolean>?>(null) }
                        LaunchedEffect(m.id, needle) {
                            results = withContext(Dispatchers.Default) { checks(m, needle) }
                        }
                        Column(Modifier.weight(1f)) {
                            results?.let { entries ->
                                Section("$label · ${entries.values.count { it }} of 4 passed")
                                entries.forEach { (name, pass) -> Hint((if (pass) "✓ " else "× ") + name, if (pass) green else colors.error) }
                            }
                        }
                    }
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = !previewB, onClick = { previewB = false }, label = { Text("Preview A") })
                FilterChip(selected = previewB, onClick = { previewB = true }, label = { Text("Preview B") })
            }
            MailPreview(model, if (previewB) pair.second else pair.first, false, Modifier.fillMaxWidth().height(390.dp))
        }
    }
}

internal fun checks(mail: Mail, expected: String): Map<String, Boolean> {
    val incomplete = mail.findings.any {
        it.rule in setOf("link.unsupported", "link.limit", "inspection.incomplete", "inspection.limit")
    }
    return linkedMapOf(
        "Expected text" to (mail.text.contains(expected) || org.jsoup.parser.Parser.unescapeEntities(mail.html, false).contains(expected)),
        "One link" to (!incomplete && mail.links.size == 1),
        "Plain text" to mail.text.isNotBlank(),
        "HTTPS only" to (!incomplete && mail.links.all { it.webUrl()?.isHttps == true })
    )
}
