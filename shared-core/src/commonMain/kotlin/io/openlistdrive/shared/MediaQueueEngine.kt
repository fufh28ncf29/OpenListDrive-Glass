package io.openlistdrive.shared

import kotlin.math.abs

/**
 * Platform-agnostic reference to a media file hosted on an OpenList site.
 * Never carries short-lived tokens or signed URLs; playback engines resolve stream URLs lazily.
 */
data class MediaRef(
    val siteId: String,
    val path: String,
    val size: Long = 0L,
    val modifiedEpochSec: Long = 0L,
    val name: String = ""
) {
    val normalizedPath: String get() = OpenListPath.normalize(path)
    val identityKey: String get() = "$siteId|$normalizedPath"
    val displayTitle: String
        get() {
            val base = name.ifBlank { OpenListPath.basename(normalizedPath) }
            val dot = base.lastIndexOf('.')
            return if (dot > 0) base.substring(0, dot) else base
        }
}

data class QueueEntry(
    val entryId: String,
    val ref: MediaRef,
    val title: String = ref.displayTitle,
    val subtitle: String = OpenListPath.parent(ref.normalizedPath),
    val sourcePage: Int = 1,
    val isManualDuplicate: Boolean = false
)

enum class RepeatMode {
    OFF,
    ALL,
    ONE
}

data class AudioQueueState(
    val entries: List<QueueEntry> = emptyList(),
    val currentEntryId: String? = null,
    val isPlaying: Boolean = false,
    val shuffleEnabled: Boolean = false,
    val repeatMode: RepeatMode = RepeatMode.OFF,
    val generation: Long = 0L,
    val folderSiteId: String? = null,
    val folderPath: String? = null,
    val loadedPages: Set<Int> = emptySet(),
    val shuffleOrder: List<String> = emptyList(),
    val restartRequested: Boolean = false
) {
    val currentEntry: QueueEntry?
        get() = currentEntryId?.let { id -> entries.firstOrNull { it.entryId == id } }

    val currentIndex: Int
        get() = currentEntryId?.let { id -> entries.indexOfFirst { it.entryId == id } } ?: -1

    val activeOrder: List<String>
        get() = if (shuffleEnabled && shuffleOrder.isNotEmpty()) shuffleOrder else entries.map { it.entryId }
}

/**
 * Pure deterministic reducer for continuous folder audio playback across macOS, Windows, iOS, and Android.
 *
 * Guarantees:
 * 1. Clicking song #N in a folder snapshots that folder's audio sequence and keeps playing when leaving the folder.
 * 2. Appending additional pages (even out-of-order, e.g., page 3 before page 2) NEVER reorders or interrupts the current song.
 * 3. Manual duplicate enqueues receive distinct entryIds and are preserved.
 * 4. Every track transition increments `generation` so stale async callbacks are rejected cleanly.
 */
object AudioQueueReducer {
    private val audioExtensions: Set<String> = setOf(
        "mp3", "flac", "m4a", "aac", "wav", "ogg", "opus",
        "alac", "wma", "aiff", "aif", "ape", "dsf", "dff", "mka"
    )

    fun isAudioFileName(name: String): Boolean {
        val ext = OpenListPath.extension(name)
        return ext.isNotEmpty() && audioExtensions.contains(ext)
    }

