package io.openlistdrive.shared

import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

data class JustifiedBox(
    val index: Int,
    val left: Double,
    val top: Double,
    val width: Double,
    val height: Double
)

data class JustifiedRow(
    val rowIndex: Int,
    val top: Double,
    val height: Double,
    val startIndex: Int,
    val boxes: List<JustifiedBox>
)

data class JustifiedLayoutResult(
    val containerHeight: Double,
    val rows: List<JustifiedRow>,
    val itemToRow: List<Int>
)

/**
 * Clean Kotlin Multiplatform port of Flickr's `justified-layout` (MIT License) algorithm.
 *
 * Groups mixed portrait / landscape / panorama photos into variable-count justified rows so:
 * - Portrait photos naturally pack more tiles per row without awkward vertical stretching.
 * - Landscape and panoramic photos get wider horizontal slots without extreme cropping.
 * - Every item maps deterministically to its `rowIndex` (`itemToRow`) for rock-solid date scrubbing & resize anchoring.
 */
object JustifiedPhotoLayout {
    fun compute(
        aspectRatios: List<Double>,
        containerWidth: Double,
        targetRowHeight: Double,
        spacing: Double = 3.0,
        maxRowHeightScale: Double = 1.35,
        minAspect: Double = 0.42,
        maxAspect: Double = 2.6
    ): JustifiedLayoutResult {
        if (aspectRatios.isEmpty() || containerWidth <= 1.0 || targetRowHeight <= 1.0) {
            return JustifiedLayoutResult(0.0, emptyList(), emptyList())
        }

        val rows = ArrayList<JustifiedRow>()
        val itemToRow = IntArray(aspectRatios.size)
        val maxRowHeight = targetRowHeight * maxRowHeightScale

        var currentIndices = ArrayList<Int>()
        var currentAspects = ArrayList<Double>()
        var sumAspect = 0.0
        var top = 0.0

        fun flushRow(isLastRow: Boolean) {
            if (currentIndices.isEmpty()) return
            val count = currentIndices.size
            val totalSpacing = max(0.0, (count - 1) * spacing)
            val usableWidth = max(1.0, containerWidth - totalSpacing)
            val naturalHeight = usableWidth / max(0.1, sumAspect)
            val rowHeight = if (isLastRow && naturalHeight > maxRowHeight) {
                targetRowHeight
            } else {
                min(naturalHeight, maxRowHeight)
            }
            val flooredHeight = max(1.0, floor(rowHeight))
            val rowIdx = rows.size
            val boxes = ArrayList<JustifiedBox>(count)
            var x = 0.0
            for (k in 0 until count) {
                val aspect = currentAspects[k]
                val nextX = if (!isLastRow && k == count - 1) {
                    usableWidth
                } else {
                    x + flooredHeight * aspect
                }
                val boxWidth = max(1.0, floor(nextX) - floor(x))
                val itemIdx = currentIndices[k]
                itemToRow[itemIdx] = rowIdx
                boxes.add(
                    JustifiedBox(
                        index = itemIdx,
                        left = floor(x) + k * spacing,
                        top = top,
                        width = boxWidth,
                        height = flooredHeight
                    )
                )
                x = nextX
            }
            rows.add(
                JustifiedRow(
                    rowIndex = rowIdx,
                    top = top,
                    height = flooredHeight,
                    startIndex = currentIndices.first(),
                    boxes = boxes
                )
            )
            top += flooredHeight + spacing
            currentIndices = ArrayList()
            currentAspects = ArrayList()
            sumAspect = 0.0
        }

        for (i in aspectRatios.indices) {
            val raw = aspectRatios[i]
            val aspect = if (raw.isFinite() && raw > 0.0) raw.coerceIn(minAspect, maxAspect) else 1.0
            currentIndices.add(i)
            currentAspects.add(aspect)
            sumAspect += aspect

            val totalSpacing = max(0.0, (currentIndices.size - 1) * spacing)
            val usableWidth = max(1.0, containerWidth - totalSpacing)
            val candidateHeight = usableWidth / sumAspect
            if (candidateHeight <= targetRowHeight) {
                flushRow(isLastRow = false)
            }
        }
        flushRow(isLastRow = true)

        val finalHeight = if (rows.isEmpty()) 0.0 else max(0.0, top - spacing)
        return JustifiedLayoutResult(
            containerHeight = finalHeight,
            rows = rows,
            itemToRow = itemToRow.toList()
        )
    }

    /**
     * Compact JSON representation (`{"h":...,"rows":[[count,height,w0,w1,...],...]}`) for zero-overhead C-ABI crossing.
     */
    fun computeCompactJson(
        aspectsCsv: String,
        containerWidth: Double,
        targetRowHeight: Double,
        spacing: Double = 3.0
    ): String {
        val aspects = if (aspectsCsv.isBlank()) {
            emptyList()
        } else {
            aspectsCsv.split(',').map { it.trim().toDoubleOrNull() ?: 1.0 }
        }
        val layout = compute(aspects, containerWidth, targetRowHeight, spacing)
        return buildString {
            append("{\"h\":").append(layout.containerHeight.toInt()).append(",\"rows\":[")
            layout.rows.forEachIndexed { rIdx, row ->
                if (rIdx > 0) append(',')
                append("{\"h\":").append(row.height.toInt()).append(",\"w\":[")
                row.boxes.forEachIndexed { bIdx, box ->
                    if (bIdx > 0) append(',')
                    append(box.width.toInt())
                }
                append("]}")
            }
            append("]}")
        }
    }
}
