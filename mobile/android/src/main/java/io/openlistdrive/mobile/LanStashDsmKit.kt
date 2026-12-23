// Ported & adapted from LanStash (yuangy1995/dsm-native-client @ 8f9a15cca87017a14b08fe8809e195097c491e20)
// Upstream:
// - android/.../network/DsmQuickConnectResolver.kt & DsmApi.kt
// - android/.../feature/containers/data/ContainerRepository.kt
// - android/.../feature/nas/data/NasAdminRepository.kt
// - android/.../feature/files/data/FileStationRepository.kt
// - android/.../feature/photos/data/SynologyPhotosRepository.kt
// Copyright (c) 2026 yuangy1995
// Licensed under Apache License 2.0 and MIT + NO CLAUDE License (MITNC-1.0)
// See THIRD_PARTY_LICENSES/LanStash/LICENSE and THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC.

package io.openlistdrive.mobile

import io.openlistdrive.shared.nas.DsmProtocol
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import okhttp3.FormBody
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

internal data class LanStashCapability(
    val name: String,
    val path: String,
    val minVersion: Int,
    val maxVersion: Int,
    val jsonFormat: Boolean
) {
    fun encodeParam(value: String): String =
        if (jsonFormat) JSONObject.quote(value) else value
}

internal data class LanStashStorageView(
    val overviewLine: String,
    val pools: List<String>,
    val volumes: List<String>,
    val disks: List<String>
)

internal data class LanStashFsEntry(
    val path: String,
    val name: String,
    val isDir: Boolean,
    val size: Long
)

internal data class LanStashPhotoEntry(
    val id: Int,
    val filename: String,
    val type: String,
    val size: Long,
    val dimensions: String
)

internal class LanStashAndroidDsmClient {
    companion object {
        val shared = LanStashAndroidDsmClient()
    }

    private val http = OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .build()

    private var capabilities: Map<String, LanStashCapability> = emptyMap()
    var baseUrl: String = ""
        private set
    var sid: String = ""
        private set
    var synoToken: String = ""
        private set

    val isLoggedIn: Boolean get() = sid.isNotBlank()

    suspend fun resolveQuickConnect(rawId: String): Pair<String, String> = withContext(Dispatchers.IO) {
        val id = rawId.trim()
        require(id.length in 2..63 && !id.contains("/") && !id.contains(".")) { "无效 QuickConnect ID" }

        val pending = ArrayDeque(listOf("https://global.quickconnect.to/Serv.php", "https://global.quickconnect.cn/Serv.php"))
        val seen = pending.toMutableSet()
        var okObj: JSONObject? = null

        while (pending.isNotEmpty()) {
            val cu = pending.removeFirst()
            val arr = runCatching { sendQc("get_server_info", false, id, cu) }.getOrNull() ?: continue
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                if (o.optInt("errno", -1) == 0) { okObj = o; break }
                val sites = o.optJSONArray("sites") ?: continue
                for (j in 0 until sites.length()) {
                    val host = sites.optString(j).lowercase()
                    if (host.endsWith(".quickconnect.to") || host.endsWith(".quickconnect.cn")) {
                        val next = "https://$host/Serv.php"
                        if (seen.size < 8 && seen.add(next)) pending.add(next)
                    }
                }
            }
            if (okObj != null) break
        }
        val ok = okObj ?: error("未找到 QuickConnect 设备")
        val dsState = ok.optJSONObject("server")?.optString("ds_state").orEmpty()
        require(dsState.equals("CONNECTED", true)) { "QuickConnect 显示设备离线" }

        val port = ok.optJSONObject("service")?.optInt("port", 5001) ?: 5001
        val smart = ok.optJSONObject("smartdns")
        if (smart != null) {
            val lans = smart.optJSONArray("lan")
            if (lans != null) {
                for (i in 0 until lans.length()) {
                    val h = lans.optString(i).lowercase()
                    if (h.contains(".direct.quickconnect.")) {
                        return@withContext (if (port == 443) "https://$h" else "https://$h:$port") to "QuickConnect 局域网直连"
                    }
                }
            }
            val ext = smart.optString("host").lowercase()
            if (ext.contains(".direct.quickconnect.")) {
                return@withContext (if (port == 443) "https://$ext" else "https://$ext:$port") to "QuickConnect 外网直连"
            }
        }

