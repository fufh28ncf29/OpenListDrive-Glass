package io.openlistdrive.mobile

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.util.LruCache
import java.io.*
import java.security.MessageDigest
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.*

private fun hash(text: String): String = Base64.getUrlEncoder().withoutPadding()
    .encodeToString(MessageDigest.getInstance("SHA-256").digest(text.toByteArray()))

internal data class ScanJob(val id: String, val path: String, val page: Int, val epoch: Long, val received: Int = 0)
internal data class DayGroup(val date: String, val start: Int, val count: Int)
internal data class Timeline(val slots: LongArray, val days: List<DayGroup>, val pages: Int, val failed: Int, val more: Boolean, val waiting: Int = 0)
internal fun Entry.inAlbum() = !dir && (photo || video)
internal fun Entry.scanFolder() = dir && !name.startsWith(".") && !name.equals("@eaDir", true) && !name.equals("#recycle", true)
internal fun slot(block: Long, offset: Int): Long {
    require(offset in 0..65535)
    return (block shl 16) or offset.toLong()
}

// Store one encrypted listing per page. Album rows reference positions inside
// those pages, avoiding thousands of keystore calls and duplicate signed URLs.
internal class LocalIndex private constructor(context: Context, private val scope: String, keyProvider: () -> javax.crypto.SecretKey) :
    SQLiteOpenHelper(context, "index-$scope.db", null, 2) {
    companion object {
        fun open(context: Context, identity: String, keyProvider: () -> javax.crypto.SecretKey = ::directoryKey) =
            LocalIndex(context.applicationContext, hash(identity), keyProvider)
    }

    private val key by lazy(keyProvider)
    private val blocks = LruCache<Long, Batch>(10)
    private fun id(path: String) = hash("$scope:$path")
    @Volatile var generation = 0L
        private set

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE listing(b INTEGER PRIMARY KEY AUTOINCREMENT, folder TEXT, page INTEGER, saved INTEGER, payload BLOB)")
        db.execSQL("CREATE INDEX byFolder ON listing(folder,page,b DESC)")
        db.execSQL("CREATE TABLE album(k TEXT PRIMARY KEY, stamp TEXT, kind INTEGER, pos INTEGER, epoch INTEGER)")
        db.execSQL("CREATE INDEX byDay ON album(stamp DESC,pos)")
        db.execSQL("CREATE INDEX byPosition ON album(pos)")
        db.execSQL("CREATE TABLE jobs(k TEXT PRIMARY KEY, path BLOB, page INTEGER, received INTEGER DEFAULT 0)")
        db.execSQL("CREATE INDEX pending ON jobs(page) WHERE page>0")
        db.execSQL("CREATE TABLE scan(root TEXT, epoch INTEGER, pages INTEGER, finished INTEGER)")
    }
    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            db.execSQL("ALTER TABLE jobs ADD COLUMN received INTEGER DEFAULT 0")
            // Recheck possibly incomplete v1 scans, retaining visible photos until success.
            db.execSQL("UPDATE scan SET finished=1")
        }
    }
    override fun onOpen(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE IF NOT EXISTS visited(k TEXT, signature TEXT, PRIMARY KEY(k,signature))")
        db.setMaximumSize(256L * 1024 * 1024)
    }

    private fun seal(aad: String, plain: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, key)
        c.updateAAD(aad.toByteArray())
        require(c.iv.size == 12)
        return c.iv + c.doFinal(plain)
    }

    private fun unseal(aad: String, data: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
        c.updateAAD(aad.toByteArray())
        return c.doFinal(data, 12, data.size - 12)
    }

    private fun encode(folder: String, page: Int, batch: Batch): ByteArray {
        val bytes = ByteArrayOutputStream()
        DataOutputStream(bytes).use { out ->
            out.writeInt(batch.next); out.writeInt(batch.total); out.writeInt(batch.entries.size)
            for (e in batch.entries) with(out) {
                writeUTF(e.path); writeBoolean(e.dir); writeLong(e.size)
                writeUTF(e.sign); writeUTF(e.modified); writeUTF(e.thumb); writeUTF(e.provider)
            }
        }
        require(bytes.size() < 1_700_000)
        return seal("$folder/$page", bytes.toByteArray())
    }

    private fun decode(folder: String, page: Int, bytes: ByteArray): Batch =
        DataInputStream(unseal("$folder/$page", bytes).inputStream()).use { input ->
            val next = input.readInt()
            val total = input.readInt()
            val entries = List(input.readInt().also { require(it in 0..65535) }) {
                with(input) { Entry(readUTF(), readBoolean(), readLong(), readUTF(), readUTF(), readUTF(), readUTF()) }
            }
            Batch(entries, next, total)
        }

    private inline fun <T> transaction(action: (SQLiteDatabase) -> T): T {
        val db = writableDatabase
        db.beginTransaction()
        try { return action(db).also { db.setTransactionSuccessful() } }
        finally { db.endTransaction() }
    }

    private fun insertPage(db: SQLiteDatabase, folder: String, page: Int, payload: ByteArray): Long {
        val now = System.currentTimeMillis()
        val block = db.compileStatement("INSERT INTO listing(folder,page,saved,payload) VALUES(?,?,?,?)").use {
            it.bindString(1, folder); it.bindLong(2, page.toLong()); it.bindLong(3, now); it.bindBlob(4, payload)
            it.executeInsert()
        }
        // A superseded page stays available for the last complete album until
        // all its rows have been replaced. Stale directory pages are retired.
        db.execSQL("UPDATE listing SET saved=0 WHERE folder=? AND (page=? OR ?=1 AND page>1) AND b<>? AND saved>0",
            arrayOf<Any>(folder, page, page, block))
        return block
    }

    private fun prune(db: SQLiteDatabase) {
        db.execSQL("DELETE FROM listing WHERE saved<? AND NOT EXISTS (SELECT 1 FROM album WHERE pos BETWEEN (listing.b << 16) AND ((listing.b << 16) + 65535))",
            arrayOf(System.currentTimeMillis() - 7L * 86400000))
    }

    fun record(path: String, page: Int, batch: Batch, version: Long) {
        val folder = id(path)
        val payload = encode(folder, page, batch)
        transaction { db ->
            if (version != generation) return@transaction
            if (insertPage(db, folder, page, payload) % 32L == 0L) prune(db)
        }
    }

    suspend fun cached(path: String, page: Int): Folder? = withContext(Dispatchers.IO) {
        runCatching {
            val folder = id(path)
            readableDatabase.rawQuery("SELECT saved,payload FROM listing WHERE folder=? AND page=? AND saved>0 ORDER BY b DESC LIMIT 1",
                arrayOf(folder, page.toString())).use { c ->
                if (!c.moveToFirst() || System.currentTimeMillis() - c.getLong(0) !in 0L..604800000L) null
                else Folder(decode(folder, page, c.getBlob(1)), 1, c.getLong(0))
            }
        }.getOrNull()
    }

    fun begin(root: String, refresh: Boolean, retry: Boolean) = transaction { db ->
        val rootId = id(root)
        var same = false
        var finished = 0L
        db.rawQuery("SELECT root,finished FROM scan", null).use { c ->
            if (c.moveToFirst()) { same = c.getString(0) == rootId; finished = c.getLong(1) }
        }
        val now = System.currentTimeMillis()
        if (refresh || !same || (finished > 0 && now - finished > 86400000L)) {
            if (!same) { db.delete("album", null, null); blocks.evictAll() }
            db.delete("jobs", null, null)
            db.delete("visited", null, null)
            db.delete("scan", null, null)
            db.execSQL("INSERT INTO scan VALUES(?,?,0,0)", arrayOf<Any>(rootId, now))
            enqueue(db, root)
            prune(db)
        } else if (retry) {
            db.execSQL("UPDATE jobs SET page=-page WHERE page<0")
        }
    }

    private fun enqueue(db: SQLiteDatabase, path: String) {
        val k = id(path)
        db.execSQL("INSERT OR IGNORE INTO jobs(k,path,page) VALUES(?,?,1)", arrayOf(k, seal(k, path.toByteArray())))
    }

    fun next(): ScanJob? = readableDatabase.rawQuery(
        "SELECT k,path,page,epoch,received FROM jobs CROSS JOIN scan WHERE page>0 ORDER BY jobs.rowid DESC LIMIT 1", null
    ).use { c ->
        if (!c.moveToFirst()) null else ScanJob(c.getString(0), String(unseal(c.getString(0), c.getBlob(1)), Charsets.UTF_8), c.getInt(2), c.getLong(3), c.getInt(4))
    }

    fun accept(job: ScanJob, batch: Batch?) = transaction { db ->
        val signature = if (batch == null || batch.entries.isEmpty()) null
            else hash(batch.entries.joinToString("\u0000") { it.path })
        val repeated = signature != null && db.rawQuery(
            "SELECT 1 FROM visited WHERE k=? AND signature=?", arrayOf(job.id, signature)).use { it.moveToFirst() }
        val ok = db.compileStatement("UPDATE jobs SET page=?,received=? WHERE k=? AND page=? AND EXISTS(SELECT 1 FROM scan WHERE epoch=?)").use {
            it.bindLong(1, if (repeated || batch == null) -job.page.toLong() else batch.next.toLong())
            it.bindLong(2, job.received.toLong() + if (repeated || batch == null) 0L else batch.entries.size.toLong())
            it.bindString(3, job.id)
            it.bindLong(4, job.page.toLong()); it.bindLong(5, job.epoch)
            it.executeUpdateDelete() == 1
        }
        if (!ok || batch == null || repeated) return@transaction
        if (signature != null) db.execSQL("INSERT INTO visited VALUES(?,?)", arrayOf(job.id, signature))
        val block = insertPage(db, job.id, job.page, encode(job.id, job.page, batch))
        db.compileStatement("INSERT OR REPLACE INTO album(k,stamp,kind,pos,epoch) VALUES(?,?,?,?,?)").use { st ->
            batch.entries.forEachIndexed { i, e ->
                if (e.scanFolder()) enqueue(db, e.path)
                if (e.inAlbum()) {
                    st.bindString(1, id(e.path)); st.bindString(2, e.day)
                    st.bindLong(3, if (e.photo) 1L else 2L)
                    st.bindLong(4, slot(block, i)); st.bindLong(5, job.epoch); st.executeInsert()
                }
            }
        }
        db.execSQL("UPDATE scan SET pages=pages+1")
        if (block % 128L == 0L) prune(db)
    }

    fun finish() = transaction { db ->
        if (db.compileStatement("SELECT COUNT(*) FROM jobs WHERE page<>0").use { it.simpleQueryForLong() } == 0L) {
            db.execSQL("DELETE FROM album WHERE epoch<>(SELECT epoch FROM scan)")
            db.execSQL("UPDATE scan SET finished=? WHERE finished=0", arrayOf(System.currentTimeMillis()))
            db.delete("jobs", null, null)
            db.delete("visited", null, null)
            prune(db)
        }
    }

    fun timeline(filter: Int): Timeline {
        val db = readableDatabase
        val groups = ArrayList<DayGroup>()
        val where = when (filter) { 1 -> " WHERE kind=1"; 2 -> " WHERE kind=2"; else -> "" }
        val ids = db.rawQuery("SELECT pos,stamp FROM album$where ORDER BY stamp DESC,pos", null).use { c ->
            val slots = LongArray(c.count)
            var date = ""
            var start = 0
            while (c.moveToNext()) {
                val i = c.position
                slots[i] = c.getLong(0)
                val day = c.getString(1)
                if (day != date) {
                    if (i > 0) groups.add(DayGroup(date, start, i - start))
                    date = day; start = i
                }
            }
            if (slots.isNotEmpty()) groups.add(DayGroup(date, start, slots.size - start))
            slots
        }
        return progress(Timeline(ids, groups, 0, 0, false))
    }

    // Progress ticks need queue counters, not another full ordered album cursor.
    fun progress(previous: Timeline): Timeline = readableDatabase.rawQuery(
        "SELECT pages,(SELECT COUNT(*) FROM jobs WHERE page<0),(SELECT COUNT(*) FROM jobs WHERE page>0) FROM scan",
        null
    ).use {
        if (it.moveToFirst()) previous.copy(pages=it.getInt(0), failed=it.getInt(1),
            more=it.getInt(2) != 0, waiting=it.getInt(2))
        else previous
    }

    private val reads = kotlinx.coroutines.sync.Semaphore(2)
    suspend fun media(position: Long): Entry? = withContext(Dispatchers.IO) {
        val block = position ushr 16
        val offset = (position and 65535L).toInt()
        blocks.get(block)?.let { return@withContext it.entries.getOrNull(offset) }
        reads.acquire()
        try {
            val batch = blocks.get(block) ?: readableDatabase.rawQuery("SELECT folder,page,payload FROM listing WHERE b=?", arrayOf(block.toString())).use {
                if (!it.moveToFirst()) return@withContext null
                decode(it.getString(0), it.getInt(1), it.getBlob(2)).also { b -> blocks.put(block, b) }
            }
            batch.entries.getOrNull(offset)
        } finally { reads.release() }
    }

    // Look up the companion by its existing site-scoped ID, even across listing
    // pages. This also works with albums indexed before Live Photo support.
    suspend fun motionFor(photo: Entry): Entry? = withContext(Dispatchers.IO) {
        val base = photo.path.substringBeforeLast('.')
        val keys = arrayOf("MOV", "mov", "Mov").map { id(base + "." + it) }.toTypedArray()
        val pos = readableDatabase.rawQuery("SELECT pos FROM album WHERE k IN (?,?,?) AND kind=2 LIMIT 1", keys)
            .use { if (it.moveToFirst()) it.getLong(0) else null } ?: return@withContext null
        media(pos)?.takeIf { it.liveMotion && it.motionKey == photo.motionKey }
    }

    fun invalidate(paths: Set<String>? = null) {
        generation++
        transaction { db ->
            if (paths == null) db.execSQL("UPDATE listing SET saved=0 WHERE saved>0")
            else for (path in paths) db.execSQL("UPDATE listing SET saved=0 WHERE folder=? AND saved>0", arrayOf(id(path)))
            db.execSQL("UPDATE scan SET finished=1")
        }
    }

    fun clear() {
        generation++
        transaction { db ->
            for (table in listOf("scan", "jobs", "album", "listing", "visited")) db.delete(table, null, null)
        }
        blocks.evictAll()
        writableDatabase.execSQL("VACUUM")
    }
}
