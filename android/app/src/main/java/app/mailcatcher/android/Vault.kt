package app.mailcatcher.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Account and cache live only in this installation. A profile switch discards the old history. */
internal class Vault(context: Context) {
    private val root = File(context.noBackupFilesDir, "mail")
    private val key by lazy {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        store.getKey(ALIAS, null) as? SecretKey ?: KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore"
        ).apply {
            init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
        }.generateKey()
    }

    companion object {
        private const val ALIAS = "mailcatcher.android.v1"
        private val lock = Any()
        private fun id(value: String) = Base64.getUrlEncoder().withoutPadding().encodeToString(
            MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        )
    }

    private fun write(name: String, json: JSONObject) {
        root.mkdirs()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.ENCRYPT_MODE, key)
            updateAAD(name.toByteArray())
        }
        val bytes = cipher.doFinal(json.toString().toByteArray())
        val target = AtomicFile(File(root, name))
        val output = target.startWrite()
        try {
            output.write(cipher.iv)
            output.write(bytes)
            target.finishWrite(output)
        } catch (e: Exception) {
            target.failWrite(output)
            throw e
        }
    }

    private fun read(name: String): JSONObject? {
        val file = AtomicFile(File(root, name))
        if (!file.baseFile.exists()) return null
        val bytes = file.readFully()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
            updateAAD(name.toByteArray())
        }
        return JSONObject(cipher.doFinal(bytes, 12, bytes.size - 12).decodeToString())
    }

    private fun bodyFile(message: String) = "body-" + id(message)
    private fun active(connection: Connection): Boolean {
        val row = read("account") ?: return false
        return row.str("url") == connection.server && row.str("token") == connection.token &&
            row.str("pairing") == connection.pairing
    }

    fun account(): Connection? = synchronized(lock) {
        read("account")?.let {
            if (it.str("pairing").isBlank()) {
                it.put("pairing", java.util.UUID.randomUUID().toString())
                write("account", it)
            }
            Connection(it.getString("url"), it.getString("token"), it.getString("pairing"))
        }
    }

    fun connect(connection: Connection) = synchronized(lock) {
        clear()
        write("account", JSONObject().put("url", connection.server).put("token", connection.token).put("pairing", connection.pairing))
    }

    fun clear() = synchronized(lock) {
        check(root.deleteRecursively()) { "Cannot remove offline data" }
    }

    fun saveList(connection: Connection, snapshot: Snapshot) = synchronized(lock) {
        if (!active(connection)) return@synchronized
        val retained = snapshot.retained()
        write("inbox", JSONObject().put("time", snapshot.time).put("status", snapshot.status).put("messages", snapshot.messages))
        prune(retained)
    }

    private fun prune(messages: List<Mail>) {
        val allowed = messages.mapTo(HashSet()) { bodyFile(it.id) }
        var total = 0L
        root.listFiles()?.filter { it.name.startsWith("body-") }?.sortedByDescending { it.lastModified() }
            ?.forEach { file ->
                if (file.name !in allowed || total + file.length() > 32L * 1024 * 1024) file.delete()
                else total += file.length()
            }
    }

    fun inbox(): Snapshot? = synchronized(lock) {
        read("inbox")?.let {
            val snapshot = Snapshot(it.getJSONArray("messages"), it.getJSONObject("status"), it.getLong("time"))
            val valid = snapshot.retained()
            if (valid.size != snapshot.messages.length()) {
                prune(valid)
                val kept = JSONArray()
                val ids = valid.mapTo(HashSet()) { mail -> mail.id }
                it.objects("messages").filter { row -> row.str("id") in ids }.forEach { row -> kept.put(row) }
                write("inbox", it.put("messages", kept))
            }
            snapshot
        }
    }

    fun saveBody(connection: Connection, row: JSONObject, messages: List<Mail>) = synchronized(lock) {
        if (active(connection)) {
            write(bodyFile(row.getString("id")), row)
            prune(messages)
        }
    }

    fun body(connection: Connection, message: Mail): Mail? = synchronized(lock) {
        if (!active(connection)) return@synchronized null
        read(bodyFile(message.id))?.let { Mail.parse(it).copy(tags = message.tags, project = message.project, projectSender = message.projectSender) }
    }

    fun options(): JSONObject = synchronized(lock) { read("options") ?: JSONObject() }

    fun settings(connection: Connection): JSONObject? = synchronized(lock) {
        if (active(connection)) options() else null
    }

    // All producers share this lock. Publish a notification only after its one-time route is durable.
    fun update(
        connection: Connection,
        committed: () -> Unit = {},
        modify: (JSONObject) -> Unit,
    ) = synchronized(lock) {
        if (active(connection)) {
            val current = options()
            val before = current.toString()
            modify(current)
            if (current.toString() != before) write("options", current)
            committed()
        }
    }
}
