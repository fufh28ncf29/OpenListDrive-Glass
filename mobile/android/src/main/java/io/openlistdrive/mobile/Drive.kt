package io.openlistdrive.mobile

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.net.Uri
import android.provider.OpenableColumns
import android.util.LruCache
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import androidx.exifinterface.media.ExifInterface
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import okio.source
import openlistlib.*
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileOutputStream
import java.net.URLEncoder
import java.security.MessageDigest
import java.text.Normalizer
import java.text.SimpleDateFormat
import java.util.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

// MARK: - Formatting Helper

fun formatBytes(bytes: Long): String {
    val b = maxOf(0L, bytes)
    return when {
        b < 1024 -> "$b B"
        b < 1024 * 1024 -> String.format(Locale.US, "%.1f KB", b / 1024.0)
        b < 1024L * 1024 * 1024 -> String.format(Locale.US, "%.1f MB", b / (1024.0 * 1024.0))
        else -> String.format(Locale.US, "%.2f GB", b / (1024.0 * 1024.0 * 1024.0))
    }
}

// MARK: - Auto-Redacting Rolling Diagnostic Logger & Crash Reporter

object Diagnostics {
    private const val MAX_LINES = 2500
    private val ring = ArrayDeque<String>()
    private var logFile: File? = null
    private var prevLogFile: File? = null
    private var crashFile: File? = null
    @Volatile var verboseEnabled: Boolean = true
        private set
    var previousCrashSummary: String? = null
        private set

    fun init(context: Context) {
        verboseEnabled = context.getSharedPreferences("diag_prefs", Context.MODE_PRIVATE)
            .getBoolean("verbose_logging", true)
        val dir = File(context.noBackupFilesDir, "Logs").apply { mkdirs() }
        logFile = File(dir, "openlistdrive-android.log")
        prevLogFile = File(dir, "openlistdrive-android.prev.log")
        crashFile = File(dir, "last-crash.txt")
        if (crashFile?.exists() == true) {
            previousCrashSummary = runCatching { crashFile?.readText() }.getOrNull()?.take(400)
        }
        val prevHandler = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, ex ->
            runCatching {
                val report = buildString {
                    appendLine("=== OpenList Drive Android 崩溃分析 ===")
                    appendLine("时间: ${timestamp()}")
                    appendLine("线程: ${thread.name}")
                    appendLine("异常: ${ex::class.java.name}: ${ex.message}")
                    appendLine(ex.stackTraceToString().take(4000))
                }
                crashFile?.writeText(redact(report))
            }
            prevHandler?.uncaughtException(thread, ex)
        }
        info("Lifecycle", "App started | Build=${BuildConfig.VERSION_NAME}(b${BuildConfig.VERSION_CODE}) | Android ${android.os.Build.VERSION.RELEASE} | ${android.os.Build.MODEL} | Verbose=$verboseEnabled")
    }

    fun setVerbose(context: Context, enabled: Boolean) {
        verboseEnabled = enabled
        context.getSharedPreferences("diag_prefs", Context.MODE_PRIVATE)
            .edit().putBoolean("verbose_logging", enabled).apply()
        info("Diagnostics", "Verbose debug logging ${if (enabled) "ENABLED" else "DISABLED"}")
    }

    fun debug(tag: String, msg: String) {
        if (verboseEnabled) append("DEBUG", tag, msg)
    }
    fun info(tag: String, msg: String) = append("INFO", tag, msg)
    fun warn(tag: String, msg: String) = append("WARN", tag, msg)
    fun error(tag: String, msg: String) = append("ERROR", tag, msg)

    @Synchronized
    private fun append(level: String, tag: String, msg: String) {
        val compact = if (tag == "OpenListCore" && msg.length > 260 && msg.contains('\n')) {
            msg.substringBefore('\n') + " [stack truncated]"
        } else msg
        val safeMsg = redact(compact)
        val tid = Thread.currentThread().id
        val line = "${timestamp()} [$level] [T$tid] [$tag] $safeMsg"
        ring.addLast(line)
        while (ring.size > MAX_LINES) ring.removeFirst()
        runCatching {
            val logTag = "OpenListDrive.$tag".take(23)
            when (level) {
                "ERROR" -> android.util.Log.e(logTag, safeMsg)
                "WARN" -> android.util.Log.w(logTag, safeMsg)
                "DEBUG" -> android.util.Log.d(logTag, safeMsg)
                else -> android.util.Log.i(logTag, safeMsg)
            }
        }
        runCatching {
            val f = logFile ?: return
            if (f.exists() && f.length() > 4 * 1024 * 1024) {
                prevLogFile?.let { prev ->
                    prev.delete()
                    f.renameTo(prev)
                } ?: f.writeText("")
            }
            f.appendText(line + "\n")
        }
    }

    @Synchronized
    fun recentLines(limit: Int = 300): List<String> = ring.toList().takeLast(limit).reversed()

    fun clearCrash() {
        crashFile?.delete()
        previousCrashSummary = null
    }

    fun exportReportFile(context: Context, extraContext: String = ""): File {
        val outDir = File(context.cacheDir, "diagnostics").apply { mkdirs() }
        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())
        val out = File(outDir, "OpenListDrive-Android-Diagnostics-$stamp.txt")
        val engineLogs = runCatching { AndroidGlassEngineClient.fetchEngineLogs(300) }.getOrDefault(emptyList())
        val content = buildString {
            appendLine("========================================================")
            appendLine("OpenList Drive Android 详细诊断日志包（敏感凭据已自动脱敏）")
            appendLine("========================================================")
            appendLine("导出时间: ${timestamp()}")
            appendLine("Build=${BuildConfig.VERSION_NAME} (b${BuildConfig.VERSION_CODE}) | Verbose=$verboseEnabled")
            appendLine("设备: ${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL} | Android ${android.os.Build.VERSION.RELEASE}")
            appendLine("Go 引擎连接: ${if (AndroidGlassEngineClient.isConnected) "127.0.0.1:${AndroidGlassEngineClient.port}" else "未启动"}")
            if (extraContext.isNotBlank()) {
                appendLine("\n--- 当前状态 ---")
                appendLine(extraContext)
            }
            if (crashFile?.exists() == true) {
                appendLine("\n=== 上次崩溃记录 ===")
                appendLine(crashFile?.readText().orEmpty())
            }
            if (engineLogs.isNotEmpty()) {
                appendLine("\n=== 统一 Go 后端最近日志 (${engineLogs.size} 条) ===")
                engineLogs.forEach { appendLine(it) }
            }
            appendLine("\n=== 最近运行、缩略图与 OpenList 核心日志 (${ring.size} 条) ===")
            synchronized(this@Diagnostics) {
                ring.forEach { appendLine(it) }
            }
        }
        out.writeText(redact(content))
        return out
    }

    private fun redact(text: String): String = text
        .replace(Regex("""(?i)(authorization\s*[:=]\s*)(?:bearer\s+)?[A-Za-z0-9._\-]+"""), "$1[REDACTED]")
        .replace(Regex("""(?i)(token["']?\s*[:=]\s*["']?)[A-Za-z0-9._\-]{8,}"""), "$1[REDACTED]")
        .replace(Regex("""(?i)(password["']?\s*[:=]\s*["']?)[^"'\s,&}]+"""), "$1[REDACTED]")
        .replace(Regex("""(?i)(sign=)[^&\s"']+"""), "$1[REDACTED]")

    private fun timestamp(): String = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(Date())
}

