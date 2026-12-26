// Floating Liquid Glass Pill Bottom Navigation Bar with spring-animated sliding jelly indicator
// Ported & adapted from user's NeoPlayer 1.7.3 (`live.alist.mpv.ui.components.glass.GlassPillNavigationBarKt`
// & `GlassNavJellyMotion.java`).

package io.openlistdrive.mobile

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.abs
import kotlin.math.roundToInt

@Composable
internal fun GlassPillNavigationBar(
    tabs: List<Triple<Int, String, ImageVector>>,
    selectedTab: Int,
    onTabSelected: (Int) -> Unit,
    modifier: Modifier = Modifier
) {
    if (tabs.isEmpty()) return
    val isDark = isSystemInDarkTheme()
    val density = LocalDensity.current
    val selectedIdx = tabs.indexOfFirst { it.first == selectedTab }.coerceAtLeast(0)

    var barWidthPx by remember { mutableIntStateOf(0) }
    var dragIndex by remember { mutableStateOf<Float?>(null) }

    val targetPos = dragIndex ?: selectedIdx.toFloat()
    // NeoPlayer GlassNavJellyMotion spring constants (responsive slide + subtle jelly bounce)
    val animatedPos by animateFloatAsState(
        targetValue = targetPos,
        animationSpec = spring(dampingRatio = 0.72f, stiffness = 460f),
        label = "glassPillPos"
    )
    val velocityApprox = abs(animatedPos - targetPos).coerceIn(0f, 1.4f)
    val jellyScaleX by animateFloatAsState(
        targetValue = 1f + (velocityApprox * 0.16f).coerceAtMost(0.20f),
        animationSpec = spring(dampingRatio = 0.60f, stiffness = 260f),
        label = "glassJellyX"
    )
    val jellyScaleY by animateFloatAsState(
        targetValue = 1f - (velocityApprox * 0.06f).coerceAtMost(0.08f),
        animationSpec = spring(dampingRatio = 0.70f, stiffness = 260f),
        label = "glassJellyY"
    )

    val containerBg = if (isDark) Color(0xCC161B26) else Color(0xE8F6F8FC)
    val containerBorder = if (isDark) Color.White.copy(alpha = 0.16f) else Color.White.copy(alpha = 0.85f)
    val pillFill = if (isDark) Color.White.copy(alpha = 0.14f) else MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
    val pillBorder = if (isDark) Color.White.copy(alpha = 0.24f) else MaterialTheme.colorScheme.primary.copy(alpha = 0.26f)
    val accent = MaterialTheme.colorScheme.primary

    Box(
        modifier = modifier
            .fillMaxWidth()
            .navigationBarsPadding()
            .padding(horizontal = 12.dp, vertical = 10.dp),
        contentAlignment = Alignment.Center
    ) {
        Surface(
            shape = RoundedCornerShape(28.dp),
            color = containerBg,
            shadowElevation = 10.dp,
            border = BorderStroke(1.dp, containerBorder),
            modifier = Modifier
                .widthIn(max = 520.dp)
                .fillMaxWidth()
                .height(58.dp)
                .onSizeChanged { barWidthPx = it.width }
                .drawBehind {
                    val slotW = if (tabs.isNotEmpty()) size.width / tabs.size else size.width
                    val cx = (animatedPos + 0.5f) * slotW
                    drawCircle(
                        brush = Brush.radialGradient(
                            colors = listOf(accent.copy(alpha = 0.16f), Color.Transparent),
                            center = Offset(cx, size.height * 0.5f),
                            radius = slotW * 1.45f
                        ),
                        center = Offset(cx, size.height * 0.5f),
                        radius = slotW * 1.45f
                    )
                }
                .pointerInput(tabs.size, barWidthPx) {
                    if (barWidthPx <= 0) return@pointerInput
                    val slotW = barWidthPx.toFloat() / tabs.size
                    detectHorizontalDragGestures(
                        onDragStart = { offset ->
                            dragIndex = ((offset.x / slotW) - 0.5f).coerceIn(0f, (tabs.size - 1).toFloat())
                        },
                        onHorizontalDrag = { change, _ ->
                            change.consume()
                            dragIndex = ((change.position.x / slotW) - 0.5f).coerceIn(0f, (tabs.size - 1).toFloat())
                        },
                        onDragEnd = {
                            val idx = (dragIndex ?: selectedIdx.toFloat()).roundToInt().coerceIn(0, tabs.lastIndex)
                            dragIndex = null
                            onTabSelected(tabs[idx].first)
                        },
                        onDragCancel = { dragIndex = null }
                    )
                }
        ) {
            Box(Modifier.fillMaxSize().padding(horizontal = 4.dp, vertical = 5.dp)) {
                // Sliding Liquid Glass Active Indicator Pill (48dp tall inside 58dp bar)
                if (barWidthPx > 0) {
                    val innerWidthPx = (barWidthPx - with(density) { 8.dp.toPx() }).coerceAtLeast(1f)
                    val slotWidthPx = innerWidthPx / tabs.size
                    val slotWidthDp = with(density) { slotWidthPx.toDp() }
                    val offsetXPx = (animatedPos * slotWidthPx).roundToInt()

                    Surface(
                        shape = RoundedCornerShape(24.dp),
                        color = pillFill,
                        border = BorderStroke(0.75.dp, pillBorder),
                        modifier = Modifier
                            .offset { IntOffset(offsetXPx, 0) }
                            .width(slotWidthDp)
                            .fillMaxHeight()
                            .graphicsLayer {
                                scaleX = jellyScaleX
                                scaleY = jellyScaleY
                            }
                    ) {}
                }

                // Interactive Tab Items
                Row(
                    modifier = Modifier.fillMaxSize(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    tabs.forEach { (idx, title, icon) ->
                        val isSelected = idx == selectedTab
                        val tint by animateColorAsState(
                            targetValue = if (isSelected) accent else MaterialTheme.colorScheme.onSurfaceVariant,
                            label = "glassTabTint"
                        )
                        val iconScale by animateFloatAsState(
                            targetValue = if (isSelected) 1.12f else 0.96f,
                            animationSpec = spring(dampingRatio = Spring.DampingRatioMediumBouncy, stiffness = Spring.StiffnessMedium),
                            label = "glassTabScale"
                        )
                        Column(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxHeight()
                                .clip(RoundedCornerShape(24.dp))
                                .clickable(
                                    interactionSource = remember { MutableInteractionSource() },
                                    indication = null,
                                    onClick = { onTabSelected(idx) }
                                ),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.Center
                        ) {
                            Icon(
                                imageVector = icon,
                                contentDescription = title,
                                tint = tint,
                                modifier = Modifier
                                    .size(20.dp)
                                    .graphicsLayer {
                                        scaleX = iconScale
                                        scaleY = iconScale
                                    }
                            )
                            Text(
                                text = title,
                                color = tint,
                                fontSize = 10.sp,
                                lineHeight = 12.sp,
                                fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                                maxLines = 1,
                                overflow = TextOverflow.Clip
                            )
                        }
                    }
                }
            }
        }
    }
}
