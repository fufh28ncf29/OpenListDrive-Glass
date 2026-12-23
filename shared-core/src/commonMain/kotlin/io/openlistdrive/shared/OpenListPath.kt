package io.openlistdrive.shared

/**
 * Single source of truth for OpenList POSIX path normalization, joining, parent/basename extraction,
 * and cross-platform Windows NTFS filename sanitization.
 */
object OpenListPath {
    private val windowsForbidden = setOf('<', '>', ':', '"', '/', '\\', '|', '?', '*')
    private val windowsReservedNames = setOf(
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
    )

    fun normalize(raw: String?): String {
        if (raw.isNullOrBlank()) return "/"
        val replaced = raw.trim().replace('\\', '/')
        val segments = mutableListOf<String>()
        for (part in replaced.split('/')) {
            when (part) {
                "", "." -> continue
                ".." -> if (segments.isNotEmpty()) segments.removeAt(segments.lastIndex)
                else -> segments.add(part)
            }
        }
        return if (segments.isEmpty()) "/" else "/" + segments.joinToString("/")
    }

    fun parent(path: String): String {
        val norm = normalize(path)
        if (norm == "/") return "/"
        val idx = norm.lastIndexOf('/')
        return if (idx <= 0) "/" else norm.substring(0, idx)
    }

    fun basename(path: String): String {
        val norm = normalize(path)
        if (norm == "/") return ""
        val idx = norm.lastIndexOf('/')
        return if (idx < 0) norm else norm.substring(idx + 1)
    }

    fun extension(path: String): String {
        val base = basename(path)
        val dot = base.lastIndexOf('.')
        return if (dot > 0 && dot < base.length - 1) base.substring(dot + 1).lowercase() else ""
    }

    fun join(base: String, child: String): String {
        val b = normalize(base)
        val c = child.trim().replace('\\', '/').trimStart('/')
        if (c.isEmpty()) return b
        return if (b == "/") normalize("/$c") else normalize("$b/$c")
    }

    fun relativePath(fullPath: String, rootPath: String): String? {
        val normFull = normalize(fullPath)
        val normRoot = normalize(rootPath)
        if (normRoot == "/") return normFull.trimStart('/')
        if (normFull == normRoot) return ""
        val prefix = "$normRoot/"
        return if (normFull.startsWith(prefix)) normFull.substring(prefix.length) else null
    }

    fun sanitizeForNtfs(name: String): String {
        val cleaned = buildString(name.length) {
            for (ch in name) {
                if (ch in windowsForbidden || ch.code < 0x20) append('_') else append(ch)
            }
        }.trim().trimEnd('.', ' ')
        if (cleaned.isEmpty()) return "_"
        val stem = cleaned.substringBefore('.').uppercase()
        return if (stem in windowsReservedNames) "_$cleaned" else cleaned
    }
}