        val controlHost = ok.optJSONObject("env")?.optString("control_host")?.lowercase().orEmpty()
        require(controlHost.endsWith(".quickconnect.to") || controlHost.endsWith(".quickconnect.cn")) { "无可用中继控制节点" }
        val tunnelArr = sendQc("request_tunnel", true, id, "https://$controlHost/Serv.php")
        var tok: JSONObject? = null
        for (i in 0 until tunnelArr.length()) {
            val o = tunnelArr.optJSONObject(i)
            if (o != null && o.optInt("errno", -1) == 0) { tok = o; break }
        }
        val relayResp = tok ?: error("QuickConnect 中继不可用")
        val serverId = relayResp.optJSONObject("server")?.optString("serverID").orEmpty()
        val region = relayResp.optJSONObject("env")?.optString("relay_region")?.lowercase().orEmpty()
        require(serverId.isNotBlank() && region.isNotBlank()) { "中继响应缺少身份字段" }
        val top = if (controlHost.endsWith(".quickconnect.cn")) "cn" else "to"
        val relayHost = "${id.lowercase()}.$region.quickconnect.$top"
        val pingPath = relayResp.optJSONObject("server")?.optString("pingpong_path")
            ?.takeIf { it.startsWith("/") } ?: "/webman/pingpong.cgi?action=cors&quickconnect=true"
        val expectedEzid = MessageDigest.getInstance("MD5").digest(serverId.toByteArray())
            .joinToString("") { "%02x".format(it) }

