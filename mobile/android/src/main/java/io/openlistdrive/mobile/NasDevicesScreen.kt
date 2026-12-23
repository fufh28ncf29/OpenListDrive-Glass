package io.openlistdrive.mobile

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.openlistdrive.shared.nas.DsmProtocol
import io.openlistdrive.shared.nas.EndpointKind
import io.openlistdrive.shared.nas.EndpointProbeResult
import io.openlistdrive.shared.nas.EndpointRouter
import io.openlistdrive.shared.nas.NasServiceInstance
import io.openlistdrive.shared.nas.OpenListOfflineProtocol
import io.openlistdrive.shared.nas.QbittorrentProtocol
import io.openlistdrive.shared.nas.RouteHealth
import io.openlistdrive.shared.nas.ServiceEndpoint
import io.openlistdrive.shared.nas.ServiceKind
import io.openlistdrive.shared.nas.TailscaleProtocol
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.FormBody
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

internal data class AndroidNasConfig(
    val name: String = "家庭群晖 NAS",
    val olLan: String = "",
    val olTs: String = "",
    val olPub: String = "",
    val qbLan: String = "",
    val qbTs: String = "",
    val qbUser: String = "",
    val qbPass: String = "",
    val dsmLan: String = "",
    val dsmTs: String = "",
    val dsmQcId: String = "",
    val dsmUser: String = "",
    val dsmPass: String = "",
    val dsmDid: String = "",
    val tsTailnet: String = "-",
    val tsToken: String = ""
)

internal data class AndroidOfflineTask(
    val id: String,
    val name: String,
    val stage: String,
    val isTransfer: Boolean,
    val progress: Double,
    val error: String
)

internal data class AndroidQbTorrent(
    val hash: String,
    val name: String,
    val stage: String,
    val progress: Double,
    val ratio: Double
)

internal data class AndroidDsmContainer(
    val name: String,
    val image: String,
    val status: String,
    val isRunning: Boolean,
    val impactWarning: String?
)

internal data class AndroidTsDevice(
    val id: String,
    val name: String,
    val os: String,
    val addresses: String,
    val status: String
)