// MARK: - Site Configuration (Local On-Demand + Multi-Remote OpenList)

data class SiteConfig(
    val id: String,
    val name: String,
    val isLocal: Boolean,
    val baseURL: String,
    val username: String = "admin",
    val password: String = "",
    val token: String = ""
) {
    companion object {
        val localDefault = SiteConfig("local-openlist", "本机 OpenList", true, "http://127.0.0.1:5244")
    }
}

object SiteStore {
    private const val PREFS = "openlist_sites"
    private const val KEY_SITES = "sites_json"
    private const val KEY_ACTIVE = "active_site_id"

    private const val SEALED_SITES = "sites_encrypted_v1"
    private const val SITE_KEY = "io.openlistdrive.sites.v1"

    private fun decrypt(value: String): String {
        val data = java.util.Base64.getDecoder().decode(value)
        require(data.size >= 28)
        val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(javax.crypto.Cipher.DECRYPT_MODE, keystoreKey(SITE_KEY),
            javax.crypto.spec.GCMParameterSpec(128, data, 0, 12))
        cipher.updateAAD(SEALED_SITES.toByteArray())
        return cipher.doFinal(data, 12, data.size - 12).decodeToString()
    }

    fun loadSites(context: Context): List<SiteConfig> {
        val prefs = context.getSharedPreferences(PREFS, 0)
        val encryptedSites = prefs.getString(SEALED_SITES, null)
        return runCatching {
            val raw = if (encryptedSites != null) decrypt(encryptedSites) else prefs.getString(KEY_SITES, null)
                ?: return listOf(SiteConfig.localDefault)
            val arr = JSONArray(raw)
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    add(SiteConfig(
                        id = o.getString("id"),
                        name = o.getString("name"),
                        isLocal = o.optBoolean("isLocal", false),
                        baseURL = o.optString("baseURL", ""),
                        username = o.optString("username", "admin"),
                        password = o.optString("password", ""),
                        token = o.optString("token", "")
                    ))
                }
            }.ifEmpty { listOf(SiteConfig.localDefault) }.also {
                if (encryptedSites == null && arr.length() > 0) saveSites(context, it)
            }
        }.onFailure { Diagnostics.warn("Sites", "Protected site configuration unavailable") }
            .getOrDefault(listOf(SiteConfig.localDefault))
    }

    fun saveSites(context: Context, sites: List<SiteConfig>) {
        val arr = JSONArray()
        sites.forEach { s ->
            arr.put(JSONObject().apply {
                put("id", s.id); put("name", s.name); put("isLocal", s.isLocal)
                put("baseURL", s.baseURL); put("username", s.username)
                put("password", s.password); put("token", s.token)
            })
        }
        runCatching {
            val prefs = context.getSharedPreferences(PREFS, 0)
            // Do not overwrite an existing site collection if its key is inaccessible.
            prefs.getString(SEALED_SITES, null)?.let { decrypt(it) }
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, keystoreKey(SITE_KEY))
            cipher.updateAAD(SEALED_SITES.toByteArray())
            check(cipher.iv.size == 12)
            val encoded = java.util.Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(arr.toString().toByteArray()))
            check(decrypt(encoded) == arr.toString())
            prefs.edit().putString(SEALED_SITES, encoded).remove(KEY_SITES).apply()
        }.onFailure { Diagnostics.warn("Sites", "Unable to save protected site configuration") }
    }

    fun activeId(context: Context): String =
        context.getSharedPreferences(PREFS, 0).getString(KEY_ACTIVE, SiteConfig.localDefault.id) ?: SiteConfig.localDefault.id

    fun setActiveId(context: Context, id: String) {
        context.getSharedPreferences(PREFS, 0).edit().putString(KEY_ACTIVE, id).apply()
    }
}

// MARK: - Embedded Local OpenList Core Controller

internal fun isNameResolutionFailure(message: String): Boolean =
    listOf("no such host", "unable to resolve host", "temporary failure in name resolution")
        .any { message.contains(it, ignoreCase = true) }

object Core : Event, LogCallback {
    private var ready = false
    override fun onStartError(type: String, msg: String) = Diagnostics.error("OpenListCore", "StartError($type): $msg")
    override fun onProcessExit(code: Long) = Diagnostics.warn("OpenListCore", "ProcessExit(code=$code)")
    override fun onShutdown(type: String) = Diagnostics.info("OpenListCore", "Shutdown($type)")
    override fun onLog(level: Short, time: Long, log: String) {
        if (log.isBlank()) return
        if (isNameResolutionFailure(log)) {
            val provider = if (log.contains("api.cloud.189.cn")) "天翼云" else "上游网盘"
            Diagnostics.warn("DNS", "$provider 域名解析失败，检查网络或 DNS 后重试")
            return
        }
        when {
            level <= 2 -> Diagnostics.error("OpenListCore", log)
            level == 3.toShort() -> Diagnostics.warn("OpenListCore", log)
            else -> Diagnostics.info("OpenListCore", log)
        }
    }

    @Synchronized
    fun needsInitialPassword(): Boolean =
        JSONObject(Openlistlib.runtimeStatus()).getBoolean("admin_password_generated")

