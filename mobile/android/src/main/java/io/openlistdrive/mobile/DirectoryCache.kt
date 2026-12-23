package io.openlistdrive.mobile

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.*
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal data class Folder(
    val batch: Batch, val pages: Int, val time: Long = System.currentTimeMillis(),
    val grid: Pair<Int, Int> = 0 to 0, val list: Pair<Int, Int> = 0 to 0,
    val pageEnds: List<Int> = listOf(batch.entries.size),
    val received: Int = batch.entries.size
) {
    fun fresh(now: Long = System.currentTimeMillis()) = now - time in 0L until 120_000L
    fun append(page: Batch): Folder {
        val merged = (batch.entries + page.entries).distinctBy { it.path }
        check(merged.size > batch.entries.size || page.next == 0) { "服务端返回了重复页，请刷新目录" }
        return copy(batch = page.copy(entries = merged), pages = pages + 1,
            pageEnds = pageEnds + merged.size, received = received + page.entries.size)
    }

    // Keep boundaries in raw coordinates even when a later poster hides a sidecar.
    fun ordered(visible: List<Entry>, by: SortOption, descending: Boolean): List<Entry> {
        if (pageEnds.size == 1) return SidecarAnalyzer.sort(visible, by, descending)
        val paths = if (visible.size == batch.entries.size) null else visible.mapTo(HashSet()) { it.path }
        return buildList(visible.size) {
            var start = 0
            for (end in pageEnds) {
                val page = batch.entries.subList(start, end)
                addAll(SidecarAnalyzer.sort(if (paths == null) page else page.filter { it.path in paths }, by, descending))
                start = end
            }
        }
    }
}

internal class FolderHistory {
    private val history = LinkedHashMap<String, Folder>(24, .75f, true)
    @Synchronized operator fun get(path: String) = history[path]
    @Synchronized fun put(path: String, folder: Folder) {
        history[path] = folder
        while (history.size > 24 || history.values.sumOf { it.batch.entries.size } > 4000)
            history.remove(history.keys.first())
    }
    @Synchronized fun position(path: String, grid: Pair<Int, Int>, list: Pair<Int, Int>) {
        history[path]?.let { history[path] = it.copy(grid = grid, list = list) }
    }
    @Synchronized fun remove(paths: Set<String>) { paths.forEach { history.remove(it) } }
    @Synchronized fun clear() = history.clear()
}

// Memory holds loaded pages. Persist only the first page, including signed URLs,
// authenticated against the site and path. Keystore failures mean a cache miss.
internal class DirectoryCache(
    cacheDir: File, site: String,
    keyProvider: () -> SecretKey = ::directoryKey
) {
    val memory = FolderHistory()
    private val root = File(cacheDir, "directories-v1")
    private val prefix = digest(site) + "-"
    @Volatile var generation = 0L
        private set

    private fun digest(value: String) = MessageDigest.getInstance("SHA-256")
        .digest(value.toByteArray()).joinToString("") { "%02x".format(it) }

    private val key by lazy(keyProvider)

    suspend fun read(path: String): Folder? = withContext(Dispatchers.IO) {
        runCatching {
            val f = File(root, prefix + digest(path))
            if (f.length() !in 29L..524288L) return@withContext null
            val bytes = f.readBytes()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
            cipher.updateAAD(f.name.toByteArray())
            DataInputStream(cipher.doFinal(bytes, 12, bytes.size - 12).inputStream()).use { input ->
                val time = input.readLong()
                if (System.currentTimeMillis() - time !in 0L until 1_800_000L) {
                    f.delete()
                    return@withContext null
                }
                val next = input.readInt()
                val total = input.readInt()
                val entries = List(input.readInt().also { require(it in 0..100) }) {
                    with(input) { Entry(readUTF(), readBoolean(), readLong(), readUTF(), readUTF(), readUTF(), readUTF()) }
                }
                Folder(Batch(entries, next, total), 1, time)
            }
        }.getOrNull()
    }

    // Called on IO. Prevent an older request from repopulating after a mutation.
    @Synchronized fun rememberFolder(path: String, folder: Folder, epoch: Long): Boolean {
        if (epoch != generation) return false
        memory.put(path, folder)
        return true
    }

    fun save(path: String, folder: Folder, epoch: Long) {
        if (epoch != generation || folder.pages != 1 || folder.batch.entries.size > 100) return
        runCatching {
            val f = File(root, prefix + digest(path))
            val bytes = ByteArrayOutputStream()
            DataOutputStream(bytes).use { out ->
                out.writeLong(folder.time)
                out.writeInt(folder.batch.next)
                out.writeInt(folder.batch.total)
                out.writeInt(folder.batch.entries.size)
                for (e in folder.batch.entries) with(out) {
                    writeUTF(e.path); writeBoolean(e.dir); writeLong(e.size)
                    writeUTF(e.sign); writeUTF(e.modified); writeUTF(e.thumb); writeUTF(e.provider)
                    if (bytes.size() > 524260) return
                }
            }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            cipher.updateAAD(f.name.toByteArray())
            require(cipher.iv.size == 12)
            val encoded = cipher.iv + cipher.doFinal(bytes.toByteArray())
            synchronized(this) {
                if (generation != epoch) return
                root.mkdirs()
                f.writeBytes(encoded)
                var used = 0L
                root.listFiles()?.sortedByDescending { it.lastModified() }?.forEach {
                    used += it.length()
                    if (used > 8L * 1024 * 1024 || System.currentTimeMillis() - it.lastModified() > 1_800_000) it.delete()
                }
            }
        }
    }

    // Only obsolete, site-scoped first-page files. LocalIndex owns all new pages.
    fun retireLegacyPages() {
        root.listFiles()?.filter { it.name.startsWith(prefix) }?.forEach { it.delete() }
    }

    @Synchronized fun invalidate(paths: Set<String>? = null) {
        generation++
        if (paths == null) memory.clear() else memory.remove(paths)
        root.listFiles()?.filter { it.name.startsWith(prefix) }?.forEach { it.delete() }
    }
}

internal fun directoryKey(): SecretKey = keystoreKey("io.openlistdrive.directory.v1")

@Synchronized internal fun keystoreKey(alias: String): SecretKey {
    val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    return ks.getKey(alias, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        generateKey()
    }
}