internal class AndroidNasClient {
    private val cookieStore = ConcurrentHashMap<String, List<Cookie>>()
    private val http = OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .connectTimeout(4, TimeUnit.SECONDS)
        .readTimeout(16, TimeUnit.SECONDS)
        .cookieJar(object : CookieJar {
            override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
                cookieStore[url.host] = cookies
            }
            override fun loadForRequest(url: HttpUrl): List<Cookie> = cookieStore[url.host].orEmpty()
        })
        .build()

    private val ledger = ConcurrentHashMap<String, Long>()
    private val qbApiVersions = ConcurrentHashMap<String, String>()

    suspend fun probeBest(lan: String, ts: String, pub: String = "", probePath: String): Pair<String?, String> =
        withContext(Dispatchers.IO) {
            val eps = buildList {
                if (lan.isNotBlank()) add(ServiceEndpoint("lan", EndpointKind.LAN, lan.trim()))
                if (ts.isNotBlank()) add(ServiceEndpoint("ts", EndpointKind.TAILSCALE, ts.trim()))
                if (pub.isNotBlank()) add(ServiceEndpoint("pub", EndpointKind.PUBLIC_HTTPS, pub.trim()))
            }
            if (eps.isEmpty()) return@withContext null to "请先配置 NAS 地址"
            val instance = NasServiceInstance("svc", "nas", ServiceKind.OPENLIST, "NAS", endpoints = eps)
            val probes = mutableMapOf<String, EndpointProbeResult>()
            for (ep in eps) {
                val t0 = System.currentTimeMillis()
                val res = runCatching {
                    val url = ep.normalizedBaseUrl + "/" + probePath.trimStart('/')
                    http.newCall(Request.Builder().url(url).get().build()).execute().use { resp ->
                        val ms = System.currentTimeMillis() - t0
                        if (resp.code in 200..499 && resp.code !in 300..399) {
                            EndpointProbeResult(ep.id, RouteHealth.VERIFIED, ms, checkedAtEpochSec = System.currentTimeMillis() / 1000)
                        } else {
                            EndpointProbeResult(ep.id, RouteHealth.UNREACHABLE, ms, error = "HTTP ${resp.code}")
                        }
                    }
                }.getOrElse { EndpointProbeResult(ep.id, RouteHealth.UNREACHABLE, error = it.message) }
                probes[ep.id] = res
            }
            val decision = EndpointRouter.selectRoute(instance, probes)
            if (decision.allowCredentials && decision.selectedEndpoint != null) {
                decision.selectedEndpoint!!.normalizedBaseUrl to "${decision.routeLabel} · ${decision.reason}"
            } else {
                null to "${decision.routeLabel} · ${decision.reason}"
            }
        }

    suspend fun fetchTools(baseUrl: String, token: String, path: String): List<String> = withContext(Dispatchers.IO) {
        runCatching {
            val enc = URLEncoder.encode(path.ifBlank { "/" }, "UTF-8")
            val req = Request.Builder().url("${baseUrl.trimEnd('/')}/api/public/offline_download_tools?path=$enc").apply {
                if (token.isNotBlank()) header("Authorization", token)
            }.build()
            http.newCall(req).execute().use { resp ->
                val arr = JSONObject(resp.body?.string() ?: "{}").optJSONArray("data") ?: return@use emptyList()
                (0 until arr.length()).mapNotNull { arr.optString(it).takeIf { s -> s.isNotBlank() } }
            }
        }.getOrDefault(emptyList())
    }

    suspend fun submitAria2(siteId: String, baseUrl: String, token: String, targetPath: String, rawUrls: String, tool: String): Pair<Boolean, String> =
        withContext(Dispatchers.IO) {
            val urls = OpenListOfflineProtocol.validateUrls(rawUrls)
            if (urls.isEmpty()) return@withContext false to "请输入有效的 HTTP / HTTPS / 磁力链接"
            val normPath = if (targetPath.startsWith("/")) targetPath else "/$targetPath"
            val key = "$siteId|$normPath|$tool|${urls.joinToString("|")}"
            val now = System.currentTimeMillis()
            val prev = ledger[key]
            if (prev != null && now - prev < 30_000L) {
                return@withContext false to "30 秒内重复提交已拦截，请刷新任务列表核实"
            }
            ledger[key] = now

            val payload = JSONObject().apply {
                put("urls", JSONArray(urls))
                put("path", normPath)
                put("tool", tool)
                put("delete_policy", "delete_on_upload_succeed")
            }.toString()

            runCatching {
                val req = Request.Builder()
                    .url("${baseUrl.trimEnd('/')}/api/fs/add_offline_download")
                    .post(payload.toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .apply { if (token.isNotBlank()) header("Authorization", token) }
                    .build()
                http.newCall(req).execute().use { resp ->
                    val j = JSONObject(resp.body?.string() ?: "{}")
                    val code = j.optInt("code", resp.code)
                    if (code == 200) {
                        true to "NAS 已接收 ${urls.size} 条 $tool 任务（目标：$normPath），可安全退出手机应用"
                    } else {
                        ledger.remove(key)
                        false to "提交失败 ($code)：${j.optString("message")}"
                    }
                }
            }.getOrElse {
                ledger.remove(key)
                false to "连接 NAS 失败：${it.message}（不会静默改为本机下载）"
            }
        }

    suspend fun fetchOfflineTasks(baseUrl: String, token: String): List<AndroidOfflineTask> = withContext(Dispatchers.IO) {
        val base = baseUrl.trimEnd('/')
        val out = mutableListOf<AndroidOfflineTask>()
        val buckets = listOf(
            Triple("offline_download", "undone", false),
            Triple("offline_download", "done", false),
            Triple("offline_download_transfer", "undone", true),
            Triple("offline_download_transfer", "done", true)
        )
        for ((group, bucket, isTransfer) in buckets) {
            for (ep in listOf("$base/api/task/$group/$bucket", "$base/api/admin/task/$group/$bucket")) {
                val added = runCatching {
                    val req = Request.Builder().url(ep).apply { if (token.isNotBlank()) header("Authorization", token) }.build()
                    http.newCall(req).execute().use { resp ->
                        if (!resp.isSuccessful) return@use false
                        val j = JSONObject(resp.body?.string() ?: "{}")
                        if (j.optInt("code") != 200) return@use false
                        val arr = j.optJSONArray("data") ?: return@use true
                        for (i in 0 until arr.length()) {
                            val o = arr.getJSONObject(i)
                            val st = o.optInt("state", 0)
                            val stage = if (isTransfer) OpenListOfflineProtocol.classifyTransferTaskStage(st).name
                            else OpenListOfflineProtocol.classifyDownloadTaskStage(st).name
                            out.add(AndroidOfflineTask(o.optString("id"), o.optString("name"), stage, isTransfer, o.optDouble("progress", 0.0), o.optString("error")))
                        }
                        true
                    }
                }.getOrDefault(false)
                if (added) break
            }
        }
        out
    }

    suspend fun loginAndFetchQb(baseUrl: String, user: String, pass: String): Triple<Boolean, String, List<AndroidQbTorrent>> =
        withContext(Dispatchers.IO) {
            val trimmed = baseUrl.trim().trimEnd('/')
            val base = if (trimmed.contains("://")) trimmed else "http://$trimmed"
            runCatching {
                // Step 1: Support qBittorrent LAN no-password auth bypass first!
                var apiVer = ""
                var bypassOk = false
                runCatching {
                    val verReq = Request.Builder().url("$base/api/v2/app/webapiVersion")
                        .header("Referer", "$base/").header("Origin", base).build()
                    http.newCall(verReq).execute().use { resp ->
                        if (resp.isSuccessful) {
                            val txt = resp.body?.string()?.trim().orEmpty()
                            if (txt.isNotBlank() && !txt.contains("<") && txt.length <= 24) {
                                apiVer = txt
                                bypassOk = true
                            }
                        }
                    }
                }
                if (!bypassOk) {
                    val body = FormBody.Builder().add("username", user).add("password", pass).build()
                    val req = Request.Builder().url("$base/api/v2/auth/login")
                        .header("Referer", "$base/").header("Origin", base).post(body).build()
                    val ok = http.newCall(req).execute().use { it.isSuccessful && it.body?.string()?.trim().equals("Ok.", true) }
                    if (!ok) return@withContext Triple(false, "qBittorrent 登录失败", emptyList())
                    apiVer = http.newCall(Request.Builder().url("$base/api/v2/app/webapiVersion").header("Referer", "$base/").build()).execute().use { it.body?.string()?.trim() ?: "2.9.0" }
                }
                qbApiVersions[base] = apiVer
                val arr = http.newCall(Request.Builder().url("$base/api/v2/torrents/info").header("Referer", "$base/").build()).execute().use { JSONArray(it.body?.string() ?: "[]") }
                val list = (0 until arr.length()).map { i ->
                    val o = arr.getJSONObject(i)
                    val st = o.optString("state")
                    AndroidQbTorrent(o.optString("hash"), o.optString("name"), QbittorrentProtocol.classifyTorrentState(st).name, o.optDouble("progress", 0.0) * 100.0, o.optDouble("ratio", 0.0))
                }
                val label = if (bypassOk) "已免密直连 qBittorrent (WebAPI $apiVer)" else "已连接 qBittorrent (WebAPI $apiVer)"
                Triple(true, label, list)
            }.getOrElse { Triple(false, "连接 qB 失败：${it.message}", emptyList()) }
        }

    suspend fun qbAction(baseUrl: String, hash: String, kind: String, deleteFiles: Boolean = false): Boolean = withContext(Dispatchers.IO) {
        val base = baseUrl.trimEnd('/')
        val apiVer = qbApiVersions[base] ?: "2.9.0"
        val path = when (kind) {
            "pause" -> QbittorrentProtocol.pauseActionPath(apiVer)
            "resume" -> QbittorrentProtocol.resumeActionPath(apiVer)
            else -> "/api/v2/torrents/delete"
        }
        val fb = FormBody.Builder().add("hashes", hash).apply {
            if (kind == "delete") add("deleteFiles", if (deleteFiles) "true" else "false")
        }.build()
        runCatching { http.newCall(Request.Builder().url(base + path).post(fb).build()).execute().use { it.isSuccessful } }.getOrDefault(false)
    }

    suspend fun addQbMagnet(baseUrl: String, urls: String): Boolean = withContext(Dispatchers.IO) {
        val base = baseUrl.trimEnd('/')
        val body = MultipartBody.Builder().setType(MultipartBody.FORM).addFormDataPart("urls", urls).build()
        runCatching { http.newCall(Request.Builder().url("$base/api/v2/torrents/add").post(body).build()).execute().use { it.isSuccessful } }.getOrDefault(false)
    }

    suspend fun loginAndFetchDsm(baseUrl: String, user: String, pass: String, otp: String, did: String): Quad<Boolean, String, String, List<AndroidDsmContainer>> =
        withContext(Dispatchers.IO) {
            val base = baseUrl.trimEnd('/')
            runCatching {
                val fb = FormBody.Builder()
                    .add("api", "SYNO.API.Auth").add("version", "6").add("method", "login")
                    .add("session", "OpenListDrive").add("format", "sid").add("enable_device_token", "yes")
                    .add("account", user).add("passwd", pass)
                    .apply {
                        if (otp.isNotBlank()) add("otp_code", otp.trim())
                        if (did.isNotBlank()) add("device_id", did.trim())
                    }.build()
                val loginJson = http.newCall(Request.Builder().url("$base/webapi/entry.cgi").post(fb).build()).execute().use { JSONObject(it.body?.string() ?: "{}") }
                if (!loginJson.optBoolean("success")) {
                    val code = loginJson.optJSONObject("error")?.optInt("code", -1) ?: -1
                    val outcome = DsmProtocol.classifyAuthErrorCode(code)
                    return@withContext Quad(false, "", "DSM 登录失败 ($outcome / code=$code)", emptyList())
                }
                val sid = loginJson.getJSONObject("data").optString("sid")
                val encSid = URLEncoder.encode(sid, "UTF-8")
                var health = "DSM 已连接"
                runCatching {
                    val hj = http.newCall(Request.Builder().url("$base/webapi/entry.cgi?api=SYNO.Core.System.Utilization&version=1&method=get&_sid=$encSid").build()).execute().use { JSONObject(it.body?.string() ?: "{}") }
                    val d = hj.optJSONObject("data")
                    val cpu = (d?.optJSONObject("cpu")?.optDouble("user_load", 0.0) ?: 0.0) + (d?.optJSONObject("cpu")?.optDouble("system_load", 0.0) ?: 0.0)
                    val mem = d?.optJSONObject("memory")?.optDouble("real_usage", 0.0) ?: 0.0
                    health = "CPU ${cpu.toInt()}% · 内存 ${mem.toInt()}%"
                }
                val containers = mutableListOf<AndroidDsmContainer>()
                runCatching {
                    val cj = http.newCall(Request.Builder().url("$base/webapi/entry.cgi?api=SYNO.Docker.Container&version=1&method=list&limit=100&offset=0&_sid=$encSid").build()).execute().use { JSONObject(it.body?.string() ?: "{}") }
                    val arr = cj.optJSONObject("data")?.optJSONArray("containers")
                    if (arr != null) {
                        for (i in 0 until arr.length()) {
                            val o = arr.getJSONObject(i)
                            val name = o.optString("name")
                            val img = o.optString("image")
                            val st = o.optString("status")
                            containers.add(AndroidDsmContainer(name, img, st, st.equals("running", true), DsmProtocol.containerRestartImpactWarning(name, img)))
                        }
                    }
                }
                Quad(true, sid ?: "", health, containers.toList())
            }.getOrElse { Quad(false, "", "DSM 不可达：${it.message}", emptyList()) }
        }

    suspend fun operateContainer(baseUrl: String, sid: String, name: String, method: String): Boolean = withContext(Dispatchers.IO) {
        val fb = FormBody.Builder()
            .add("api", "SYNO.Docker.Container").add("version", "1").add("method", method)
            .add("name", name).add("_sid", sid).build()
        runCatching {
            http.newCall(Request.Builder().url("${baseUrl.trimEnd('/')}/webapi/entry.cgi").post(fb).build()).execute().use {
                JSONObject(it.body?.string() ?: "{}").optBoolean("success")
            }
        }.getOrDefault(false)
    }

    suspend fun fetchTailscale(tailnet: String, token: String): Pair<List<AndroidTsDevice>, String> = withContext(Dispatchers.IO) {
        if (token.isBlank()) return@withContext emptyList<AndroidTsDevice>() to "未配置 Tailscale 只读 API Token（可直接使用系统 Tailscale 客户端）"
        val tn = tailnet.ifBlank { "-" }
        runCatching {
            val req = Request.Builder().url("https://api.tailscale.com/api/v2/tailnet/$tn/devices").header("Authorization", "Bearer ${token.trim()}").build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptyList<AndroidTsDevice>() to "Tailscale API HTTP ${resp.code}"
                val arr = JSONObject(resp.body?.string() ?: "{}").optJSONArray("devices") ?: JSONArray()
                val out = (0 until arr.length()).map { i ->
                    val o = arr.getJSONObject(i)
                    val addrs = o.optJSONArray("addresses")?.let { a -> (0 until a.length()).map { idx -> a.optString(idx) }.joinToString(", ") } ?: ""
                    val st = TailscaleProtocol.classifyPeerStatus(
                        if (o.has("connectedToControl")) o.optBoolean("connectedToControl") else null,
                        o.optString("lastSeen").takeIf { it.isNotBlank() }
                    )
                    AndroidTsDevice(o.optString("id"), o.optString("name"), o.optString("os"), addrs, st.name)
                }
                out to "已读取 ${out.size} 台 Tailscale 设备"
            }
        }.getOrElse { emptyList<AndroidTsDevice>() to "读取 Tailscale 失败：${it.message}" }
    }
}

