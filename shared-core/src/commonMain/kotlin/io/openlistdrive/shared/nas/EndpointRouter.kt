package io.openlistdrive.shared.nas

data class EndpointProbeResult(
    val endpointId: String,
    val health: RouteHealth,
    val latencyMs: Long = -1L,
    val observedFingerprint: String? = null,
    val observedCertSha256: String? = null,
    val error: String? = null,
    val checkedAtEpochSec: Long = 0L
)

data class RouteDecision(
    val selectedEndpoint: ServiceEndpoint?,
    val health: RouteHealth,
    val routeLabel: String,
    val allowCredentials: Boolean,
    val reason: String,
    val lastSuccessEpochSec: Long? = null
)

/**
 * Deterministic Tailscale / LAN / Public-HTTPS endpoint selector with strict anti-credential-leak guards.
 *
 * Rules:
 * 1. Verified LAN endpoint wins first, then verified Tailscale IP/MagicDNS, then user-enabled Public HTTPS.
 * 2. Manual endpoint override is respected when enabled & verified.
 * 3. NEVER sends credentials if observed service identity or pinned TLS cert mismatches.
 * 4. NEVER follows cross-origin auth redirects to an untrusted host.
 */
object EndpointRouter {
    fun selectRoute(
        instance: NasServiceInstance,
        probes: Map<String, EndpointProbeResult>,
        lastSuccessEpochSec: Long? = null
    ): RouteDecision {
        val enabledEndpoints = instance.endpoints.filter { it.enabled }
        if (enabledEndpoints.isEmpty()) {
            return RouteDecision(
                selectedEndpoint = null,
                health = RouteHealth.UNREACHABLE,
                routeLabel = "未配置线路",
                allowCredentials = false,
                reason = "当前服务未配置任何可用地址",
                lastSuccessEpochSec = lastSuccessEpochSec
            )
        }

        // Manual override check
        instance.manualEndpointId?.let { manualId ->
            val manual = enabledEndpoints.firstOrNull { it.id == manualId }
            if (manual != null) {
                val probe = probes[manual.id]
                val evaluated = evaluateSecurity(manual, probe)
                return RouteDecision(
                    selectedEndpoint = manual,
                    health = evaluated.first,
                    routeLabel = "${labelForKind(manual.kind)}（手动指定）",
                    allowCredentials = evaluated.second,
                    reason = evaluated.third,
                    lastSuccessEpochSec = if (evaluated.first == RouteHealth.VERIFIED) probe?.checkedAtEpochSec else lastSuccessEpochSec
                )
            }
        }

        val ordered = enabledEndpoints.sortedBy { it.kind.defaultPriority }

        // 1. Prefer first verified & security-clean endpoint in strict priority: LAN -> Tailscale -> Public HTTPS
        for (ep in ordered) {
            val probe = probes[ep.id] ?: continue
            val (health, allowCreds, reason) = evaluateSecurity(ep, probe)
            if (health == RouteHealth.VERIFIED && allowCreds) {
                return RouteDecision(
                    selectedEndpoint = ep,
                    health = RouteHealth.VERIFIED,
                    routeLabel = labelForKind(ep.kind),
                    allowCredentials = true,
                    reason = reason,
                    lastSuccessEpochSec = probe.checkedAtEpochSec
                )
            }
        }

        // 2. If any endpoint failed due to identity/cert mismatch, surface the exact security warning and block credentials!
        for (ep in ordered) {
            val probe = probes[ep.id] ?: continue
            val (health, _, reason) = evaluateSecurity(ep, probe)
            if (health == RouteHealth.IDENTITY_MISMATCH || health == RouteHealth.CERT_MISMATCH) {
                return RouteDecision(
                    selectedEndpoint = ep,
                    health = health,
                    routeLabel = "${labelForKind(ep.kind)}（安全拦截）",
                    allowCredentials = false,
                    reason = reason,
                    lastSuccessEpochSec = lastSuccessEpochSec
                )
            }
        }

        // 3. Otherwise unreachable (or not yet probed)
        val fallback = ordered.first()
        val firstProbe = probes[fallback.id]
        val health = firstProbe?.health ?: RouteHealth.UNKNOWN
        return RouteDecision(
            selectedEndpoint = fallback,
            health = health,
            routeLabel = if (health == RouteHealth.UNKNOWN) "${labelForKind(fallback.kind)}（待探测）" else "离线",
            allowCredentials = false,
            reason = firstProbe?.error ?: "所有候选线路均不可达，已保留本机独立运行",
            lastSuccessEpochSec = lastSuccessEpochSec
        )
    }

