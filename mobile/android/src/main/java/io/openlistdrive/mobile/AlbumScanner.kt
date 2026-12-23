package io.openlistdrive.mobile

import kotlinx.coroutines.*
import java.io.IOException

internal fun nextAlbumPage(page: Int, received: Int, number: Int, reported: Int): Int {
    if (number == 0) {
        check(reported <= received) { "目录页缺失" }
        return 0
    }
    // Servers may cap a page at fewer than the requested 100 items.
    if (reported > 0 && received + number >= reported) return 0
    // A missing count cannot establish that a short page was the last.
    return page + 1
}

internal class AlbumScanner(
    private val index: LocalIndex,
    private val request: suspend (ScanJob) -> Batch
) {
    suspend fun scan(scrolling: () -> Boolean, update: () -> Unit) {
        var last = System.nanoTime()
        var steps = 0
        var faults = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            val job = withContext(Dispatchers.IO) { index.next() } ?: break
            val batch = try {
                var attempt = 0
                var result: Batch? = null
                while (result == null) {
                    try { result = request(job) }
                    catch (e: IOException) {
                        currentCoroutineContext().ensureActive()
                        if (attempt++ >= 2) throw e
                        delay(750L * attempt)
                    }
                }
                result
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                faults++
                Diagnostics.warn("Album", "dir=${job.id.take(8)} page=${job.page} error=${e.javaClass.simpleName}")
                // A transient network failure must leave the same page pending.
                if (e is IOException) { update(); throw e }
                null
            }
            withContext(Dispatchers.IO) { index.accept(job, batch) }
            steps++
            if (steps == 1 || steps % 24 == 0 || System.nanoTime() - last > 2_000_000_000L) {
                Diagnostics.info("Album", "read=$steps failed=$faults lastPage=${job.page}")
                update()
                last = System.nanoTime()
            }
            delay(if (scrolling()) 280L else 30L)
        }
        withContext(Dispatchers.IO) { index.finish() }
        Diagnostics.info("Album", "queue drained read=$steps failed=$faults")
    }
}

internal fun dateGroups(days: List<DayGroup>, period: Int): List<DayGroup> {
    if (period == 0) return days
    val groups = ArrayList<DayGroup>()
    for (day in days) {
        val label = day.date.take(if (period == 1) 7 else 4)
        val last = groups.lastOrNull()
        if (last != null && last.date == label) groups[groups.lastIndex] = last.copy(count=last.count + day.count)
        else groups.add(day.copy(date=label))
    }
    return groups
}

// A row has a single height, with width allocated in proportion to oriented thumbnails.
// Keep a sparse last row from magnifying a single portrait to screen height.
internal fun photoRowHeight(width: Float, density: Int, ratios: List<Float>): Float {
    val fitted = (width - 2f * (ratios.size - 1)) / ratios.sum().coerceAtLeast(0.1f)
    return if (ratios.size == density) fitted else minOf(fitted, width / density * 1.28f)
}

// Expand the refresh interval for large libraries. Completion/pause always
// publishes a full snapshot, regardless of how many pages have changed.
internal fun shouldRefreshTimeline(snapshotPage: Int, page: Int, count: Int): Boolean =
    page < snapshotPage || page - snapshotPage >= (count / 400).coerceIn(1, 200)
