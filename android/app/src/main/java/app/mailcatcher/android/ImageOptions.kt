package app.mailcatcher.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException

internal data class ImagePreview(val page: String, val failed: Boolean)

@Composable
internal fun ImageOptions(model: InboxModel, reader: Reader, modifier: Modifier) {
    val hosts = reader.mail.imageHosts
    var once by remember { mutableStateOf(emptySet<String>()) }
    val allowed = hosts.filter { it in model.trustedImages || it in once }
    var retry by remember { mutableIntStateOf(0) }
    var show by remember { mutableStateOf(false) }
    var preview by remember(allowed) { mutableStateOf<ImagePreview?>(null) }
    LaunchedEffect(allowed, retry) {
        if (allowed.isEmpty()) return@LaunchedEffect
        preview = try {
            model.previewImages(reader.mail, allowed)
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            ImagePreview(preview?.page ?: reader.page, failed = true)
        }
    }
    val failed = preview?.failed == true
    Column(modifier) {
        StaticPage(preview?.page ?: reader.page, Modifier.weight(1f).fillMaxWidth())
        TextButton(onClick = { show = true }) {
            Text(when {
                failed -> "Retry images"
                allowed.size < hosts.size -> "Load images"
                else -> "Images"
            })
        }
    }
    if (show) {
        AlertDialog(
            onDismissRequest = { show = false },
            title = { Text("Email images") },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text("Loading an image can tell its host when you open this email. Always allowed hosts load automatically on this device.")
                    hosts.forEach { host ->
                        HorizontalDivider(Modifier.padding(vertical = 12.dp))
                        Text(host, style = MaterialTheme.typography.titleSmall)
                        if (host in model.trustedImages) {
                            TextButton(onClick = {
                                model.trustImages(host, false)
                                show = false
                            }) { Text("Stop trusting this host") }
                        } else {
                            if (host !in once) {
                                TextButton(onClick = {
                                    once = once + host
                                    show = false
                                }) { Text("Load once") }
                            }
                            TextButton(onClick = {
                                once = once - host
                                model.trustImages(host, true)
                                show = false
                            }) { Text("Always allow") }
                        }
                    }
                }
            },
            dismissButton = {
                if (failed) TextButton(onClick = { retry++; show = false }) { Text("Retry images") }
            },
            confirmButton = { TextButton(onClick = { show = false }) { Text("Done") } },
        )
    }
}
