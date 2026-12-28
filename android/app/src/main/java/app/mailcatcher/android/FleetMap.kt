package app.mailcatcher.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ViewList
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import java.time.Instant

@Composable
internal fun FleetMap(fleet: Fleet, offline: Boolean, address: String) {
    val context = LocalContext.current
    var expanded by rememberSaveable { mutableStateOf<String?>(null) }
    var list by rememberSaveable { mutableStateOf(false) }
    val cutoff = Instant.now().minusSeconds(120)
    val online = fleet.workstations.count { it.seen?.isAfter(cutoff) == true }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Section("Fleet map")
        Spacer(Modifier.weight(1f))
        IconButton(onClick = { list = !list }) {
            Icon(if (list) Icons.Outlined.Hub else Icons.AutoMirrored.Outlined.ViewList, if (list) "Show map" else "Show list")
        }
    }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(Icons.Outlined.Hub, "Relay", tint = colors.primary)
        Text(if (offline) "Relay unavailable" else "$online of ${fleet.workstations.size} workstations online")
    }
    val nodes = fleet.workstations + fleet.readers
    if (nodes.isEmpty()) Hint("Link a workstation to see its sync status here.")
    Column {
        nodes.forEachIndexed { index, device ->
            val reader = index >= fleet.workstations.size
            val active = !offline && device.seen?.isAfter(cutoff) == true
            val chosen = expanded == device.id
            val tint = when {
                !active -> colors.outline
                !reader && device.pending > 0 -> amber
                else -> colors.primary
            }
            val state = when {
                offline -> "Status unknown"
                !active -> if (reader) "Idle" else "Offline"
                reader -> if (device.id == fleet.deviceID) "This phone" else "Reading"
                device.pending > 0 -> "${device.pending} waiting"
                device.sync == null -> "Connecting"
                else -> "Synced"
            }
            val line = colors.outlineVariant
            val branch = if (list) Modifier else Modifier.drawBehind {
                val x = 12.dp.toPx()
                val y = size.height / 2
                val w = 1.5.dp.toPx()
                drawLine(line, Offset(x, if (index == 0) -16.dp.toPx() else 0f),
                    Offset(x, if (index == nodes.lastIndex) y else size.height), w)
                drawLine(tint, Offset(x, y), Offset(36.dp.toPx(), y), w)
                drawCircle(tint, 3.dp.toPx(), Offset(x, y))
            }.padding(start = 36.dp)
            Surface(
                onClick = { expanded = if (chosen) null else device.id },
                shape = MaterialTheme.shapes.medium,
                color = if (chosen) colors.secondaryContainer else colors.surfaceContainer,
                modifier = branch.fillMaxWidth().padding(vertical = 4.dp).semantics { selected = chosen },
            ) {
                Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Icon(if (reader) Icons.Outlined.Devices else Icons.Outlined.Computer, null, tint = tint)
                    Column(Modifier.weight(1f)) {
                        Text(device.name, fontWeight = FontWeight.SemiBold)
                        Hint((if (reader) "Reader" else "Upload") + " · " + state)
                        if (chosen) {
                            Hint("Last seen ${device.seen?.localTime(true) ?: "unknown"}")
                            if (!reader) {
                                Hint("Last sync ${device.sync?.localTime(true) ?: "unknown"} · ${device.pending} pending")
                                UploadHistory(device.expiredUploads)
                            } else Hint("Can read recent mail and approve devices.")
                        }
                    }
                    Icon(if (chosen) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null)
                }
            }
        }
    }
    if (fleet.webbuildr) {
        var linking by rememberSaveable { mutableStateOf(false) }
        TextButton(onClick = { linking = !linking }) { Text("Link another device") }
        if (linking) {
            Hint("Copy the address for a new reader or the command for a Mac or Linux service. Compare codes before approving.")
            fun copy(text: String) {
                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("Mailcatcher fleet", text))
            }
            OutlinedButton(onClick = { copy(address) }) { Text("Copy fleet address") }
            OutlinedButton(onClick = { copy("sudo mcatch link --url '${address.replace("'", "'\\''")}'") }) {
                Text("Copy link command")
            }
        }
    }
}
