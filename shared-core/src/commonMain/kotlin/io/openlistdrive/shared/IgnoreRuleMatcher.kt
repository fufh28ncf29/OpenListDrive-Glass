package io.openlistdrive.shared

/**
 * Unified ignore-pattern matcher shared across macOS, Windows, iOS, and Android sync/scan pipelines.
 */
object IgnoreRuleMatcher {
    val defaultPatterns: List<String> = listOf(
        ".DS_Store",
        "Thumbs.db",
        "desktop.ini",
        "*.tmp",
        "*.part",
        "*.crdownload",
        "*.openlistdrive.tmp",
        "~$*",
        ".Spotlight-V100",
        ".Trashes",
        "@eaDir",
        "#recycle"
    )

    fun shouldIgnore(relativePath: String, patterns: List<String> = defaultPatterns): Boolean {
        val norm = relativePath.replace('\\', '/').trim('/')
        if (norm.isEmpty()) return false
        val segments = norm.split('/')
        for (rawPattern in patterns) {
            val pattern = rawPattern.trim()
            if (pattern.isEmpty() || pattern.startsWith("#")) continue
            if (globMatch(norm, pattern)) return true
            for (seg in segments) {
                if (globMatch(seg, pattern)) return true
            }
        }
        return false
    }

    private fun globMatch(text: String, pattern: String): Boolean {
        val t = text.lowercase()
        val p = pattern.lowercase()
        var ti = 0
        var pi = 0
        var starIdx = -1
        var matchIdx = 0
        while (ti < t.length) {
            when {
                pi < p.length && (p[pi] == '?' || p[pi] == t[ti]) -> {
                    ti++
                    pi++
                }
                pi < p.length && p[pi] == '*' -> {
                    starIdx = pi
                    matchIdx = ti
                    pi++
                }
                starIdx != -1 -> {
                    pi = starIdx + 1
                    matchIdx++
                    ti = matchIdx
                }
                else -> return false
            }
        }
        while (pi < p.length && p[pi] == '*') pi++
        return pi == p.length
    }
}