    @Synchronized
    fun setInitialPassword(password: String) {
        check(needsInitialPassword())
        Openlistlib.setAdminPassword(password)
        check(!needsInitialPassword())
    }

    @Synchronized
    fun connectLocal(context: Context): Drive {
        if (!ready) {
            val data = File(context.noBackupFilesDir, "OpenList").apply { mkdirs() }
            Openlistlib.setConfigData(data.absolutePath)
            Openlistlib.setConfigLogStd(false)
            Openlistlib.init(this, this)
            ready = true
        }
        if (!Openlistlib.isRunning("")) {
            Openlistlib.startWithOptions("""{"mode":"local"}""")
        }
        var boundPort = -1
        for (attempt in 0 until 40) {
            val status = runCatching { JSONObject(Openlistlib.runtimeStatus()) }.getOrNull()
            val port = status?.optInt("http_port", -1) ?: -1
            val httpReady = status?.optJSONObject("endpoints")?.optBoolean("http") == true
            if (status?.optString("address") == "127.0.0.1" && httpReady && port in 1..65535) {
                boundPort = port
                break
            }
            Thread.sleep(100)
        }
        check(boundPort in 1..65535) { "本机 OpenList 启动超时，请重试或切换远程站点。" }
        val token = Openlistlib.adminToken().also { check(it.isNotBlank()) { "本机管理会话创建失败" } }
        if (!AndroidGlassEngineClient.isConnected) {
            runCatching {
                val data = File(context.noBackupFilesDir, "OpenList").apply { mkdirs() }
                val engTok = java.util.UUID.randomUUID().toString().replace("-", "")
                val devId = "android-" + android.os.Build.MODEL.replace(" ", "-").lowercase()
                val engPort = Openlistlib.startGlassEngine(data.absolutePath, engTok, devId).toIntOrNull() ?: 0
                if (engPort > 0) {
                    AndroidGlassEngineClient.port = engPort
                    AndroidGlassEngineClient.token = engTok
                }
            }
        }
        return Drive(context.applicationContext, "http://127.0.0.1:$boundPort", token, SiteConfig.localDefault.id, SiteConfig.localDefault.name, true)
    }

    suspend fun connectSite(context: Context, site: SiteConfig): Pair<Drive, String?> = withContext(Dispatchers.IO) {
        if (site.isLocal) return@withContext connectLocal(context) to null
        val cleanBase = site.baseURL.trim().trimEnd('/')
        check(cleanBase.startsWith("http://") || cleanBase.startsWith("https://")) { "远程地址需以 http:// 或 https:// 开头" }
        var tok = site.token
        if (tok.isEmpty() && site.username.isNotBlank() && site.password.isNotEmpty()) {
            tok = loginRemote(cleanBase, site.username, site.password)
        }
        val d = Drive(context.applicationContext, cleanBase, tok, site.id, site.name, false)
        try {
            d.validateRoot()
            d to (if (tok != site.token) tok else null)
        } catch (e: Exception) {
            if (site.username.isNotBlank() && site.password.isNotEmpty()) {
                val fresh = loginRemote(cleanBase, site.username, site.password)
                val retry = Drive(context.applicationContext, cleanBase, fresh, site.id, site.name, false)
                retry.validateRoot()
                retry to fresh
            } else throw e
        }
    }

    private fun loginRemote(base: String, user: String, pass: String): String {
        val client = OkHttpClient.Builder().callTimeout(20, TimeUnit.SECONDS).build()
        val body = JSONObject().put("username", user).put("password", pass).toString()
        val req = Request.Builder().url("$base/api/auth/login")
            .post(body.toRequestBody("application/json".toMediaType())).build()
        client.newCall(req).execute().use { res ->
            val json = JSONObject(checkNotNull(res.body).string())
            check(json.optInt("code") == 200) { json.optString("message", "远程登录失败") }
            return json.getJSONObject("data").getString("token")
        }
    }

    @Synchronized fun flush() { if (ready) runCatching { Openlistlib.forceDBSync() } }
}

// MARK: - Models, Sorting & Sidecar Pairing (100% NFC Parity with macOS & iOS)

enum class SortOption(val label: String) {
    NAME("名称"), MODIFIED("修改时间"), SIZE("大小"), KIND("类型")
}

data class ExifMeta(
    val takenAt: String = "",
    val width: Int = 0,
    val height: Int = 0,
    val camera: String = "",
    val lens: String = "",
    val exposure: String = "",
    val gpsLat: Double? = null,
    val gpsLon: Double? = null
)

data class Entry(
    val path: String,
    val dir: Boolean,
    val size: Long,
    val sign: String,
    val modified: String,
    val thumb: String,
    val provider: String = ""
) {
    val name = path.substringAfterLast('/')
    val suffix = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
    val stem = Normalizer.normalize(path.substringBeforeLast('.'), Normalizer.Form.NFC).lowercase(Locale.ROOT)
    val nameStem = Normalizer.normalize(name.substringBeforeLast('.'), Normalizer.Form.NFC).lowercase(Locale.ROOT)
    val video = suffix in setOf("mp4", "mov", "m4v", "webm", "mkv", "3gp", "avi", "ts", "mts", "m2ts", "flv", "wmv", "asf", "mpg", "mpeg", "vob", "m2v", "mxf", "f4v", "rmvb", "rm", "ogv", "divx", "3g2", "mpe")
    val photo = suffix in setOf("jpg", "jpeg", "heif", "heic", "png", "webp", "gif", "avif", "dng", "bmp", "tif", "tiff")
    val liveMotion = !dir && suffix == "mov" && size in 1L..(64L * 1024 * 1024)
    val motionKey = path.substringBeforeLast('/', "") + "/" + nameStem
    val heif = suffix == "heic" || suffix == "heif"
    val audio = suffix in setOf("mp3", "m4a", "aac", "flac", "wav", "ogg", "opus")
    val document = suffix in setOf("pdf", "txt", "md", "json", "xml", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "html", "nfo", "log")
    val archive = suffix in setOf("zip", "rar", "7z", "tar", "gz", "bz2", "xz")
    val kindLabel = when {
        dir -> "文件夹"; video -> "视频"; photo -> "图片"; audio -> "音频"
        document -> "文档"; archive -> "压缩包"; else -> "其他"
    }
    val key = "$path\n$size\n$modified"
    val day = stamp.find(name)?.groupValues?.let { "${it[1]}-${it[2]}-${it[3]}" }
        ?: modified.take(10).ifEmpty { "未知日期" }

    companion object {
        val stamp = Regex("""(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12][0-9]|3[01])(?:[^0-9]|$)""")
    }
}