    fun startFromFolder(
        siteId: String,
        folderPath: String,
        items: List<MediaRef>,
        startPath: String,
        previousGeneration: Long = 0L,
        repeatMode: RepeatMode = RepeatMode.OFF,
        shuffleEnabled: Boolean = false,
        shuffleSeed: Long = 42L,
        page: Int = 1
    ): AudioQueueState {
        val normFolder = OpenListPath.normalize(folderPath)
        val normStart = OpenListPath.normalize(startPath)
        val seen = LinkedHashSet<String>()
        val entries = ArrayList<QueueEntry>(items.size)
        var seq = 0
        for (item in items) {
            val fileName = item.name.ifBlank { OpenListPath.basename(item.normalizedPath) }
            if (!isAudioFileName(fileName)) continue
            if (!seen.add(item.identityKey)) continue
            seq++
            entries.add(
                QueueEntry(
                    entryId = "f_${previousGeneration + 1}_$seq",
                    ref = item.copy(path = item.normalizedPath, name = fileName),
                    sourcePage = page
                )
            )
        }
        val selected = entries.firstOrNull { it.ref.normalizedPath == normStart } ?: entries.firstOrNull()
        val nextGen = previousGeneration + 1L
        val base = AudioQueueState(
            entries = entries,
            currentEntryId = selected?.entryId,
            isPlaying = selected != null,
            shuffleEnabled = shuffleEnabled,
            repeatMode = repeatMode,
            generation = nextGen,
            folderSiteId = siteId,
            folderPath = normFolder,
            loadedPages = setOf(page),
            restartRequested = false
        )
        return if (shuffleEnabled && selected != null) {
            base.copy(shuffleOrder = buildShuffleOrder(entries.map { it.entryId }, selected.entryId, shuffleSeed))
        } else {
            base
        }
    }

    /**
     * Appends songs discovered from subsequent OpenList directory pages without disturbing the active track.
     */
    fun appendFolderPage(
        state: AudioQueueState,
        siteId: String,
        folderPath: String,
        page: Int,
        items: List<MediaRef>
    ): AudioQueueState {
        val normFolder = OpenListPath.normalize(folderPath)
        if (state.folderSiteId != siteId || state.folderPath != normFolder) return state
        if (state.loadedPages.contains(page)) return state

        val existingFolderKeys = state.entries
            .asSequence()
            .filter { !it.isManualDuplicate }
            .map { it.ref.identityKey }
            .toHashSet()

        val additions = ArrayList<QueueEntry>()
        var seq = state.entries.size
        for (item in items) {
            val fileName = item.name.ifBlank { OpenListPath.basename(item.normalizedPath) }
            if (!isAudioFileName(fileName)) continue
            val normRef = item.copy(path = item.normalizedPath, name = fileName)
            if (!existingFolderKeys.add(normRef.identityKey)) continue
            seq++
            additions.add(
                QueueEntry(
                    entryId = "p_${state.generation}_${page}_$seq",
                    ref = normRef,
                    sourcePage = page
                )
            )
        }
        if (additions.isEmpty()) {
            return state.copy(loadedPages = state.loadedPages + page)
        }
        val nextEntries = state.entries + additions
        val nextShuffle = if (state.shuffleEnabled) {
            state.shuffleOrder + additions.map { it.entryId }
        } else {
            state.shuffleOrder
        }
        return state.copy(
            entries = nextEntries,
            loadedPages = state.loadedPages + page,
            shuffleOrder = nextShuffle,
            restartRequested = false
        )
    }

    fun enqueueManual(state: AudioQueueState, item: MediaRef): AudioQueueState {
        val fileName = item.name.ifBlank { OpenListPath.basename(item.normalizedPath) }
        val entry = QueueEntry(
            entryId = "m_${state.generation}_${state.entries.size + 1}",
            ref = item.copy(path = item.normalizedPath, name = fileName),
            sourcePage = 0,
            isManualDuplicate = true
        )
        val nextEntries = state.entries + entry
        val nextShuffle = if (state.shuffleEnabled) state.shuffleOrder + entry.entryId else state.shuffleOrder
        return if (state.currentEntryId == null) {
            state.copy(
                entries = nextEntries,
                currentEntryId = entry.entryId,
                isPlaying = true,
                generation = state.generation + 1L,
                shuffleOrder = nextShuffle,
                restartRequested = false
            )
        } else {
            state.copy(entries = nextEntries, shuffleOrder = nextShuffle, restartRequested = false)
        }
    }

    fun selectEntry(state: AudioQueueState, entryId: String): AudioQueueState {
        if (state.entries.none { it.entryId == entryId }) return state
        return state.copy(
            currentEntryId = entryId,
            isPlaying = true,
            generation = state.generation + 1L,
            restartRequested = false
        )
    }