internal data class Quad<A, B, C, D>(val first: A, val second: B, val third: C, val fourth: D)

private object AndroidNasSecretVault {
    private const val ALIAS = "io.openlistdrive.nas.secrets.v1"
    private const val AAD = "nas_secret_v1"

    fun seal(plain: String): String {
        if (plain.isEmpty()) return ""
        return runCatching {
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, keystoreKey(ALIAS))
            cipher.updateAAD(AAD.toByteArray())
            val out = cipher.iv + cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
            java.util.Base64.getEncoder().encodeToString(out)
        }.getOrDefault("")
    }

    fun unseal(encoded: String): String {
        if (encoded.isBlank()) return ""
        return runCatching {
            val data = java.util.Base64.getDecoder().decode(encoded)
            if (data.size < 28) return ""
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.DECRYPT_MODE, keystoreKey(ALIAS), javax.crypto.spec.GCMParameterSpec(128, data, 0, 12))
            cipher.updateAAD(AAD.toByteArray())
            cipher.doFinal(data, 12, data.size - 12).decodeToString()
        }.getOrDefault("")
    }
}

@Composable
internal fun NasDevicesScreen(sites: List<SiteConfig>) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val client = remember { AndroidNasClient() }
    val dsmClient = remember { LanStashAndroidDsmClient.shared }
    val prefs = remember { ctx.getSharedPreferences("nas_devices_v1", Context.MODE_PRIVATE) }

    var cfg by remember {
        mutableStateOf(
            AndroidNasConfig(
                name = prefs.getString("name", "家庭群晖 NAS") ?: "家庭群晖 NAS",
                olLan = prefs.getString("olLan", "") ?: "",
                olTs = prefs.getString("olTs", "") ?: "",
                olPub = prefs.getString("olPub", "") ?: "",
                qbLan = prefs.getString("qbLan", "") ?: "",
                qbTs = prefs.getString("qbTs", "") ?: "",
                qbUser = prefs.getString("qbUser", "") ?: "",
                qbPass = AndroidNasSecretVault.unseal(prefs.getString("qbPassSealed", "") ?: ""),
                dsmLan = prefs.getString("dsmLan", "") ?: "",
                dsmTs = prefs.getString("dsmTs", "") ?: "",
                dsmQcId = prefs.getString("dsmQcId", "") ?: "",
                dsmUser = prefs.getString("dsmUser", "") ?: "",
                dsmPass = AndroidNasSecretVault.unseal(prefs.getString("dsmPassSealed", "") ?: ""),
                tsTailnet = prefs.getString("tsTailnet", "-") ?: "-",
                tsToken = AndroidNasSecretVault.unseal(prefs.getString("tsTokenSealed", "") ?: "")
            )
        )
    }

    var section by remember { mutableIntStateOf(0) }
    var routeText by remember { mutableStateOf("未探测线路") }
    var showConfigDialog by remember { mutableStateOf(false) }

    // Aria2 state (defaults to remote NAS OpenList site without touching phone's local OpenList!)
    var selectedSiteId by remember(sites) { mutableStateOf(sites.firstOrNull { !it.isLocal }?.id ?: sites.firstOrNull()?.id ?: "") }
    val remoteSite = sites.firstOrNull { it.id == selectedSiteId } ?: sites.firstOrNull()
    var tools by remember { mutableStateOf(listOf("aria2")) }
    var selectedTool by remember { mutableStateOf("aria2") }
    var targetPath by remember { mutableStateOf("/") }
    var urlsText by remember { mutableStateOf("") }
    var aria2Status by remember { mutableStateOf("") }
    var aria2Tasks by remember { mutableStateOf<List<AndroidOfflineTask>>(emptyList()) }

    // qBittorrent state
    var activeQbUrl by remember { mutableStateOf("") }
    var qbStatus by remember { mutableStateOf("未连接 qBittorrent") }
    var qbMagnet by remember { mutableStateOf("") }
    var qbTorrents by remember { mutableStateOf<List<AndroidQbTorrent>>(emptyList()) }

    // LanStash DSM state (QuickConnect, Storage, Containers/Logs, File Station, Synology Photos)
    var dsmOtp by remember { mutableStateOf("") }
    var dsmStatus by remember { mutableStateOf("未登录 DSM（支持局域网 / Tailscale / QuickConnect）") }
    var dsmStorage by remember { mutableStateOf<LanStashStorageView?>(null) }
    var dsmContainers by remember { mutableStateOf<List<AndroidDsmContainer>>(emptyList()) }
    var dsmLogs by remember { mutableStateOf<List<String>>(emptyList()) }
    var fsPath by remember { mutableStateOf("") }
    var fsItems by remember { mutableStateOf<List<LanStashFsEntry>>(emptyList()) }
    var synoPhotos by remember { mutableStateOf<List<LanStashPhotoEntry>>(emptyList()) }
    var synoPhotosShared by remember { mutableStateOf(false) }
    var confirmContainer by remember { mutableStateOf<Pair<AndroidDsmContainer, String>?>(null) }

    // Tailscale state
    var tsStatus by remember { mutableStateOf("保留系统 Tailscale 客户端，优先局域网 → Tailscale") }
    var tsDevices by remember { mutableStateOf<List<AndroidTsDevice>>(emptyList()) }

    fun saveCfg(c: AndroidNasConfig) {
        cfg = c
        prefs.edit()
            .putString("name", c.name).putString("olLan", c.olLan).putString("olTs", c.olTs).putString("olPub", c.olPub)
            .putString("qbLan", c.qbLan).putString("qbTs", c.qbTs).putString("qbUser", c.qbUser)
            .putString("qbPassSealed", AndroidNasSecretVault.seal(c.qbPass))
            .putString("dsmLan", c.dsmLan).putString("dsmTs", c.dsmTs).putString("dsmQcId", c.dsmQcId).putString("dsmUser", c.dsmUser)
            .putString("dsmPassSealed", AndroidNasSecretVault.seal(c.dsmPass))
            .putString("tsTailnet", c.tsTailnet)
            .putString("tsTokenSealed", AndroidNasSecretVault.seal(c.tsToken))
            .apply()
    }

    // Auto-connect NAS services when entering or switching tabs (persistent session, zero manual login friction!)
    LaunchedEffect(section, cfg.dsmLan, cfg.dsmTs, cfg.dsmQcId, cfg.qbLan, cfg.qbTs) {
        when (section) {
            1 -> {
                val target = cfg.qbLan.ifBlank { cfg.qbTs }
                if (target.isNotBlank()) {
                    activeQbUrl = target
                    val (_, msg, list) = client.loginAndFetchQb(target, cfg.qbUser, cfg.qbPass)
                    qbStatus = msg; qbTorrents = list
                }
            }
            2 -> {
                if (!dsmClient.isLoggedIn && (cfg.dsmLan.isNotBlank() || cfg.dsmTs.isNotBlank() || cfg.dsmQcId.isNotBlank())) {
                    val (ok, _, msg) = dsmClient.connectAndLogin(cfg.dsmLan, cfg.dsmTs, cfg.dsmQcId, cfg.dsmUser, cfg.dsmPass, dsmOtp, cfg.dsmDid)
                    dsmStatus = msg
                    if (ok) {
                        dsmStorage = runCatching { dsmClient.fetchStorageAndHealth() }.getOrNull()
                        dsmContainers = runCatching { dsmClient.listContainers() }.getOrDefault(emptyList())
                        dsmLogs = runCatching { dsmClient.fetchDockerLogs() }.getOrDefault(emptyList())
                    }
                }
            }
            3 -> {
                if (!dsmClient.isLoggedIn && (cfg.dsmLan.isNotBlank() || cfg.dsmTs.isNotBlank() || cfg.dsmQcId.isNotBlank())) {
                    val (_, _, msg) = dsmClient.connectAndLogin(cfg.dsmLan, cfg.dsmTs, cfg.dsmQcId, cfg.dsmUser, cfg.dsmPass, dsmOtp, cfg.dsmDid)
                    dsmStatus = msg
                }
                if (dsmClient.isLoggedIn) {
                    fsItems = runCatching { dsmClient.listFileStation(fsPath) }.getOrDefault(emptyList())
                    synoPhotos = runCatching { dsmClient.listPhotos(synoPhotosShared) }.getOrDefault(emptyList())
                }
            }
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(horizontal = 14.dp),
        contentPadding = PaddingValues(top = 12.dp, bottom = 96.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        item {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("设备与 NAS · ${cfg.name}", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                    Text(routeText, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                OutlinedButton(onClick = {
                    scope.launch {
                        val (_, msg) = client.probeBest(cfg.olLan, cfg.olTs, cfg.olPub, "/api/public/settings")
                        routeText = msg
                    }
                }) { Text("探测") }
                Spacer(Modifier.width(6.dp))
                FilledTonalButton(onClick = { showConfigDialog = true }) { Text("配置") }
            }
        }

        item {
            ScrollableTabRow(selectedTabIndex = section, edgePadding = 0.dp) {
                Tab(selected = section == 0, onClick = { section = 0 }, text = { Text("Aria2") })
                Tab(selected = section == 1, onClick = { section = 1 }, text = { Text("qB") })
                Tab(selected = section == 2, onClick = { section = 2 }, text = { Text("DSM 存储/容器") })
                Tab(selected = section == 3, onClick = { section = 3 }, text = { Text("File Station / Photos") })
                Tab(selected = section == 4, onClick = { section = 4 }, text = { Text("Tailscale") })
            }
        }

        when (section) {
            0 -> {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text("远程 NAS Aria2 离线下载（本机 OpenList 保持独立运行）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                            Text("当前执行站点：${remoteSite?.name ?: "请在设置添加远程 NAS OpenList 站点"} → $selectedTool → $targetPath", style = MaterialTheme.typography.bodySmall)
                            OutlinedTextField(targetPath, { targetPath = it }, label = { Text("目标云盘目录") }, modifier = Modifier.fillMaxWidth(), singleLine = true)
                            OutlinedTextField(urlsText, { urlsText = it }, label = { Text("HTTP / HTTPS / 磁力链接（可多行）") }, modifier = Modifier.fillMaxWidth(), minLines = 3)
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedButton(onClick = {
                                    val s = remoteSite ?: return@OutlinedButton
                                    scope.launch {
                                        val found = client.fetchTools(s.baseURL, s.token, targetPath)
                                        if (found.isNotEmpty()) { tools = found; selectedTool = found.first() }
                                        aria2Tasks = client.fetchOfflineTasks(s.baseURL, s.token)
                                    }
                                }) { Text("刷新任务") }
                                Button(onClick = {
                                    val s = remoteSite ?: return@Button
                                    scope.launch {
                                        val (ok, msg) = client.submitAria2(s.id, s.baseURL, s.token, targetPath, urlsText, selectedTool)
                                        aria2Status = msg
                                        if (ok) {
                                            urlsText = ""
                                            aria2Tasks = client.fetchOfflineTasks(s.baseURL, s.token)
                                        }
                                    }
                                }) { Text("提交到 NAS") }
                            }
                            if (aria2Status.isNotBlank()) Text(aria2Status, style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
                items(aria2Tasks, key = { "${it.isTransfer}_${it.id}" }) { t ->
                    ElevatedCard(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(12.dp)) {
                            Text(t.name.ifBlank { t.id }, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${t.stage} · ${t.progress.toInt()}%${if (t.error.isNotBlank()) " · ${t.error}" else ""}", style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
            1 -> {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(qbStatus, style = MaterialTheme.typography.bodySmall)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Button(onClick = {
                                    scope.launch {
                                        val (url, routeMsg) = client.probeBest(cfg.qbLan, cfg.qbTs, probePath = "/api/v2/app/version")
                                        if (url == null) { qbStatus = routeMsg; return@launch }
                                        activeQbUrl = url
                                        val (ok, msg, list) = client.loginAndFetchQb(url, cfg.qbUser, cfg.qbPass)
                                        qbStatus = "$msg · $routeMsg"
                                        if (ok) qbTorrents = list
                                    }
                                }) { Text("连接 / 刷新") }
                                OutlinedButton(onClick = {
                                    val u = activeQbUrl.ifBlank { cfg.qbLan.ifBlank { cfg.qbTs } }
                                    if (u.isNotBlank()) ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(u)))
                                }) { Text("打开完整 WebUI") }
                            }
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedTextField(qbMagnet, { qbMagnet = it }, label = { Text("磁力链接") }, modifier = Modifier.weight(1f), singleLine = true)
                                FilledTonalButton(onClick = {
                                    scope.launch {
                                        if (activeQbUrl.isNotBlank() && qbMagnet.isNotBlank() && client.addQbMagnet(activeQbUrl, qbMagnet)) {
                                            qbMagnet = ""
                                            qbTorrents = client.loginAndFetchQb(activeQbUrl, cfg.qbUser, cfg.qbPass).third
                                        }
                                    }
                                }) { Text("添加") }
                            }
                        }
                    }
                }
                items(qbTorrents, key = { it.hash }) { t ->
                    ElevatedCard(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(t.name, fontWeight = FontWeight.Medium, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            Text("${t.stage} · ${t.progress.toInt()}% · 分享率 ${"%.2f".format(t.ratio)}", style = MaterialTheme.typography.bodySmall)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                TextButton(onClick = { scope.launch { client.qbAction(activeQbUrl, t.hash, "pause"); qbTorrents = client.loginAndFetchQb(activeQbUrl, cfg.qbUser, cfg.qbPass).third } }) { Text("暂停") }
                                TextButton(onClick = { scope.launch { client.qbAction(activeQbUrl, t.hash, "resume"); qbTorrents = client.loginAndFetchQb(activeQbUrl, cfg.qbUser, cfg.qbPass).third } }) { Text("继续") }
                                TextButton(onClick = { scope.launch { client.qbAction(activeQbUrl, t.hash, "delete", false); qbTorrents = client.loginAndFetchQb(activeQbUrl, cfg.qbUser, cfg.qbPass).third } }) { Text("仅移除") }
                            }
                        }
                    }
                }
            }
            2 -> {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(dsmStatus, style = MaterialTheme.typography.bodySmall)
                            dsmStorage?.let { st ->
                                Text(st.overviewLine, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.bodyMedium)
                                st.pools.forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
                                st.volumes.forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
                                st.disks.forEach { Text(it, style = MaterialTheme.typography.labelSmall) }
                            }
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedTextField(dsmOtp, { dsmOtp = it }, label = { Text("OTP 验证码（按需）") }, modifier = Modifier.weight(1f), singleLine = true)
                                Button(onClick = {
                                    scope.launch {
                                        val (ok, _, msg) = dsmClient.connectAndLogin(cfg.dsmLan, cfg.dsmTs, cfg.dsmQcId, cfg.dsmUser, cfg.dsmPass, dsmOtp, cfg.dsmDid)
                                        dsmStatus = msg
                                        if (ok) {
                                            dsmStorage = runCatching { dsmClient.fetchStorageAndHealth() }.getOrNull()
                                            dsmContainers = runCatching { dsmClient.listContainers() }.getOrDefault(emptyList())
                                            dsmLogs = runCatching { dsmClient.fetchDockerLogs() }.getOrDefault(emptyList())
                                        }
                                    }
                                }) { Text("登录 / 刷新") }
                            }
                        }
                    }
                }
                items(dsmContainers, key = { it.name }) { c ->
                    ElevatedCard(Modifier.fillMaxWidth()) {
                        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text(c.name, fontWeight = FontWeight.Medium)
                                Text("${c.status} · ${c.image}", style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            TextButton(onClick = {
                                if (c.impactWarning != null) confirmContainer = c to "restart"
                                else scope.launch { dsmClient.controlContainer(c.name, "restart"); dsmContainers = runCatching { dsmClient.listContainers() }.getOrDefault(emptyList()) }
                            }) { Text("重启") }
                        }
                    }
                }
                if (dsmLogs.isNotEmpty()) {
                    item { Text("Docker 日志（最近 ${dsmLogs.size.coerceAtMost(15)} 条）", style = MaterialTheme.typography.titleSmall) }
                    items(dsmLogs.take(15)) { line ->
                        Text(line, style = MaterialTheme.typography.labelSmall)
                    }
                }
            }
            3 -> {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text("DSM File Station：${fsPath.ifBlank { "共享根目录" }}", fontWeight = FontWeight.SemiBold)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedButton(onClick = {
                                    fsPath = fsPath.substringBeforeLast('/', "")
                                    scope.launch { fsItems = runCatching { dsmClient.listFileStation(fsPath) }.getOrDefault(emptyList()) }
                                }) { Text("上级") }
                                Button(onClick = {
                                    scope.launch {
                                        if (!dsmClient.isLoggedIn) dsmClient.connectAndLogin(cfg.dsmLan, cfg.dsmTs, cfg.dsmQcId, cfg.dsmUser, cfg.dsmPass, dsmOtp, cfg.dsmDid)
                                        fsItems = runCatching { dsmClient.listFileStation(fsPath) }.getOrDefault(emptyList())
                                        synoPhotos = runCatching { dsmClient.listPhotos(synoPhotosShared) }.getOrDefault(emptyList())
                                    }
                                }) { Text("刷新文件与相册") }
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("Synology Photos 共享空间", modifier = Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                                Switch(checked = synoPhotosShared, onCheckedChange = { v ->
                                    synoPhotosShared = v
                                    scope.launch { synoPhotos = runCatching { dsmClient.listPhotos(v) }.getOrDefault(emptyList()) }
                                })
                            }
                        }
                    }
                }
                items(fsItems, key = { it.path }) { item ->
                    ElevatedCard(
                        onClick = {
                            if (item.isDir) {
                                fsPath = item.path
                                scope.launch { fsItems = runCatching { dsmClient.listFileStation(fsPath) }.getOrDefault(emptyList()) }
                            }
                        },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(if (item.isDir) Icons.Default.Folder else Icons.Default.InsertDriveFile, null)
                            Spacer(Modifier.width(10.dp))
                            Text(item.name, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(if (item.isDir) "目录" else "${item.size / 1024} KB", style = MaterialTheme.typography.labelSmall)
                        }
                    }
                }
                if (synoPhotos.isNotEmpty()) {
                    item { Text("Synology Photos (${synoPhotos.size})", style = MaterialTheme.typography.titleSmall) }
                    items(synoPhotos.take(30), key = { it.id }) { p ->
                        ElevatedCard(Modifier.fillMaxWidth()) {
                            Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                Icon(if (p.type == "video") Icons.Default.Videocam else Icons.Default.Photo, null)
                                Spacer(Modifier.width(8.dp))
                                Text(p.filename, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(p.dimensions, style = MaterialTheme.typography.labelSmall)
                            }
                        }
                    }
                }
            }
            else -> {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(tsStatus, style = MaterialTheme.typography.bodySmall)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Button(onClick = {
                                    scope.launch {
                                        val (devs, msg) = client.fetchTailscale(cfg.tsTailnet, cfg.tsToken)
                                        tsDevices = devs; tsStatus = msg
                                    }
                                }) { Text("刷新设备") }
                                OutlinedButton(onClick = {
                                    ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(TailscaleProtocol.ADMIN_CONSOLE_URL)))
                                }) { Text("官方控制台") }
                            }
                        }
                    }
                }
                items(tsDevices, key = { it.id }) { d ->
                    ElevatedCard(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(12.dp)) {
                            Text("${d.name} (${d.status})", fontWeight = FontWeight.Medium)
                            Text("${d.os} · ${d.addresses}", style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
        }
    }

    confirmContainer?.let { (c, method) ->
        AlertDialog(
            onDismissRequest = { confirmContainer = null },
            title = { Text("关键容器操作确认") },
            text = { Text(c.impactWarning ?: "确认操作容器 ${c.name}？") },
            confirmButton = {
                TextButton(onClick = {
                    scope.launch { dsmClient.controlContainer(c.name, method); dsmContainers = runCatching { dsmClient.listContainers() }.getOrDefault(emptyList()) }
                    confirmContainer = null
                }) { Text("确认执行") }
            },
            dismissButton = { TextButton(onClick = { confirmContainer = null }) { Text("取消") } }
        )
    }

    if (showConfigDialog) {
        var name by remember { mutableStateOf(cfg.name) }
        var olLan by remember { mutableStateOf(cfg.olLan) }
        var olTs by remember { mutableStateOf(cfg.olTs) }
        var qbLan by remember { mutableStateOf(cfg.qbLan) }
        var qbTs by remember { mutableStateOf(cfg.qbTs) }
        var qbUser by remember { mutableStateOf(cfg.qbUser) }
        var qbPass by remember { mutableStateOf(cfg.qbPass) }
        var dsmLan by remember { mutableStateOf(cfg.dsmLan) }
        var dsmTs by remember { mutableStateOf(cfg.dsmTs) }
        var dsmQcId by remember { mutableStateOf(cfg.dsmQcId) }
        var dsmUser by remember { mutableStateOf(cfg.dsmUser) }
        var dsmPass by remember { mutableStateOf(cfg.dsmPass) }
        var tsToken by remember { mutableStateOf(cfg.tsToken) }
        AlertDialog(
            onDismissRequest = { showConfigDialog = false },
            title = { Text("配置 NAS 多服务") },
            text = {
                LazyColumn(Modifier.heightIn(max = 360.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    item { OutlinedTextField(name, { name = it }, label = { Text("NAS 名称") }, singleLine = true) }
                    item { OutlinedTextField(olLan, { olLan = it }, label = { Text("OpenList 局域网地址") }, singleLine = true) }
                    item { OutlinedTextField(olTs, { olTs = it }, label = { Text("OpenList Tailscale 地址") }, singleLine = true) }
                    item { OutlinedTextField(qbLan, { qbLan = it }, label = { Text("qBittorrent 局域网地址") }, singleLine = true) }
                    item { OutlinedTextField(qbTs, { qbTs = it }, label = { Text("qBittorrent Tailscale 地址") }, singleLine = true) }
                    item { OutlinedTextField(qbUser, { qbUser = it }, label = { Text("qB 用户名") }, singleLine = true) }
                    item { OutlinedTextField(qbPass, { qbPass = it }, label = { Text("qB 密码") }, singleLine = true) }
                    item { OutlinedTextField(dsmLan, { dsmLan = it }, label = { Text("DSM 局域网地址") }, singleLine = true) }
                    item { OutlinedTextField(dsmTs, { dsmTs = it }, label = { Text("DSM Tailscale 地址") }, singleLine = true) }
                    item { OutlinedTextField(dsmQcId, { dsmQcId = it }, label = { Text("QuickConnect ID（可选）") }, singleLine = true) }
                    item { OutlinedTextField(dsmUser, { dsmUser = it }, label = { Text("DSM 用户名") }, singleLine = true) }
                    item { OutlinedTextField(dsmPass, { dsmPass = it }, label = { Text("DSM 密码") }, singleLine = true) }
                    item { OutlinedTextField(tsToken, { tsToken = it }, label = { Text("Tailscale 只读 API Token") }, singleLine = true) }
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    saveCfg(cfg.copy(name = name, olLan = olLan, olTs = olTs, qbLan = qbLan, qbTs = qbTs, qbUser = qbUser, qbPass = qbPass, dsmLan = dsmLan, dsmTs = dsmTs, dsmQcId = dsmQcId, dsmUser = dsmUser, dsmPass = dsmPass, tsToken = tsToken))
                    showConfigDialog = false
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { showConfigDialog = false }) { Text("取消") } }
        )
    }
}
