@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)

package app.mailcatcher.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.time.Instant

@Composable internal fun Inbox(model: InboxModel, devices: () -> Unit) {
    val filter = model.filter
    val settings = model.fleet?.settings.orEmpty()
    val rows = remember(model.messages, filter, settings) {
        model.messages.filter { filter.matches(it, model.projectTitle(it.displayProject)) }
    }
    var filters by rememberSaveable { mutableStateOf(false) }
    var searching by rememberSaveable { mutableStateOf(filter.text.isNotEmpty()) }
    val (archived, active) = model.projects.partition { settings[it]?.archived == true }
    var openArchive by rememberSaveable { mutableStateOf(false) }
    val showArchive = openArchive || filter.project in archived
    val projects = if (showArchive) active + archived else active
    var editing by remember { mutableStateOf<String?>(null) }
    editing?.let { project -> ProjectEditor(model, project) { editing = null } }
    val scroll = rememberLazyListState()
    // A keyed list normally keeps the old top row pinned when new items
    // arrive. Follow incoming mail only if the reader was already at the top.
    val newest = rows.firstOrNull()?.id
    var previousTop by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(filter) { scroll.scrollToItem(0) }
    LaunchedEffect(newest) {
        val first = scroll.layoutInfo.visibleItemsInfo.firstOrNull()
        if (previousTop != null && first?.key == previousTop &&
            scroll.firstVisibleItemScrollOffset == 0 && !scroll.isScrollInProgress) {
            scroll.scrollToItem(0)
        }
        previousTop = newest
    }
    Column(Modifier.fillMaxSize()) {
        TopAppBar(title = { Text("Inbox", style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold) },
            actions = {
                IconButton(onClick = { searching = !searching; if (!searching) model.filter = filter.copy(text = "") }) {
                    Icon(if (searching) Icons.Outlined.Close else Icons.Outlined.Search, "Search")
                }
                IconButton(onClick = { model.reload() }, enabled = !model.refreshBusy) {
                    Icon(Icons.Outlined.Refresh, "Refresh inbox")
                }
                IconButton(onClick = devices) {
                    BadgedBox(badge = { if (model.approvals.isNotEmpty()) Badge { Text(model.approvals.size.toString()) } }) {
                        Icon(Icons.Outlined.Devices, "Devices and settings")
                    }
                }
            })
        if (searching) OutlinedTextField(filter.text, { model.filter = filter.copy(text = it) },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
            placeholder = { Text("Search subject, address or run") }, singleLine = true, shape = RoundedCornerShape(16.dp))
        Row(Modifier.padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            LazyRow(Modifier.weight(1f), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                item { FilterChip(selected = filter.project == null, onClick = { model.filter = filter.copy(project = null) },
                    label = { Text("All projects") }, shape = CircleShape) }
                item {
                    AssistChip(onClick = { editing = "" }, label = { Text("New project") }, shape = CircleShape,
                        leadingIcon = { Icon(Icons.Outlined.Add, null, Modifier.size(18.dp)) })
                }
                items(projects) { project ->
                    FilterChip(selected = filter.project == project, onClick = { model.filter = filter.copy(project = project) },
                        leadingIcon = if (settings[project]?.hasAppearance == true) {
                            { ProjectBadge(project, settings[project], model.logos[project], 18.dp) }
                        } else null,
                        label = { Text(model.projectTitle(project) + if (project in archived) " (archived)" else "", maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 160.dp)) },
                        shape = CircleShape)
                }
                if (archived.isNotEmpty() && filter.project !in archived) item {
                    AssistChip(onClick = { openArchive = !openArchive }, shape = CircleShape,
                        label = { Text(if (openArchive) "Hide archived" else "Archived (${archived.size})") },
                        leadingIcon = { Icon(Icons.Outlined.Archive, null, Modifier.size(18.dp)) })
                }
            }
            IconButton(onClick = { filters = true }) {
                BadgedBox(badge = { if (filter.count > 0) Badge { Text(filter.count.toString()) } }) {
                    Icon(Icons.Outlined.Tune, "Filter by workstation, tag or issue")
                }
            }
        }
        if (filter.project != null && filter.project != "Unsorted") {
            TextButton(onClick = { editing = filter.project }, modifier = Modifier.padding(horizontal = 12.dp)) {
                Icon(Icons.Outlined.Group, null, Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp))
                Text("Edit senders for ${model.projectTitle(filter.project)}", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        if (model.offline || model.problem != null || model.fleet?.partial == true ||
            model.fleet?.workstations?.any { it.seen?.isBefore(Instant.now().minusSeconds(180)) != false } == true) {
            val warning = when {
                model.offline -> "Offline · Last refreshed ${model.savedAt?.localTime(true) ?: "never"}"
                model.problem != null -> model.problem.orEmpty()
                model.fleet?.hasExpiredUploads == true -> "Mail expired before upload confirmation. Check devices for details."
                else -> "Some workstations may have unsynced mail."
            }
            Row(Modifier.fillMaxWidth().clickable(onClick = devices).padding(horizontal = 20.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.CloudOff, null, tint = amber, modifier = Modifier.size(18.dp))
                Hint(warning, amber, Modifier.weight(1f))
                Icon(Icons.Outlined.ChevronRight, "Check devices", tint = amber)
            }
        }
        if (model.refreshBusy && model.messages.isEmpty()) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (rows.isEmpty()) {
            val filtered = filter.count > 0 || filter.text.isNotBlank()
            Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                Icon(if (filtered) Icons.Outlined.SearchOff else Icons.Outlined.Inbox, null, tint = colors.primary, modifier = Modifier.size(60.dp))
                Spacer(Modifier.height(16.dp))
                Section(if (filtered) "No matching emails" else "Waiting for mail")
                Spacer(Modifier.height(8.dp))
                Hint(if (filtered) "Try fewer tags or a different project." else model.fleet?.smtp?.takeIf { it.isNotBlank() }?.let {
                    "Point your development server at $it."
                } ?: "New mail from paired workstations will appear here.")
                TextButton(onClick = { if (filtered) model.filter = MailFilter() else devices() }) {
                    Text(if (filtered) "Clear filters" else "Check devices")
                }
            }
        } else {
            LazyColumn(state = scroll, modifier = Modifier.fillMaxSize()) {
                items(rows, key = { it.id }) { mail ->
                    val project = mail.displayProject
                    MailRow(mail, model.projectTitle(project), mail.id in model.fleet?.saved.orEmpty(),
                        badge = { ProjectBadge(project, settings[project], model.logos[project], 42.dp) }) { model.openMail(mail.id) }
                }
                item {
                    Hint("${rows.size} of ${model.messages.size.quantity("recent email")}", modifier = Modifier.padding(20.dp))
                }
            }
        }
    }
    if (filters) ModalBottomSheet(onDismissRequest = { filters = false },
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 22.dp).padding(bottom = 22.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Filters", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                TextButton(onClick = { model.filter = MailFilter() }) { Text("Clear all") }
            }
            FilterChip(filter.issuesOnly, { model.filter = filter.copy(issuesOnly = !filter.issuesOnly) }, label = { Text("Has warnings or errors") })
            Section("Workstation")
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                model.messages.map { it.workstation }.distinct().sorted().forEach {
                    FilterChip(filter.station == it, { model.filter = filter.copy(station = it.takeUnless { it == filter.station }) },
                        label = { Text(it.ifBlank { "Unknown" }) })
                }
            }
            Section("Match every selected tag")
            val tags = (model.messages.flatMap { it.tags } + filter.tags).distinct().sorted()
            if (tags.isEmpty()) Hint("You can add tags in the message inspector.")
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                tags.forEach {
                    FilterChip(it in filter.tags, { model.filter = filter.copy(tags = if (it in filter.tags) filter.tags - it else filter.tags + it) },
                        label = { Text(it) })
                }
            }
            Button(onClick = { filters = false }, modifier = Modifier.fillMaxWidth()) { Text("Show ${rows.size.quantity("match", "matches")}") }
        }
    }
}