    fun next(state: AudioQueueState, userInitiated: Boolean): AudioQueueState {
        val order = state.activeOrder
        if (order.isEmpty()) return state.copy(isPlaying = false, restartRequested = false)

        if (!userInitiated && state.repeatMode == RepeatMode.ONE && state.currentEntryId != null) {
            return state.copy(
                isPlaying = true,
                generation = state.generation + 1L,
                restartRequested = true
            )
        }

        val idx = state.currentEntryId?.let { order.indexOf(it) } ?: -1
        val nextIdx = idx + 1
        if (nextIdx < order.size) {
            return state.copy(
                currentEntryId = order[nextIdx],
                isPlaying = true,
                generation = state.generation + 1L,
                restartRequested = false
            )
        }

        return if (state.repeatMode == RepeatMode.ALL || (userInitiated && state.repeatMode == RepeatMode.ONE)) {
            state.copy(
                currentEntryId = order.first(),
                isPlaying = true,
                generation = state.generation + 1L,
                restartRequested = false
            )
        } else {
            state.copy(isPlaying = false, restartRequested = false)
        }
    }

    fun previous(state: AudioQueueState, positionMs: Long): AudioQueueState {
        val order = state.activeOrder
        if (order.isEmpty()) return state.copy(isPlaying = false, restartRequested = false)
        if (positionMs > 3_000L && state.currentEntryId != null) {
            return state.copy(isPlaying = true, restartRequested = true)
        }
        val idx = state.currentEntryId?.let { order.indexOf(it) } ?: 0
        val prevIdx = when {
            idx > 0 -> idx - 1
            state.repeatMode == RepeatMode.ALL -> order.lastIndex
            else -> 0
        }
        return state.copy(
            currentEntryId = order[prevIdx],
            isPlaying = true,
            generation = state.generation + 1L,
            restartRequested = prevIdx == idx
        )
    }

    fun togglePlayPause(state: AudioQueueState): AudioQueueState {
        if (state.currentEntryId == null) return state
        return state.copy(isPlaying = !state.isPlaying, restartRequested = false)
    }

    fun cycleRepeat(state: AudioQueueState): AudioQueueState {
        val nextMode = when (state.repeatMode) {
            RepeatMode.OFF -> RepeatMode.ALL
            RepeatMode.ALL -> RepeatMode.ONE
            RepeatMode.ONE -> RepeatMode.OFF
        }
        return state.copy(repeatMode = nextMode, restartRequested = false)
    }

    fun toggleShuffle(state: AudioQueueState, seed: Long = 42L): AudioQueueState {
        val enabled = !state.shuffleEnabled
        val order = if (enabled) {
            buildShuffleOrder(state.entries.map { it.entryId }, state.currentEntryId, seed)
        } else {
            emptyList()
        }
        return state.copy(shuffleEnabled = enabled, shuffleOrder = order, restartRequested = false)
    }

    fun removeEntry(state: AudioQueueState, entryId: String): AudioQueueState {
        val remaining = state.entries.filterNot { it.entryId == entryId }
        val remainingShuffle = state.shuffleOrder.filterNot { it == entryId }
        if (state.currentEntryId != entryId) {
            return state.copy(entries = remaining, shuffleOrder = remainingShuffle, restartRequested = false)
        }
        val nextId = remaining.firstOrNull()?.entryId
        return state.copy(
            entries = remaining,
            currentEntryId = nextId,
            isPlaying = nextId != null && state.isPlaying,
            generation = state.generation + 1L,
            shuffleOrder = remainingShuffle,
            restartRequested = false
        )
    }

    fun acceptPlayerEvent(state: AudioQueueState, eventGeneration: Long): Boolean =
        eventGeneration == state.generation

    private fun buildShuffleOrder(ids: List<String>, currentId: String?, seed: Long): List<String> {
        val pool = ids.filter { it != currentId }.toMutableList()
        var s = seed xor 0x5DEECE66DL
        for (i in pool.lastIndex downTo 1) {
            s = (s * 6364136223846793005L + 1442695040888963407L)
            val j = (abs(s) % (i + 1).toLong()).toInt()
            val tmp = pool[i]
            pool[i] = pool[j]
            pool[j] = tmp
        }
        return if (currentId != null && ids.contains(currentId)) listOf(currentId) + pool else pool
    }
}