        repeat(4) {
            val verified = runCatching {
                http.newCall(Request.Builder().url("https://$relayHost$pingPath").get().build()).execute().use { resp ->
                    if (!resp.isSuccessful) return@use false
                    val ezid = JSONObject(resp.body?.string() ?: "{}").optString("ezid")
                    ezid.equals(expectedEzid, ignoreCase = true)
                }
            }.getOrDefault(false)
            if (verified) return@withContext "https://$relayHost" to "QuickConnect 官方中继"
            delay(800)
        }
        error("QuickConnect 中继身份验证超时")
    }

    private fun sendQc(cmd: String, stopWhenSuccess: Boolean, serverId: String, controlUrl: String): JSONArray {
        val body = JSONArray().put(
            JSONObject()
                .put("version", 1).put("command", cmd)
                .put("stop_when_error", false).put("stop_when_success", stopWhenSuccess)
                .put("id", "mainapp_https").put("serverID", serverId)
                .put("is_gofile", false).put("path", "")
        ).toString()
        val req = Request.Builder().url(controlUrl)
            .post(body.toRequestBody("application/json; charset=utf-8".toMediaType()))
            .build()
        return http.newCall(req).execute().use { JSONArray(it.body?.string() ?: "[]") }
    }

    suspend fun connectAndLogin(
        lanUrl: String,
        tsUrl: String,
        qcId: String,
        username: String,
        password: String,
        otp: String,
        deviceId: String
    ): Triple<Boolean, String, String> = withContext(Dispatchers.IO) {
        val candidates = buildList {
            if (lanUrl.isNotBlank()) add(lanUrl.trim().trimEnd('/') to "局域网直连")
            if (tsUrl.isNotBlank()) add(tsUrl.trim().trimEnd('/') to "Tailscale")
        }
        var chosen: Pair<String, String>? = null
        var lastErr = "未配置 DSM 地址或 QuickConnect ID"
        for ((b, n) in candidates) {
            runCatching { discover(b) }.onSuccess { chosen = b to n }.onFailure { lastErr = "$n: ${it.message}" }
            if (chosen != null) break
        }
        if (chosen == null && qcId.isNotBlank()) {
            runCatching {
                val (qcUrl, qcNote) = resolveQuickConnect(qcId)
                discover(qcUrl)
                qcUrl to qcNote
            }.onSuccess { chosen = it }.onFailure { lastErr = "QuickConnect: ${it.message}" }
        }
        val (active, note) = chosen ?: return@withContext Triple(false, deviceId, "DSM 不可达：$lastErr")

        val authCap = capabilities["SYNO.API.Auth"]
        val ver = authCap?.let { it.maxVersion.coerceAtMost(7).coerceAtLeast(it.minVersion.coerceAtLeast(3)) } ?: 7
        val path = authCap?.let { normPath(it.path) } ?: "/webapi/auth.cgi"
        val fb = FormBody.Builder()
            .add("api", "SYNO.API.Auth").add("version", ver.toString()).add("method", "login")
            .add("session", "FileStation").add("format", "sid")
            .add("account", username.trim()).add("passwd", password)
            .apply {
                if (ver >= 6) {
                    add("enable_syno_token", "yes")
                    add("enable_device_token", "yes")
                    add("device_name", "OpenListDrive Android")
                    if (deviceId.isNotBlank()) add("device_id", deviceId.trim())
                }
                if (otp.isNotBlank()) add("otp_code", otp.trim())
            }.build()

        runCatching {
            val root = http.newCall(Request.Builder().url(active + path).post(fb).build()).execute().use {
                JSONObject(it.body?.string() ?: "{}")
            }
            if (root.optBoolean("success")) {
                val data = root.getJSONObject("data")
                baseUrl = active
                sid = data.optString("sid")
                synoToken = data.optString("synotoken")
                val did = data.optString("did").ifBlank { deviceId }
                Triple(true, did, "DSM 已连接（$note · ${capabilities.size} 个能力）")
            } else {
                val code = root.optJSONObject("error")?.optInt("code", -1) ?: -1
                val outcome = DsmProtocol.classifyAuthErrorCode(code)
                Triple(false, deviceId, "DSM 登录失败 ($outcome / 错误码 $code)")
            }
        }.getOrElse { Triple(false, deviceId, "DSM 登录异常：${it.message}") }
    }

    private fun discover(base: String) {
        val url = "$base/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query&query=all"
        val root = http.newCall(Request.Builder().url(url).get().build()).execute().use { JSONObject(it.body?.string() ?: "{}") }
        check(root.optBoolean("success")) { "SYNO.API.Info 失败" }
        val data = root.getJSONObject("data")
        val map = mutableMapOf<String, LanStashCapability>()
        val keys = data.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            val o = data.optJSONObject(k) ?: continue
            map[k] = LanStashCapability(
                name = k,
                path = o.optString("path", "entry.cgi"),
                minVersion = o.optInt("minVersion", 1),
                maxVersion = o.optInt("maxVersion", 1),
                jsonFormat = o.optString("requestFormat").equals("JSON", ignoreCase = true)
            )
        }
        capabilities = map
    }

    private fun enc(api: String, v: String): String = capabilities[api]?.encodeParam(v) ?: v

    private fun callApi(api: String, method: String, ver: Int = 1, params: Map<String, String> = emptyMap(), post: Boolean = false): JSONObject {
        check(sid.isNotBlank()) { "尚未登录 DSM" }
        val cap = capabilities[api]
        val v = cap?.let { ver.coerceIn(it.minVersion, it.maxVersion) } ?: ver
        val path = cap?.let { normPath(it.path) } ?: "/webapi/entry.cgi"
        val all = LinkedHashMap<String, String>().apply {
            put("api", api); put("version", v.toString()); put("method", method); put("_sid", sid)
            putAll(params)
        }
        val reqBuilder = if (post) {
            val fb = FormBody.Builder().apply { all.forEach { (k, value) -> add(k, value) } }.build()
            Request.Builder().url(baseUrl + path).post(fb)
        } else {
            val qs = all.entries.joinToString("&") { "${URLEncoder.encode(it.key, "UTF-8")}=${URLEncoder.encode(it.value, "UTF-8")}" }
            Request.Builder().url("$baseUrl$path?$qs").get()
        }
        if (synoToken.isNotBlank()) reqBuilder.header("X-SYNO-TOKEN", synoToken)
        val root = http.newCall(reqBuilder.build()).execute().use { JSONObject(it.body?.string() ?: "{}") }
        check(root.optBoolean("success")) { "DSM $api.$method 错误码 ${root.optJSONObject("error")?.optInt("code", -1)}" }
        return root.optJSONObject("data") ?: JSONObject()
    }

    suspend fun fetchStorageAndHealth(): LanStashStorageView = withContext(Dispatchers.IO) {
        val info = runCatching { callApi("SYNO.Core.System", "info", 3) }.getOrNull() ?: JSONObject()
        val util = runCatching {
            callApi("SYNO.Core.System.Utilization", "get", 1, mapOf("type" to enc("SYNO.Core.System.Utilization", "current"), "resource" to enc("SYNO.Core.System.Utilization", "all")))
        }.getOrNull() ?: JSONObject()
        val cpuObj = util.optJSONObject("cpu")
        val cpu = (cpuObj?.optInt("user_load", 0) ?: 0) + (cpuObj?.optInt("system_load", 0) ?: 0)
        val mem = util.optJSONObject("memory")?.optInt("real_usage", 0) ?: 0
        val overview = "${info.optString("model", "Synology")} · DSM ${info.optString("firmware_ver")} · CPU $cpu% · 内存 $mem%"

        val st = runCatching { callApi("SYNO.Storage.CGI.Storage", "load_info", 1) }.getOrNull() ?: JSONObject()
        val pools = mutableListOf<String>()
        st.optJSONArray("storagePools")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                pools.add("存储池 ${o.optString("desc").ifBlank { o.optString("id") }} [${o.optString("raidType", "RAID")}] · ${o.optString("status")}")
            }
        }
        val vols = mutableListOf<String>()
        st.optJSONArray("volumes")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                vols.add("卷 ${o.optString("id")} (${o.optString("fs_type")}) · ${o.optString("status")}")
            }
        }
        val disks = mutableListOf<String>()
        st.optJSONArray("disks")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                disks.add("${o.optString("name")} · ${o.optString("model")} · SMART=${o.optString("smart_status")} · ${o.optInt("temp")}°C")
            }
        }
        LanStashStorageView(overview, pools, vols, disks)
    }

    suspend fun listContainers(): List<AndroidDsmContainer> = withContext(Dispatchers.IO) {
        val d = callApi("SYNO.Docker.Container", "list", 1, mapOf("offset" to "0", "limit" to "-1", "type" to enc("SYNO.Docker.Container", "all")))
        val arr = d.optJSONArray("containers") ?: return@withContext emptyList()
        buildList {
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val stateObj = o.optJSONObject("State") ?: o.optJSONObject("state")
                val st = o.optString("State").ifBlank {
                    o.optString("state").ifBlank {
                        stateObj?.optString("Status").orEmpty().ifBlank {
                            if (stateObj?.optBoolean("Running") == true || o.optBoolean("running")) "running" else "stopped"
                        }
                    }
                }
                val name = o.optString("Name").ifBlank { o.optString("name") }.trimStart('/')
                val img = o.optString("Image").ifBlank { o.optString("image") }
                add(AndroidDsmContainer(name, img, o.optString("Status").ifBlank { st }, st.equals("running", true), DsmProtocol.containerRestartImpactWarning(name, img)))
            }
        }
    }

    suspend fun controlContainer(name: String, action: String): Boolean = withContext(Dispatchers.IO) {
        runCatching { callApi("SYNO.Docker.Container", action, 1, mapOf("name" to enc("SYNO.Docker.Container", name)), post = true); true }.getOrDefault(false)
    }

    suspend fun fetchDockerLogs(): List<String> = withContext(Dispatchers.IO) {
        val api = "SYNO.Docker.Log"
        val d = callApi(
            api, "list", 1,
            mapOf(
                "action" to enc(api, "load"), "offset" to "0", "limit" to "80",
                "sort_by" to enc(api, "time"), "sort_dir" to enc(api, "DESC"),
                "loglevel" to enc(api, ""), "filter_content" to enc(api, ""),
                "datefrom" to "0", "dateto" to "0"
            )
        )
        val arr = d.optJSONArray("logs") ?: d.optJSONArray("events") ?: d.optJSONArray("data") ?: return@withContext emptyList()
        (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            "[${o.optString("time")}] ${o.optString("container")}: ${o.optString("msg").ifBlank { o.optString("message") }}"
        }
    }

    suspend fun listFileStation(path: String): List<LanStashFsEntry> = withContext(Dispatchers.IO) {
        val api = "SYNO.FileStation.List"
        val isRoot = path.isBlank() || path == "/"
        val params = LinkedHashMap<String, String>().apply {
            put("offset", "0"); put("limit", "200")
            put("sort_by", enc(api, "name")); put("sort_direction", enc(api, "asc"))
            put("additional", "[\"size\"]")
            if (!isRoot) put("folder_path", enc(api, path))
        }
        val d = callApi(api, if (isRoot) "list_share" else "list", 2, params)
        val arr = d.optJSONArray(if (isRoot) "shares" else "files") ?: return@withContext emptyList()
        (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            val sz = o.optJSONObject("additional")?.optLong("size", 0L) ?: 0L
            LanStashFsEntry(o.optString("path"), o.optString("name"), isRoot || o.optBoolean("isdir"), sz)
        }
    }

    suspend fun listPhotos(shared: Boolean): List<LanStashPhotoEntry> = withContext(Dispatchers.IO) {
        val api = if (shared) "SYNO.FotoTeam.Browse.Item" else "SYNO.Foto.Browse.Item"
        val d = callApi(api, "list", 4, mapOf("offset" to "0", "limit" to "80", "additional" to "[\"resolution\"]"))
        val arr = d.optJSONArray("list") ?: return@withContext emptyList()
        (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            val res = o.optJSONObject("additional")?.optJSONObject("resolution")
            LanStashPhotoEntry(o.optInt("id"), o.optString("filename"), o.optString("type", "photo"), o.optLong("filesize", 0L),
                "${res?.optInt("width", 0) ?: 0}×${res?.optInt("height", 0) ?: 0}")
        }
    }

    private fun normPath(p: String): String {
        val t = p.trim().trimStart('/')
        return if (t.startsWith("webapi/", ignoreCase = true)) "/$t" else "/webapi/$t"
    }
}
