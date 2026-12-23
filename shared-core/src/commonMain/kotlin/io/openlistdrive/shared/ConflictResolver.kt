package io.openlistdrive.shared

import kotlinx.serialization.Serializable

@Serializable
enum class ConflictAction {
    KEEP_BOTH_WITH_CONFLICT_COPY,
    PREFER_REMOTE,
    PREFER_LOCAL,
    NO_CONFLICT
}

/**
 * Deterministic cross-platform sync conflict resolver (never silently overwrites local edits).
 */
object ConflictResolver {
    fun evaluate(
        localModifiedAfterSync: Boolean,
        remoteModifiedAfterSync: Boolean,
        preserveConflictCopies: Boolean = true
    ): ConflictAction = when {
        localModifiedAfterSync && remoteModifiedAfterSync ->
            if (preserveConflictCopies) ConflictAction.KEEP_BOTH_WITH_CONFLICT_COPY else ConflictAction.PREFER_REMOTE
        localModifiedAfterSync -> ConflictAction.PREFER_LOCAL
        remoteModifiedAfterSync -> ConflictAction.PREFER_REMOTE
        else -> ConflictAction.NO_CONFLICT
    }

    fun buildConflictCopyName(originalName: String, deviceLabel: String, timestampTag: String): String {
        val safeDevice = OpenListPath.sanitizeForNtfs(deviceLabel.ifBlank { "Device" })
        val dot = originalName.lastIndexOf('.')
        return if (dot > 0) {
            val stem = originalName.substring(0, dot)
            val ext = originalName.substring(dot)
            "$stem (conflict-$safeDevice-$timestampTag)$ext"
        } else {
            "$originalName (conflict-$safeDevice-$timestampTag)"
        }
    }
}
