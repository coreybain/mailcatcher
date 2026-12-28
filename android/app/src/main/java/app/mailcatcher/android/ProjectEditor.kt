@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package app.mailcatcher.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable internal fun ProjectEditor(model: InboxModel, initial: String, sender: String? = null, close: () -> Unit) {
    val scope = rememberCoroutineScope()
    val rules = model.fleet?.projects
    var project by remember { mutableStateOf(initial) }
    var name by remember { mutableStateOf("") }
    val previous = remember(project) { rules?.get(project) }
    var addresses by remember(project) { mutableStateOf((previous.orEmpty() + listOfNotNull(sender)).distinct()) }
    var input by remember { mutableStateOf("") }
    var saving by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var choosing by remember { mutableStateOf(false) }
    val target = project.ifEmpty { name.trim() }
    val settings = model.projectSettings(project)
    val suggestions = model.messages.asSequence().filter { it.displayProject == "Unsorted" }
        .map { it.projectSender }.filter { it.isNotBlank() && it !in addresses }.distinct().take(6).toList()

    fun add() {
        addresses = (addresses + input.split(',').map { it.trim().lowercase() }.filter { it.isNotBlank() }).distinct()
        input = ""
        error = null
    }

    fun save(remove: Boolean = false) {
        add()
        if (project.isEmpty() && target in rules.orEmpty()) {
            error = "That project already exists. Select it in the inbox to edit its senders."
            return
        }
        val senders = if (remove) emptyList() else addresses
        val conflict = rules?.entries?.find { it.key != target && it.value.any(senders::contains) }
        if (conflict != null) {
            error = "Remove ${conflict.value.first(senders::contains)} from ${model.projectTitle(conflict.key)} first."
            return
        }
        saving = true
        scope.launch {
            try {
                model.saveProject(target, senders, previous, remove)
                close()
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { error = e.userMessage(); saving = false }
        }
    }

    ModalBottomSheet(onDismissRequest = { if (!saving) close() },
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp)
            .padding(bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (sender != null) "Assign sender" else if (project.isEmpty()) "New project" else "Edit senders",
                    style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                TextButton(onClick = close, enabled = !saving) { Text("Cancel") }
                Button(onClick = { save() }, enabled = !saving && rules != null && target.isNotEmpty()) { Text("Save") }
            }
            if (rules == null) Hint("Connect to an updated listener or relay to manage projects.", amber)
            else if (model.fleet?.mode == "relay") Hint("Everyone on this relay shares these projects.")
            if (sender != null) {
                Box {
                    OutlinedButton(onClick = { choosing = true }, enabled = !saving) {
                        Text(model.projectTitle(project).ifEmpty { "New project" })
                        Icon(Icons.Outlined.ArrowDropDown, "Choose project")
                    }
                    DropdownMenu(choosing, { choosing = false }) {
                        (listOf("") + model.projects.filter { it != "Unsorted" && model.projectSettings(it)?.archived != true }).forEach { option ->
                            DropdownMenuItem(text = { Text(model.projectTitle(option).ifEmpty { "New project" }) },
                                onClick = { project = option; choosing = false; error = null })
                        }
                    }
                }
            }
            if (project.isEmpty()) OutlinedTextField(name, { name = it }, label = { Text("Project name") },
                singleLine = true, enabled = !saving, modifier = Modifier.fillMaxWidth())
            else if (sender == null) Section(model.projectTitle(project))
            Hint("Mailcatcher sorts existing and future mail from these addresses. Test runs and project headers take priority.")
            settings?.otherRules?.takeIf { it.isNotEmpty() }?.let {
                Hint("This project also sorts by $it. Saving senders here leaves those rules unchanged.")
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(input, { input = it }, label = { Text("Sender email address") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email), singleLine = true,
                    enabled = !saving, modifier = Modifier.weight(1f))
                TextButton(onClick = { add() }, enabled = !saving && input.isNotBlank()) { Text("Add") }
            }
            error?.let { Hint(it, colors.error) }
            addresses.forEach { address ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(address, Modifier.weight(1f))
                    IconButton(onClick = { addresses = addresses - address }, enabled = !saving) {
                        Icon(Icons.Outlined.RemoveCircleOutline, "Remove $address")
                    }
                }
            }
            if (suggestions.isNotEmpty()) Section("Recent unsorted senders")
            suggestions.forEach { address ->
                TextButton(onClick = { addresses = addresses + address }, enabled = !saving) {
                    Icon(Icons.Outlined.Add, null)
                    Text(address)
                }
            }
            if (previous != null && sender == null) TextButton(onClick = { removing = true }, enabled = !saving) {
                Text("Remove project", color = colors.error)
            }
        }
    }
    if (removing) AlertDialog(onDismissRequest = { removing = false },
        title = { Text("Remove ${model.projectTitle(target)} and its ${if (settings == null) "sender rules" else "shared settings"}?") },
        text = { Text((if (settings == null) "" else "This also removes its appearance and every sorting rule for everyone who uses this server. ") + "No mail will be deleted. Messages with an explicit project will still appear under that name.") },
        confirmButton = { TextButton(onClick = { removing = false; save(true) }) { Text("Remove", color = colors.error) } },
        dismissButton = { TextButton(onClick = { removing = false }) { Text("Cancel") } })
}