data class SidecarResult(
    val visible: List<Entry>,
    val posterByVideo: Map<String, Entry>,
    val hiddenCount: Int
)

object SidecarAnalyzer {
    private val posterSuffixes = listOf("-poster", "_poster", ".poster")
    private val coverSuffixes = listOf("-cover", "_cover", ".cover")
    private val thumbSuffixes = listOf("-thumb", "_thumb", ".thumb")
    private val extraHiddenSuffixes = listOf("-fanart", "_fanart", ".fanart", "-landscape", "_landscape", ".landscape")

    fun analyze(items: List<Entry>, hideSidecars: Boolean = true): SidecarResult {
        val files = items.filter { !it.dir }
        val videos = files.filter { it.video }
        if (videos.isEmpty()) return SidecarResult(items, emptyMap(), 0)

        val nfoByStem = mutableMapOf<String, MutableList<Entry>>()
        val imgByStem = mutableMapOf<String, MutableList<Entry>>()
        for (f in files) {
            if (f.suffix == "nfo") nfoByStem.getOrPut(f.nameStem) { mutableListOf() }.add(f)
            else if (f.photo) imgByStem.getOrPut(f.nameStem) { mutableListOf() }.add(f)
        }
        val singleVideo = videos.size == 1
        val posters = mutableMapOf<String, Entry>()
        val hidden = mutableSetOf<String>()

        for (v in videos) {
            val s = v.nameStem
            val nfos = (nfoByStem[s].orEmpty()) + if (singleVideo) (nfoByStem["movie"].orEmpty() + nfoByStem["tvshow"].orEmpty()) else emptyList()
            val hasNfo = nfos.isNotEmpty()
            val pStems = posterSuffixes.map { s + it }
            val cStems = coverSuffixes.map { s + it }
            val tStems = thumbSuffixes.map { s + it }
            val allExtra = pStems + cStems + tStems + extraHiddenSuffixes.map { s + it }

            val chosen = preferred(pStems.flatMap { imgByStem[it].orEmpty() })
                ?: (if (hasNfo) preferred(imgByStem[s].orEmpty()) else null)
                ?: preferred(cStems.flatMap { imgByStem[it].orEmpty() })
                ?: preferred(tStems.flatMap { imgByStem[it].orEmpty() })
                ?: (if (hasNfo && singleVideo) preferred(listOf("poster", "folder", "cover").flatMap { imgByStem[it].orEmpty() }) else null)
                ?: continue

            posters[v.path] = chosen
            hidden.add(chosen.path)
            nfos.forEach { hidden.add(it.path) }
            allExtra.forEach { st -> imgByStem[st].orEmpty().forEach { hidden.add(it.path) } }
            if (hasNfo) {
                imgByStem[s].orEmpty().forEach { hidden.add(it.path) }
                if (singleVideo) listOf("poster", "folder", "cover").forEach { st -> imgByStem[st].orEmpty().forEach { hidden.add(it.path) } }
            }
        }
        val vis = if (hideSidecars) items.filterNot { it.path in hidden } else items
        return SidecarResult(vis, posters, hidden.size)
    }

    private fun preferred(candidates: List<Entry>): Entry? {
        val order = listOf("jpg", "jpeg", "webp", "png", "avif", "heic")
        return candidates.minByOrNull { order.indexOf(it.suffix).let { idx -> if (idx < 0) order.size else idx } }
    }

    fun sort(items: List<Entry>, by: SortOption, descending: Boolean): List<Entry> {
        val cmp = Comparator<Entry> { a, b ->
            if (a.dir != b.dir) return@Comparator if (a.dir) -1 else 1
            val raw = when (by) {
                SortOption.NAME -> a.name.lowercase(Locale.ROOT).compareTo(b.name.lowercase(Locale.ROOT))
                SortOption.MODIFIED -> a.modified.compareTo(b.modified)
                SortOption.SIZE -> a.size.compareTo(b.size)
                SortOption.KIND -> (a.kindLabel + a.suffix + a.name).compareTo(b.kindLabel + b.suffix + b.name)
            }
            if (descending) -raw else raw
        }
        return items.sortedWith(cmp)
    }
}

data class Batch(val entries: List<Entry>, val next: Int, val total: Int)

// MARK: - OpenList HTTP Client (Streaming Upload/Download, Copy/Move/Delete, Disk LRU Cache)