@Composable private fun MailRow(
    mail: Mail, title: String, saved: Boolean, badge: @Composable () -> Unit, open: () -> Unit,
) {
    Row(Modifier.fillMaxWidth().clickable(onClick = open).padding(horizontal = 18.dp, vertical = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(14.dp)) {
        badge()
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(title, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                if (saved) Icon(Icons.Outlined.BookmarkBorder, "Saved", Modifier.padding(end = 4.dp).size(15.dp), tint = colors.onSurfaceVariant)
                Text(mail.captured.localTime(), style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
            }
            Text(mail.title, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyLarge)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Icon(Icons.Outlined.Computer, null, Modifier.size(15.dp), tint = colors.onSurfaceVariant)
                Text(mail.origin, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant, modifier = Modifier.weight(1f))
                if (mail.issues.isNotEmpty()) {
                    val color = if (mail.errors > 0) colors.error else amber
                    Icon(Icons.Outlined.WarningAmber, "Issues", Modifier.size(15.dp), tint = color)
                    val count = if (mail.errors > 0) mail.errors else mail.warnings
                    val label = if (mail.errors > 0) "error" else "warning"
                    Text(count.quantity(label), style = MaterialTheme.typography.labelMedium, color = color)
                }
            }
            if (mail.tags.isNotEmpty()) Text(mail.tags.joinToString("   ") { "#$it" }, color = colors.primary,
                maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium)
        }
    }
    HorizontalDivider(Modifier.padding(start = 74.dp))
}