    fun evaluateSecurity(endpoint: ServiceEndpoint, probe: EndpointProbeResult?): Triple<RouteHealth, Boolean, String> {
        if (probe == null) return Triple(RouteHealth.UNKNOWN, false, "尚未完成服务身份探测")
        if (probe.health == RouteHealth.UNREACHABLE) {
            return Triple(RouteHealth.UNREACHABLE, false, probe.error ?: "线路不可达")
        }
        if (!endpoint.pinnedCertSha256.isNullOrBlank() &&
            !probe.observedCertSha256.isNullOrBlank() &&
            !endpoint.pinnedCertSha256.equals(probe.observedCertSha256, ignoreCase = true)
        ) {
            return Triple(RouteHealth.CERT_MISMATCH, false, "TLS 证书指纹变化，已禁止发送凭据，请核对证书")
        }
        if (!endpoint.expectedIdentityFingerprint.isNullOrBlank() &&
            !probe.observedFingerprint.isNullOrBlank() &&
            !endpoint.expectedIdentityFingerprint.equals(probe.observedFingerprint, ignoreCase = true)
        ) {
            return Triple(RouteHealth.IDENTITY_MISMATCH, false, "同地址检测到陌生服务身份，已禁止发送已有凭据")
        }
        if (probe.health == RouteHealth.VERIFIED) {
            return Triple(RouteHealth.VERIFIED, true, "已验证 ${labelForKind(endpoint.kind)} (${probe.latencyMs}ms)")
        }
        return Triple(probe.health, false, probe.error ?: "线路未验证")
    }

    /**
     * Prevents automatic authenticated redirects to unknown hosts or downgraded HTTP origins.
     */
    fun isSafeAuthenticatedRedirect(originalUrl: String, redirectUrl: String): Boolean {
        val orig = parseOrigin(originalUrl) ?: return false
        val redir = parseOrigin(redirectUrl) ?: return false
        if (orig.first.equals("https", ignoreCase = true) && !redir.first.equals("https", ignoreCase = true)) {
            return false
        }
        return orig.second.equals(redir.second, ignoreCase = true) && orig.third == redir.third
    }

    fun computeBackoffMs(attempt: Int, baseMs: Long = 1000L, maxMs: Long = 30_000L): Long {
        val shift = attempt.coerceIn(0, 6)
        return (baseMs shl shift).coerceAtMost(maxMs)
    }

    fun labelForKind(kind: EndpointKind): String = when (kind) {
        EndpointKind.LAN -> "局域网"
        EndpointKind.TAILSCALE -> "Tailscale"
        EndpointKind.PUBLIC_HTTPS -> "公网 HTTPS"
    }

    private fun parseOrigin(url: String): Triple<String, String, Int>? {
        val idx = url.indexOf("://")
        if (idx <= 0) return null
        val scheme = url.substring(0, idx).lowercase()
        val rest = url.substring(idx + 3)
        val authority = rest.substringBefore('/').substringBefore('?').substringBefore('#')
        if (authority.isEmpty()) return null
        val host: String
        val port: Int
        if (authority.startsWith("[")) {
            val endBracket = authority.indexOf(']')
            if (endBracket < 0) return null
            host = authority.substring(0, endBracket + 1)
            val after = authority.substring(endBracket + 1)
            port = if (after.startsWith(":")) after.drop(1).toIntOrNull() ?: return null else defaultPort(scheme)
        } else {
            val colon = authority.lastIndexOf(':')
            if (colon > 0) {
                host = authority.substring(0, colon)
                port = authority.substring(colon + 1).toIntOrNull() ?: return null
            } else {
                host = authority
                port = defaultPort(scheme)
            }
        }
        return Triple(scheme, host, port)
    }

    private fun defaultPort(scheme: String): Int = if (scheme == "https") 443 else 80
}