class Drive(
    private val appContext: Context,
    val base: String,
    val token: String,
    val siteId: String,
    val siteName: String,
    val isLocal: Boolean
) {
    private val identity = if (isLocal) siteId else "$siteId|$base|$token"
    internal val directories = DirectoryCache(appContext.cacheDir, identity)
    internal val index = LocalIndex.open(appContext, identity)
    // Hashed paths cannot enumerate descendants. Keep broad invalidation for folder mutations.
    private fun filesOnly(src: String, names: List<String>, vararg affected: String): Set<String>? {
        val entries = directories.memory[src]?.batch?.entries ?: return null
        val files = entries.filterNot { it.dir }.mapTo(HashSet()) { it.name }
        return if (names.all { it in files }) affected.toSet() else null
    }

    internal fun invalidateListings(clear: Boolean = false, paths: Set<String>? = null): Boolean {
        directories.invalidate(if (clear) null else paths)
        return runCatching { if (clear) index.clear() else index.invalidate(paths) }
            .onFailure { Diagnostics.warn("Index", "Cannot invalidate local index") }.isSuccess
    }
    internal suspend fun validateRoot() {
        // A warm authenticated site only needs a session check before presenting
        // its cached root. The browser revalidates the listing in the background.
        directories.retireLegacyPages()
        if (token.isNotBlank() && index.cached("/", 1) != null) {
            val request = Request.Builder().url("$base/api/me").header("Authorization", token).build()
            client.newCall(request).execute().use { response ->
                if (response.isSuccessful) {
                    val json = runCatching { JSONObject(response.body?.string().orEmpty()) }.getOrNull()
                    if (json?.optInt("code") == 200 && json.optJSONObject("data") != null) return
                }
            }
        }
        val root = Folder(list("/", 1, false), 1)
        directories.memory.put("/", root)
    }

    private val client = OkHttpClient.Builder()
        .followRedirects(!isLocal)
        .callTimeout(90, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .build()

    private val uploadClient = OkHttpClient.Builder()
        .callTimeout(0, TimeUnit.SECONDS)
        .writeTimeout(0, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .build()

    // Keep auth on our own origin. Limit error bodies before Media3 materializes them.
    internal val videoClient by lazy {
        OkHttpClient.Builder().readTimeout(45, TimeUnit.SECONDS).addNetworkInterceptor { chain ->
            val req = chain.request()
            val root = base.toHttpUrl()
            val u = req.url
            val same = u.scheme == root.scheme && u.host == root.host && u.port == root.port
            val request = req.newBuilder().removeHeader("Authorization").apply {
                if (same && token.isNotBlank()) header("Authorization", token)
            }.build()
            val res = chain.proceed(request)
            if (!res.isSuccessful && !res.isRedirect) {
                val body = res.peekBody(4096)
                res.close()
                res.newBuilder().body(body).build()
            } else res
        }.build()
    }

    // Keep auth on our own origin. Follow 302 redirects cleanly for cloud CDN thumbnails (Quark/Aliyun/115/Baidu/NAS)!
    internal val thumbClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(true)
            .followSslRedirects(true)
            .connectTimeout(12, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .addNetworkInterceptor { chain ->
                val req = chain.request()
                val root = base.toHttpUrl()
                val u = req.url
                val same = u.scheme == root.scheme && u.host == root.host && u.port == root.port
                val next = req.newBuilder().removeHeader("Authorization").apply {
                    if (same && token.isNotBlank()) header("Authorization", token)
                    if (req.header("User-Agent") == null) header("User-Agent", "OpenListDrive-Glass/1.0")
                }.build()
                chain.proceed(next)
            }
            .build()
    }

    // Foreground reads never queue behind the thumbnail or EXIF backlog.
    private val permits = Semaphore(3)
    private val videoFramePermits = Semaphore(2)
    private val metadataReads = Semaphore(1)
    private val thumbLocks = Array(64) { Mutex() }
    private val headerLocks = Array(64) { Mutex() }
    private val headerLimit = 96 * 1024
    private val headers = object : LruCache<String, ByteArray>(2 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ByteArray) = maxOf(1024, value.size)
    }

    private fun headerKey(e: Entry) = e.key + "\n" + e.sign

    private suspend fun headerBytes(e: Entry): ByteArray? {
        val key = headerKey(e)
        headers.get(key)?.let { return it }
        return headerLocks[key.hashCode() and 63].withLock {
            headers.get(key) ?: fetchBytes(e, headerLimit, true)?.also {
                currentCoroutineContext().ensureActive()
                if (it.isNotEmpty() && (e.modified.isNotEmpty() || e.sign.isNotEmpty())) headers.put(key, it)
            }
        }
    }

    private suspend fun originalBytes(e: Entry, limit: Int): ByteArray? {
        val key = headerKey(e)
        headers.get(key)?.takeIf { it.size.toLong() == e.size }?.let { return it }
        return fetchBytes(e, limit, false)?.also {
            currentCoroutineContext().ensureActive()
            if (it.isNotEmpty() && (e.modified.isNotEmpty() || e.sign.isNotEmpty())) {
                headers.put(key, if (it.size <= headerLimit) it else it.copyOf(headerLimit))
            }
        }
    }
    private val largeReads = Semaphore(1)
    private val failedUntil = ConcurrentHashMap<String, Long>()
    private val memCache = object : LruCache<String, Bitmap>(10 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
    }

    private val thumbsDir = File(appContext.cacheDir, "thumbnails").apply { mkdirs() }
    val downloadsDir = File(appContext.cacheDir, "downloads").apply { mkdirs() }

    fun clearMemCache(keepHeaders: Boolean = false) {
        memCache.evictAll()
        if (!keepHeaders) headers.evictAll()
        failedUntil.clear()
    }

    fun clearDiskThumbCache() {
        ThumbnailBudget.clear(thumbsDir)
        clearMemCache()
    }

    fun clearDownloadsCache() {
        downloadsDir.listFiles()?.forEach { it.delete() }
    }

    fun thumbCacheBytes(): Long = dirSize(thumbsDir)
    fun downloadsCacheBytes(): Long = dirSize(downloadsDir)
    fun coreDataBytes(): Long = dirSize(File(appContext.noBackupFilesDir, "OpenList"))

    private fun dirSize(dir: File): Long =
        dir.walkTopDown().filter { it.isFile }.sumOf { it.length() }

    private fun diskFile(key: String): File {
        val digest = MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
        val hex = digest.take(12).joinToString("") { "%02x".format(it) }
        return File(thumbsDir, "$hex.jpg")
    }

    fun thumbnail(e: Entry): HttpUrl? {
        if (e.thumb.isBlank()) return null
        val target = base.toHttpUrl().resolve(e.thumb) ?: return null
        return target.takeIf { it.scheme == "http" || it.scheme == "https" }
    }

    fun link(e: Entry): HttpUrl = base.toHttpUrl().newBuilder()
        .addPathSegment("p")
        .addPathSegments(e.path.removePrefix("/"))
        .addQueryParameter("force", "1")
        .addQueryParameter("d", "1")
        .addQueryParameter("sign", e.sign)
        .build()

    private fun postJson(endpoint: String, payload: JSONObject): JSONObject {
        val reqBuilder = Request.Builder().url("$base$endpoint")
            .post(payload.toString().toRequestBody("application/json".toMediaType()))
        if (token.isNotBlank()) reqBuilder.header("Authorization", token)
        client.newCall(reqBuilder.build()).execute().use { res ->
            val json = JSONObject(checkNotNull(res.body).string())
            if (json.optInt("code") != 200) {
                val message = json.optString("message", "请求失败")
                if (isNameResolutionFailure(message))
                    throw java.net.UnknownHostException("网盘域名解析失败，请检查网络或 DNS 后重试")
                error(message)
            }
            return json
        }
    }

    suspend fun list(path: String, page: Int, refresh: Boolean, indexing: Boolean = false, received: Int = 0): Batch = withContext(Dispatchers.IO) {
        val version = index.generation
        val json = postJson("/api/fs/list", JSONObject()
            .put("path", path).put("page", page).put("per_page", 100)
            .put("password", "").put("refresh", refresh))
        val data = json.getJSONObject("data")
        val provider = data.optString("provider", "")
        val list = data.optJSONArray("content")
        val entries = buildList {
            for (i in 0 until (list?.length() ?: 0)) {
                val item = list!!.getJSONObject(i)
                val name = item.getString("name")
                if (name.isEmpty() || name in listOf(".", "..") || '/' in name) continue
                add(Entry(
                    path = path.trimEnd('/') + "/" + name,
                    dir = item.getBoolean("is_dir"),
                    size = item.optLong("size"),
                    sign = item.optString("sign"),
                    modified = item.optString("modified"),
                    thumb = item.optString("thumb"),
                    provider = provider
                ))
            }
        }
        val reported = data.optInt("total", -1)
        val count = list?.length() ?: 0
        val total = if (reported > 0) reported else received + count
        val next = if (indexing) nextAlbumPage(page, received, count, reported)
            else if (count == 0 || (reported > 0 && received + count >= reported) || (reported <= 0 && count < 100)) 0 else page + 1
        val batch = Batch(if (indexing) entries else entries.distinctBy { it.path }, next, total)
        ensureActive()
        if (!indexing) runCatching { index.record(path, page, batch, version) }
            .onFailure { Diagnostics.warn("Index", "Page cache unavailable") }
        batch
    }

    suspend fun search(parent: String, keywords: String): List<Entry> = withContext(Dispatchers.IO) {
        val json = postJson("/api/fs/search", JSONObject()
            .put("parent", parent).put("keywords", keywords)
            .put("scope", 0).put("page", 1).put("per_page", 100).put("password", ""))
        val list = json.optJSONObject("data")?.optJSONArray("content") ?: return@withContext emptyList()
        buildList {
            for (i in 0 until list.length()) {
                val item = list.getJSONObject(i)
                val p = item.optString("parent", "/").ifEmpty { "/" }.trimEnd('/')
                val n = item.getString("name")
                add(Entry("$p/$n", item.getBoolean("is_dir"), item.optLong("size"), "", "", ""))
            }
        }
    }

    suspend fun copy(srcDir: String, dstDir: String, names: List<String>) = withContext(Dispatchers.IO) {
        postJson("/api/fs/copy", JSONObject().put("src_dir", srcDir).put("dst_dir", dstDir).put("names", JSONArray(names)))
        invalidateListings(paths = filesOnly(srcDir, names, dstDir))
    }

    suspend fun move(srcDir: String, dstDir: String, names: List<String>) = withContext(Dispatchers.IO) {
        postJson("/api/fs/move", JSONObject().put("src_dir", srcDir).put("dst_dir", dstDir).put("names", JSONArray(names)))
        invalidateListings(paths = filesOnly(srcDir, names, srcDir, dstDir))
    }

    suspend fun remove(dir: String, names: List<String>) = withContext(Dispatchers.IO) {
        postJson("/api/fs/remove", JSONObject().put("dir", dir).put("names", JSONArray(names)))
        invalidateListings(paths = filesOnly(dir, names, dir))
    }

    suspend fun makeDirectory(path: String) = withContext(Dispatchers.IO) {
        postJson("/api/fs/mkdir", JSONObject().put("path", path))
        invalidateListings(paths = setOf(path.trimEnd('/').substringBeforeLast('/').ifEmpty { "/" }, path))
    }

    /** Streams a remote file directly to cache storage (zero full-file RAM buffering!). */
    suspend fun downloadToFile(e: Entry, onProgress: (Float) -> Unit): File = withContext(Dispatchers.IO) {
        val req = Request.Builder().url(link(e)).apply {
            if (token.isNotBlank()) header("Authorization", token)
        }.build()
        client.newCall(req).execute().use { res ->
            check(res.isSuccessful) { "下载失败（HTTP ${res.code}）" }
            val body = checkNotNull(res.body)
            val safeName = e.name.replace('/', '_')
            val out = File(downloadsDir, safeName)
            val total = maxOf(e.size, body.contentLength())
            val temp = File.createTempFile(".download-", ".part", downloadsDir)
            try {
                var written = 0L
                body.byteStream().use { input ->
                    FileOutputStream(temp).use { fos ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val read = input.read(buf)
                            if (read <= 0) break
                            fos.write(buf, 0, read)
                            written += read
                            if (total > 0) onProgress(minOf(1f, written.toFloat() / total.toFloat()))
                        }
                    }
                }
                currentCoroutineContext().ensureActive()
                check(body.contentLength() < 0 || written == body.contentLength()) { "下载不完整" }
                check(temp.renameTo(out)) { "保存文件失败" }
            } finally {
                temp.delete()
            }
            onProgress(1f)
            out
        }
    }

    /** Streams a local ContentResolver Uri directly to OpenList via `PUT /api/fs/put`. */
    suspend fun uploadUri(context: Context, uri: Uri, toDir: String, onProgress: (Float) -> Unit): String = withContext(Dispatchers.IO) {
        val cr = context.contentResolver
        var fileName = "upload_${System.currentTimeMillis()}"
        var fileSize = -1L
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                c.getString(0)?.takeIf { it.isNotBlank() }?.let { fileName = it }
                if (!c.isNull(1)) fileSize = c.getLong(1)
            }
        }
        val cleanDir = if (toDir == "/") "" else toDir.trimEnd('/')
        val remotePath = "$cleanDir/$fileName"
        val encodedPath = URLEncoder.encode(remotePath, "UTF-8").replace("+", "%20")

        val body = object : RequestBody() {
            override fun contentType() = (cr.getType(uri) ?: "application/octet-stream").toMediaTypeOrNull()
            override fun contentLength() = if (fileSize >= 0) fileSize else -1L
            override fun writeTo(sink: BufferedSink) {
                val input = checkNotNull(cr.openInputStream(uri)) { "无法读取本地文件" }
                input.use { stream ->
                    val buf = ByteArray(64 * 1024)
                    var sent = 0L
                    while (true) {
                        val n = stream.read(buf)
                        if (n <= 0) break
                        sink.write(buf, 0, n)
                        sent += n
                        if (fileSize > 0) onProgress(minOf(0.99f, sent.toFloat() / fileSize.toFloat()))
                    }
                }
            }
        }

        val req = Request.Builder().url("$base/api/fs/put")
            .header("File-Path", encodedPath)
            .header("As-Task", "true")
            .apply { if (token.isNotBlank()) header("Authorization", token) }
            .put(body)
            .build()

        uploadClient.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            check(res.isSuccessful) { "上传失败（HTTP ${res.code}）：$raw" }
            val json = JSONObject(raw)
            check(json.optInt("code") == 200) { json.optString("message", "上传失败") }
        }
        invalidateListings(paths = setOf(toDir))
        onProgress(1f)
        fileName
    }

    /** Launches Android system Share Sheet so any downloaded file or diagnostic report opens in other apps. */
    fun shareFile(context: Context, file: File) {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val ext = file.extension.lowercase(Locale.ROOT)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, "分享 / 使用其他应用打开"))
    }

    private suspend fun fetchBytes(e: Entry, max: Int, partial: Boolean, url: HttpUrl = link(e), useThumbClient: Boolean = false): ByteArray? {
        val root = base.toHttpUrl()
        val sameOrigin = url.scheme == root.scheme && url.host == root.host && url.port == root.port
        val req = Request.Builder().url(url).apply {
            if (sameOrigin && token.isNotBlank()) header("Authorization", token)
            if (partial) header("Range", "bytes=0-${max - 1}")
        }.build()
        val httpClient = if (useThumbClient) thumbClient else client
        httpClient.newCall(req).execute().use { response ->
            val body = response.body ?: return null
            if (response.code !in listOf(200, 206)) {
                Diagnostics.debug("Thumb", "HTTP ${response.code} for ${e.name} urlHost=${url.host}")
                return null
            }
            if (body.contentLength() > max ||
                (response.code == 206 && response.header("Content-Range")?.startsWith("bytes 0-") != true)) {
                Diagnostics.debug("Thumb", "Oversize/range mismatch len=${body.contentLength()} max=$max for ${e.name}")
                return null
            }
            val size = body.contentLength()
            if (size in 1L..max.toLong()) {
                // Avoid holding a full segmented buffer and another copy of the same image.
                val bytes = ByteArray(size.toInt())
                var pos = 0
                while (pos < bytes.size) {
                    currentCoroutineContext().ensureActive()
                    val n = body.source().read(bytes, pos, minOf(32768,bytes.size-pos))
                    if (n < 0) return null
                    pos += n
                }
                return bytes
            }
            val buffer = okio.Buffer()
            while (buffer.size <= max) {
                currentCoroutineContext().ensureActive()
                if (body.source().read(buffer, minOf(32768L, max + 1L - buffer.size)) == -1L) return buffer.readByteArray()
            }
            return null
        }
    }

    /** Extracts a real video frame via Android MediaMetadataRetriever when neither sidecar poster nor OpenList thumb exists. */
    private suspend fun extractVideoFrame(e: Entry): Bitmap? = videoFramePermits.withPermit {
        val mmr = android.media.MediaMetadataRetriever()
        try {
            val streamUrl = link(e).toString()
            val headers = mutableMapOf<String, String>("User-Agent" to "OpenListDrive-Glass/1.0")
            if (token.isNotBlank()) headers["Authorization"] = token
            mmr.setDataSource(streamUrl, headers)
            val bmp = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O_MR1) {
                mmr.getScaledFrameAtTime(1_000_000L, android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 480, 480)
                    ?: mmr.getScaledFrameAtTime(0L, android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 480, 480)
            } else {
                mmr.getFrameAtTime(1_000_000L, android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    ?: mmr.getFrameAtTime(0L)
            }
            if (bmp != null) Diagnostics.debug("Thumb", "Extracted video frame ${bmp.width}x${bmp.height} for ${e.name}")
            bmp
        } catch (ex: Throwable) {
            Diagnostics.debug("Thumb", "Video frame extract failed for ${e.name}: ${ex.javaClass.simpleName}: ${ex.message}")
            null
        } finally {
            runCatching { mmr.release() }
        }
    }

    suspend fun fetchExif(e: Entry): ExifMeta? = withContext(Dispatchers.IO) {
        if (!e.photo) return@withContext null
        val data = metadataReads.withPermit { runCatching { headerBytes(e) }.getOrNull() } ?: return@withContext null
        runCatching {
            val ex = ExifInterface(ByteArrayInputStream(data))
            val latLon = ex.latLong
            val cam = listOfNotNull(ex.getAttribute(ExifInterface.TAG_MAKE), ex.getAttribute(ExifInterface.TAG_MODEL))
                .joinToString(" ").trim()
            val exp = buildList {
                ex.getAttribute(ExifInterface.TAG_FOCAL_LENGTH)?.let { add("${it.substringBefore('/')}mm") }
                ex.getAttribute(ExifInterface.TAG_F_NUMBER)?.let { add("f/$it") }
                ex.getAttribute(ExifInterface.TAG_EXPOSURE_TIME)?.let { add("${it}s") }
                ex.getAttribute(ExifInterface.TAG_PHOTOGRAPHIC_SENSITIVITY)?.let { add("ISO $it") }
            }.joinToString(" · ")
            ExifMeta(
                takenAt = ex.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL) ?: "",
                width = ex.getAttributeInt(ExifInterface.TAG_IMAGE_WIDTH, 0),
                height = ex.getAttributeInt(ExifInterface.TAG_IMAGE_LENGTH, 0),
                camera = cam,
                lens = ex.getAttribute(ExifInterface.TAG_LENS_MODEL) ?: "",
                exposure = exp,
                gpsLat = latLon?.getOrNull(0),
                gpsLon = latLon?.getOrNull(1)
            )
        }.getOrNull()
    }

    suspend fun bitmap(e: Entry, large: Boolean, fill: Boolean, budgetMB: Int = 256): Bitmap? = withContext(Dispatchers.IO) {
        val fullKey = "$siteId|${e.key}"
        if (!large) {
            memCache.get(fullKey)?.let { return@withContext it }
            val until = failedUntil[fullKey]
            if (until != null && until > System.currentTimeMillis()) return@withContext null
            val df = diskFile(fullKey)
            if (df.exists()) {
                val diskBmp = BitmapFactory.decodeFile(df.absolutePath)
                if (diskBmp != null) {
                    df.setLastModified(System.currentTimeMillis())
                    memCache.put(fullKey, diskBmp)
                    return@withContext diskBmp
                }
            }
        }
        if (large) return@withContext largeReads.withPermit { decodeBitmap(e, true, fill, budgetMB, fullKey) }
        thumbLocks[fullKey.hashCode() and 63].withLock {
            memCache.get(fullKey)?.let { return@withLock it }
            if ((failedUntil[fullKey] ?: 0L) > System.currentTimeMillis()) return@withLock null
            permits.withPermit { decodeBitmap(e, false, fill, budgetMB, fullKey) }
        }
    }

    private suspend fun decodeBitmap(e: Entry, large: Boolean, fill: Boolean, budgetMB: Int, fullKey: String): Bitmap? {
        val limit = if (large) 32 * 1024 * 1024 else 96 * 1024
        val thumb = if (large) null else thumbnail(e)?.let { url ->
            runCatching { fetchBytes(e, 2 * 1024 * 1024, false, url, useThumbClient = true) }.getOrNull()
        }
        if (thumb == null && !e.photo) {
            if (e.video && !large && fill) {
                val frame = extractVideoFrame(e)
                if (frame != null) {
                    memCache.put(fullKey, frame)
                    runCatching {
                        val encoded = java.io.ByteArrayOutputStream()
                        if (frame.compress(Bitmap.CompressFormat.JPEG, 80, encoded)) {
                            ThumbnailBudget.write(diskFile(fullKey), budgetMB * 1024L * 1024L) { encoded.writeTo(it) }
                        }
                    }
                    return frame
                }
            }
            Diagnostics.debug("Thumb", "No thumb available for ${e.path} (rawThumbBlank=${e.thumb.isBlank()}, video=${e.video})")
            failedUntil[fullKey] = System.currentTimeMillis() + 30_000L
            return null
        }
        val data = thumb ?: runCatching { if (large) originalBytes(e, limit) else headerBytes(e) }.getOrNull()
        currentCoroutineContext().ensureActive()
        val preview = if (thumb == null && !large && data != null && data.size.toLong() != e.size) {
            runCatching { ExifInterface(ByteArrayInputStream(data)).thumbnail }.getOrNull()
        } else data
        val fallbackLimit = (if (e.heif) 24 else 12) * 1024 * 1024
        val payload = preview ?: if (fill && !large && e.size in (limit + 1L)..fallbackLimit.toLong()) {
            runCatching { originalBytes(e, fallbackLimit) }.getOrNull()
        } else null
        currentCoroutineContext().ensureActive()
        if (payload == null) {
            if (!large && fill) failedUntil[fullKey] = System.currentTimeMillis() + 90_000L
            return null
        }
        val edge = if (large) 2200 else 380
        // ImageDecoder applies HEIF container rotation and mirrors itself. Never
        // rotate twice. Older vendor decoders may only expose the embedded JPEG.
        val native = if (e.heif && payload === data) runCatching {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(java.nio.ByteBuffer.wrap(payload))) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val ratio = maxOf(info.size.width, info.size.height).toDouble() / edge
                if (ratio > 1) decoder.setTargetSize(maxOf(1, (info.size.width / ratio).toInt()),
                    maxOf(1, (info.size.height / ratio).toInt()))
            }
        }.getOrNull() else null
        val oriented = native ?: decodeSampled(payload, data, edge, e.heif) ?: return null
        if (!large) {
            memCache.put(fullKey, oriented)
            runCatching {
                val encoded = java.io.ByteArrayOutputStream()
                if (oriented.compress(Bitmap.CompressFormat.JPEG, 80, encoded)) {
                    ThumbnailBudget.write(diskFile(fullKey), budgetMB * 1024L * 1024L) {
                        encoded.writeTo(it)
                    }
                }
            }
        }
        return oriented
    }

    private fun decodeSampled(payload: ByteArray, data: ByteArray?, edge: Int, heif: Boolean): Bitmap? {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(payload, 0, payload.size, opts)
        opts.inJustDecodeBounds = false
        opts.inSampleSize = 1
        while (maxOf(opts.outWidth, opts.outHeight) / opts.inSampleSize > edge) opts.inSampleSize *= 2
        val exif = runCatching { ExifInterface(ByteArrayInputStream(data ?: payload)) }.getOrNull()
        val bmp = BitmapFactory.decodeByteArray(payload, 0, payload.size, opts)
            ?: (if (heif) exif?.thumbnail?.let { BitmapFactory.decodeByteArray(it, 0, it.size) } else null)
            ?: return null
        return if (exif == null || (exif.rotationDegrees == 0 && !exif.isFlipped)) bmp else {
            val matrix = Matrix()
            if (exif.isFlipped) matrix.setScale(-1f, 1f)
            matrix.postRotate(exif.rotationDegrees.toFloat())
            Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true)
        }
    }

}

// All sites share one on-disk budget. Serialize atomic replacements and
// accounting across Drive instances, but leave image encoding outside the lock.
internal object ThumbnailBudget {
    private var directory: File? = null
    private var bytes: Long? = null

    @Synchronized fun clear(dir: File) {
        bytes = null
        dir.listFiles()?.forEach { it.delete() }
    }

    @Synchronized fun write(file: File, limit: Long, encode: (FileOutputStream) -> Unit) {
        val dir = requireNotNull(file.parentFile)
        if (directory != dir) { directory = dir; bytes = null }
        val previous = file.length()
        val temp = File.createTempFile("thumb", ".part", dir)
        try {
            FileOutputStream(temp).use(encode)
            if (!temp.renameTo(file)) return
        } finally { temp.delete() }
        val total = bytes?.let { (it - previous + file.length()).coerceAtLeast(0L) }
        if (total != null && total <= limit) { bytes = total; return }
        bytes = null
        val files = dir.listFiles() ?: return
        var actual = files.sumOf { it.length() }
        if (actual > limit) {
            for (f in files.sortedBy { it.lastModified() }) {
                val size = f.length()
                if (f.delete()) actual -= size
                if (actual <= limit * 4 / 5) break
            }
        }
        bytes = actual
    }
}
