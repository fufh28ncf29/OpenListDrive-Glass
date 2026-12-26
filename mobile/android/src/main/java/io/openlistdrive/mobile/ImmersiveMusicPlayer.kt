/*
 * Immersive Music Player & MiniPlayer for OpenList Drive Glass (Android)
 * Ported & adapted from OuterTune Project (https://github.com/OuterTune/OuterTune — Player.kt, MiniPlayer.kt, Lyrics.kt, Thumbnail.kt)
 * SPDX-License-Identifier: GPL-3.0-or-later (attribution retained per upstream OuterTune / InnerTune)
 */

package io.openlistdrive.mobile

import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.basicMarquee
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.QueueMusic
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import io.openlistdrive.shared.RepeatMode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlin.math.abs

private val FALLBACK_PALETTES = listOf(
    listOf(Color(0xFF1D3557), Color(0xFF457B9D), Color(0xFF0E1420)),
    listOf(Color(0xFF4A1942), Color(0xFF893168), Color(0xFF120C18)),
    listOf(Color(0xFF1B4332), Color(0xFF2D6A4F), Color(0xFF0B1612)),
    listOf(Color(0xFF5C2018), Color(0xFFBC4749), Color(0xFF190E0E)),
    listOf(Color(0xFF2B2D42), Color(0xFF4F5D75), Color(0xFF0F111A)),
    listOf(Color(0xFF3C1642), Color(0xFF086375), Color(0xFF0B131B))
)

private fun fallbackPaletteFor(seed: String): List<Color> =
    FALLBACK_PALETTES[abs(seed.hashCode()) % FALLBACK_PALETTES.size]

/** Fast adaptive 2-tone color extraction from album art (OuterTune extractGradientColors style, zero extra deps). */
private suspend fun extractAdaptiveGradient(bmp: Bitmap?, seed: String): List<Color> = withContext(Dispatchers.Default) {
    if (bmp == null) return@withContext fallbackPaletteFor(seed)
    runCatching {
        val scaled = Bitmap.createScaledBitmap(bmp, 16, 16, true)
        var rTop = 0L; var gTop = 0L; var bTop = 0L; var cTop = 0
        var rBot = 0L; var gBot = 0L; var bBot = 0L; var cBot = 0
        for (y in 0 until 16) {
            for (x in 0 until 16) {
                val px = scaled.getPixel(x, y)
                val r = (px shr 16) and 0xFF
                val g = (px shr 8) and 0xFF
                val b = px and 0xFF
                if (y < 8) { rTop += r; gTop += g; bTop += b; cTop++ }
                else { rBot += r; gBot += g; bBot += b; cBot++ }
            }
        }
        val top = Color(
            red = ((rTop / maxOf(1, cTop)) * 0.72f / 255f).coerceIn(0.06f, 0.75f),
            green = ((gTop / maxOf(1, cTop)) * 0.72f / 255f).coerceIn(0.06f, 0.75f),
            blue = ((bTop / maxOf(1, cTop)) * 0.72f / 255f).coerceIn(0.06f, 0.75f)
        )
        val mid = Color(
            red = ((rBot / maxOf(1, cBot)) * 0.55f / 255f).coerceIn(0.05f, 0.62f),
            green = ((gBot / maxOf(1, cBot)) * 0.55f / 255f).coerceIn(0.05f, 0.62f),
            blue = ((bBot / maxOf(1, cBot)) * 0.55f / 255f).coerceIn(0.05f, 0.62f)
        )
        listOf(top, mid, Color(0xFF0A0C12))
    }.getOrDefault(fallbackPaletteFor(seed))
}

/**
 * OuterTune-inspired Liquid Glass MiniPlayer with thin bottom progress bar,
 * real cover art, live lyric ticker, and tap-to-expand into the Full-Screen Immersive Player.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun AndroidLiquidGlassMiniPlayer(controller: AndroidAudioController, modifier: Modifier = Modifier) {
    val track = controller.queueState.currentEntry ?: return
    val isDark = isSystemInDarkTheme()
    val progress = if (controller.durationMs > 0L) {
        (controller.positionMs.toFloat() / controller.durationMs.toFloat()).coerceIn(0f, 1f)
    } else 0f
    val palette = remember(track.title) { fallbackPaletteFor(track.title) }

    Box(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 6.dp)
            .liquidGlassCard(isDark = isDark, cornerRadius = 20.dp)
            .clip(RoundedCornerShape(20.dp))
            .clickable { controller.showFullPlayer = true }
    ) {
        Column {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 10.dp, end = 4.dp, top = 8.dp, bottom = 6.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(Brush.linearGradient(palette)),
                    contentAlignment = Alignment.Center
                ) {
                    val bmp = controller.coverBitmap
                    if (bmp != null) {
                        Image(bmp.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                    } else {
                        Icon(Icons.Rounded.MusicNote, null, tint = Color.White, modifier = Modifier.size(22.dp))
                    }
                }
                Spacer(Modifier.width(10.dp))
                Column(Modifier.weight(1f)) {
                    Text(
                        text = track.title,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.Bold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.basicMarquee(iterations = Int.MAX_VALUE, initialDelayMillis = 2500)
                    )
                    val activeLine = controller.lyrics.getOrNull(controller.activeLyricIndex)?.text
                    Text(
                        text = activeLine ?: controller.currentArtist.ifBlank { track.subtitle },
                        style = MaterialTheme.typography.bodySmall,
                        color = if (activeLine != null) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                IconButton(onClick = { controller.togglePlayPause() }) {
                    Icon(
                        if (controller.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                        contentDescription = "播放/暂停"
                    )
                }
                IconButton(onClick = { controller.next(userInitiated = true) }) {
                    Icon(Icons.Rounded.SkipNext, contentDescription = "下一首")
                }
                IconButton(onClick = { controller.stopAndClose() }) {
                    Icon(Icons.Rounded.Close, contentDescription = "关闭", modifier = Modifier.size(18.dp))
                }
            }
            // OuterTune signature thin bottom progress line
            LinearProgressIndicator(
                progress = { progress },
                modifier = Modifier.fillMaxWidth().height(2.5.dp),
                color = MaterialTheme.colorScheme.primary,
                trackColor = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f)
            )
        }
    }

    if (controller.showFullPlayer) {
        OuterTuneFullScreenPlayerDialog(
            controller = controller,
            onDismiss = { controller.showFullPlayer = false }
        )
    }
}

/**
 * Full-Screen Edge-to-Edge Immersive Now Playing Experience
 * Directly ported from OuterTune `Player.kt`, `Thumbnail.kt`, and `Lyrics.kt`.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun OuterTuneFullScreenPlayerDialog(
    controller: AndroidAudioController,
    onDismiss: () -> Unit
) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false
        )
    ) {
        BackHandler(onBack = onDismiss)
        val track = controller.queueState.currentEntry
        if (track == null) {
            LaunchedEffect(Unit) { onDismiss() }
            return@Dialog
        }

        var showLyrics by remember { mutableStateOf(false) }
        var showQueueSheet by remember { mutableStateOf(false) }
        var gradientColors by remember(track.entryId) { mutableStateOf(fallbackPaletteFor(track.title)) }

        LaunchedEffect(track.entryId, controller.coverBitmap) {
            gradientColors = extractAdaptiveGradient(controller.coverBitmap, track.title)
        }

        BoxWithConstraints(
            modifier = Modifier
                .fillMaxSize()
                .background(Color(0xFF0A0C12))
        ) {
            val isWide = maxWidth >= 620.dp

            // 1. Dynamic Blurred Artwork + Adaptive Color Gradient Backdrop (OuterTune PlayerBackground)
            OuterTunePlayerBackdrop(
                coverBitmap = controller.coverBitmap,
                gradientColors = gradientColors,
                dimForLyrics = showLyrics || isWide
            )

            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .statusBarsPadding()
                    .navigationBarsPadding()
            ) {
                // 2. Immersive Top Bar
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    IconButton(onClick = onDismiss) {
                        Icon(
                            Icons.Rounded.KeyboardArrowDown,
                            contentDescription = "收起播放器",
                            tint = Color.White,
                            modifier = Modifier.size(30.dp)
                        )
                    }
                    Column(
                        modifier = Modifier.weight(1f),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        Text(
                            text = "正在播放",
                            style = MaterialTheme.typography.labelMedium,
                            color = Color.White.copy(alpha = 0.72f),
                            fontWeight = FontWeight.Medium
                        )
                        if (controller.lyricSourceLabel.isNotBlank()) {
                            Text(
                                text = controller.lyricSourceLabel,
                                style = MaterialTheme.typography.labelSmall,
                                color = Color.White.copy(alpha = 0.55f),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                    IconButton(onClick = { showQueueSheet = true }) {
                        Icon(
                            Icons.AutoMirrored.Rounded.QueueMusic,
                            contentDescription = "播放队列",
                            tint = Color.White
                        )
                    }
                }

                // 3. Adaptive Body: Foldable/Landscape Split-Pane vs Portrait Stage
                if (isWide) {
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth()
                            .padding(horizontal = 24.dp, vertical = 8.dp),
                        horizontalArrangement = Arrangement.spacedBy(28.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(
                            modifier = Modifier.weight(0.95f),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.Center
                        ) {
                            OuterTuneArtworkCard(
                                coverBitmap = controller.coverBitmap,
                                title = track.title,
                                isPlaying = controller.isPlaying,
                                gradientColors = gradientColors,
                                modifier = Modifier
                                    .fillMaxWidth(0.76f)
                                    .widthIn(max = 300.dp)
                                    .aspectRatio(1f),
                                onClick = { controller.togglePlayPause() }
                            )
                            Spacer(Modifier.height(18.dp))
                            OuterTuneControlsSection(
                                controller = controller,
                                showLyrics = true,
                                onToggleLyrics = {},
                                onOpenQueue = { showQueueSheet = true },
                                showLyricsToggle = false
                            )
                        }
                        Box(modifier = Modifier.weight(1.1f).fillMaxHeight()) {
                            OuterTuneSyncedLyricsView(controller = controller)
                        }
                    }
                } else {
                    Column(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth(),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        // Artwork <-> Full-Screen Synced Lyrics Crossfade Stage
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth()
                                .padding(horizontal = if (showLyrics) 0.dp else 28.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            AnimatedContent(
                                targetState = showLyrics,
                                transitionSpec = { fadeIn(tween(260)).togetherWith(fadeOut(tween(200))) },
                                label = "artwork_lyrics_swap"
                            ) { lyricsVisible ->
                                if (lyricsVisible) {
                                    OuterTuneSyncedLyricsView(controller = controller)
                                } else {
                                    OuterTuneArtworkCard(
                                        coverBitmap = controller.coverBitmap,
                                        title = track.title,
                                        isPlaying = controller.isPlaying,
                                        gradientColors = gradientColors,
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .widthIn(max = 360.dp)
                                            .aspectRatio(1f),
                                        onClick = { showLyrics = true }
                                    )
                                }
                            }
                        }

                        // Controls Footer
                        OuterTuneControlsSection(
                            controller = controller,
                            showLyrics = showLyrics,
                            onToggleLyrics = { showLyrics = !showLyrics },
                            onOpenQueue = { showQueueSheet = true },
                            showLyricsToggle = true,
                            modifier = Modifier.padding(bottom = 18.dp)
                        )
                    }
                }
            }

            // 4. Up-Next Queue Sheet
            if (showQueueSheet) {
                ModalBottomSheet(
                    onDismissRequest = { showQueueSheet = false },
                    containerColor = Color(0xFF141824),
                    contentColor = Color.White
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 18.dp)
                            .padding(bottom = 24.dp)
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(bottom = 12.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                "播放队列 (${controller.queueState.entries.size})",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                modifier = Modifier.weight(1f)
                            )
                            Text(
                                "${(controller.queueState.currentIndex + 1).coerceAtLeast(1)} / ${controller.queueState.entries.size}",
                                style = MaterialTheme.typography.labelMedium,
                                color = Color.White.copy(alpha = 0.65f)
                            )
                        }
                        LazyColumn(modifier = Modifier.heightIn(max = 380.dp)) {
                            items(controller.queueState.entries, key = { it.entryId }) { item ->
                                val isCurrent = item.entryId == controller.queueState.currentEntryId
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(if (isCurrent) Color.White.copy(alpha = 0.14f) else Color.Transparent)
                                        .clickable { controller.selectEntry(item.entryId) }
                                        .padding(horizontal = 12.dp, vertical = 11.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Icon(
                                        if (isCurrent) Icons.Rounded.GraphicEq else Icons.Rounded.MusicNote,
                                        contentDescription = null,
                                        tint = if (isCurrent) Color(0xFF60A5FA) else Color.White.copy(alpha = 0.55f),
                                        modifier = Modifier.size(20.dp)
                                    )
                                    Spacer(Modifier.width(12.dp))
                                    Column(Modifier.weight(1f)) {
                                        Text(
                                            item.title,
                                            color = if (isCurrent) Color(0xFF93C5FD) else Color.White,
                                            fontWeight = if (isCurrent) FontWeight.Bold else FontWeight.Normal,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                        Text(
                                            item.subtitle,
                                            style = MaterialTheme.typography.labelSmall,
                                            color = Color.White.copy(alpha = 0.5f),
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun OuterTunePlayerBackdrop(
    coverBitmap: Bitmap?,
    gradientColors: List<Color>,
    dimForLyrics: Boolean
) {
    Box(Modifier.fillMaxSize()) {
        // Blurred zoomed artwork layer (OuterTune BLUR style)
        AnimatedContent(
            targetState = coverBitmap,
            transitionSpec = { fadeIn(tween(800)).togetherWith(fadeOut(tween(800))) },
            label = "blur_bg"
        ) { bmp ->
            if (bmp != null) {
                Image(
                    bitmap = bmp.asImageBitmap(),
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .fillMaxSize()
                        .blur(90.dp)
                        .alpha(0.55f)
                )
            }
        }
        // Adaptive luminous gradient mesh layer (OuterTune GRADIENT style)
        AnimatedContent(
            targetState = gradientColors,
            transitionSpec = { fadeIn(tween(800)).togetherWith(fadeOut(tween(800))) },
            label = "grad_bg"
        ) { colors ->
            Box(
                Modifier
                    .fillMaxSize()
                    .background(Brush.verticalGradient(colors))
                    .alpha(if (coverBitmap != null) 0.72f else 0.96f)
            )
        }
        // Extra contrast scrim when lyrics are visible so text stays crisp
        Box(
            Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = if (dimForLyrics) 0.34f else 0.16f))
        )
    }
}

@Composable
private fun OuterTuneArtworkCard(
    coverBitmap: Bitmap?,
    title: String,
    isPlaying: Boolean,
    gradientColors: List<Color>,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    val scale by animateFloatAsState(
        targetValue = if (isPlaying) 1.0f else 0.88f,
        animationSpec = spring(dampingRatio = 0.72f, stiffness = 280f),
        label = "art_scale"
    )
    Box(
        modifier = modifier
            .graphicsLayer { scaleX = scale; scaleY = scale }
            .shadow(elevation = 28.dp, shape = RoundedCornerShape(22.dp), ambientColor = Color.Black, spotColor = Color.Black)
            .clip(RoundedCornerShape(22.dp))
            .background(Brush.linearGradient(gradientColors))
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        if (coverBitmap != null) {
            Image(
                bitmap = coverBitmap.asImageBitmap(),
                contentDescription = title,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        } else {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Icon(
                    Icons.Rounded.Album,
                    contentDescription = null,
                    tint = Color.White.copy(alpha = 0.78f),
                    modifier = Modifier.size(96.dp)
                )
                Text(
                    "轻触切换同步歌词",
                    style = MaterialTheme.typography.labelSmall,
                    color = Color.White.copy(alpha = 0.55f)
                )
            }
        }
    }
}

/**
 * OuterTune Centered Auto-Scrolling Bilingual Synchronized Lyrics
 * Directly ported from OuterTune `Lyrics.kt` (fadingEdge + manual preview pause + tap-to-seek + haptics).
 */
@Composable
internal fun OuterTuneSyncedLyricsView(
    controller: AndroidAudioController,
    modifier: Modifier = Modifier
) {
    val haptic = LocalHapticFeedback.current
    val density = LocalDensity.current
    val listState = rememberLazyListState()
    var lastUserScrollMs by remember { mutableLongStateOf(0L) }

    // Resume auto-centering 4 seconds after user manually scrolls lyrics
    LaunchedEffect(lastUserScrollMs) {
        if (lastUserScrollMs != 0L) {
            delay(4000L)
            lastUserScrollMs = 0L
        }
    }

    LaunchedEffect(controller.activeLyricIndex, lastUserScrollMs, controller.lyrics.size) {
        val idx = controller.activeLyricIndex
        if (idx >= 0 && idx < controller.lyrics.size && lastUserScrollMs == 0L) {
            val offsetPx = with(density) { 28.dp.toPx().toInt() }
            runCatching { listState.animateScrollToItem(idx, offsetPx) }
        }
    }

    if (controller.lyrics.isEmpty()) {
        Box(modifier.fillMaxSize().padding(32.dp), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Icon(Icons.Rounded.Lyrics, null, tint = Color.White.copy(alpha = 0.45f), modifier = Modifier.size(48.dp))
                Text("暂无同步歌词", color = Color.White.copy(alpha = 0.8f), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                Text(
                    "自动优先读取同目录 .lrc，并自动从网易云/LRCLIB 获取双语同步歌词",
                    color = Color.White.copy(alpha = 0.52f),
                    style = MaterialTheme.typography.bodySmall,
                    textAlign = TextAlign.Center
                )
            }
        }
        return
    }

    BoxWithConstraints(modifier = modifier.fillMaxSize()) {
        val verticalPad = (maxHeight * 0.40f).coerceAtLeast(80.dp)
        LazyColumn(
            state = listState,
            contentPadding = PaddingValues(top = verticalPad, bottom = verticalPad),
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)
                .drawWithContent {
                    drawContent()
                    // OuterTune vertical fadingEdge top & bottom alpha mask
                    drawRect(
                        brush = Brush.verticalGradient(
                            0.0f to Color.Transparent,
                            0.14f to Color.Black,
                            0.86f to Color.Black,
                            1.0f to Color.Transparent
                        ),
                        blendMode = BlendMode.DstIn
                    )
                }
                .nestedScroll(remember {
                    object : NestedScrollConnection {
                        override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                            if (source == NestedScrollSource.UserInput) lastUserScrollMs = System.currentTimeMillis()
                            return Offset.Zero
                        }
                        override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                            lastUserScrollMs = System.currentTimeMillis()
                            return Velocity.Zero
                        }
                    }
                })
        ) {
            itemsIndexed(controller.lyrics, key = { idx, line -> "${idx}_${line.timeMs}" }) { idx, line ->
                val isActive = idx == controller.activeLyricIndex
                val lineAlpha by animateFloatAsState(if (isActive) 1f else 0.40f, tween(260), label = "lyric_alpha")
                val lineScale by animateFloatAsState(if (isActive) 1.04f else 0.96f, tween(260), label = "lyric_scale")

                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 24.dp, vertical = 10.dp)
                        .graphicsLayer {
                            alpha = lineAlpha
                            scaleX = lineScale
                            scaleY = lineScale
                        }
                        .clip(RoundedCornerShape(12.dp))
                        .clickable {
                            controller.seekTo(line.timeMs)
                            lastUserScrollMs = 0L
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        }
                        .padding(vertical = 4.dp)
                ) {
                    Text(
                        text = line.text,
                        color = Color.White,
                        fontSize = if (isActive) 22.sp else 18.sp,
                        lineHeight = if (isActive) 30.sp else 25.sp,
                        fontWeight = if (isActive) FontWeight.Bold else FontWeight.Medium,
                        textAlign = TextAlign.Center
                    )
                    if (!line.translation.isNullOrBlank()) {
                        Spacer(Modifier.height(4.dp))
                        Text(
                            text = line.translation!!,
                            color = if (isActive) Color(0xFFBFDBFE) else Color.White.copy(alpha = 0.72f),
                            fontSize = if (isActive) 15.sp else 13.sp,
                            fontWeight = FontWeight.Normal,
                            textAlign = TextAlign.Center
                        )
                    }
                }
            }
        }
    }
}

/**
 * OuterTune ControlsContent: Marquee Title/Artist + Favorite + Lyrics Toggle +
 * Smooth Non-Jitter Scrubber + Morphing Rounded Play/Pause Button (22dp playing <-> 36dp paused).
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun OuterTuneControlsSection(
    controller: AndroidAudioController,
    showLyrics: Boolean,
    onToggleLyrics: () -> Unit,
    onOpenQueue: () -> Unit,
    showLyricsToggle: Boolean,
    modifier: Modifier = Modifier
) {
    val track = controller.queueState.currentEntry ?: return
    val haptic = LocalHapticFeedback.current
    var dragPosMs by remember { mutableStateOf<Long?>(null) }
    val displayPos = dragPosMs ?: controller.positionMs
    val maxDur = controller.durationMs.coerceAtLeast(1L)

    // OuterTune iconic morphing play/pause button roundness
    val playPauseCorner by animateDpAsState(
        targetValue = if (controller.isPlaying) 22.dp else 36.dp,
        animationSpec = tween(220),
        label = "play_roundness"
    )

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 24.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        // Title + Artist + Favorite + Lyrics Pill
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column(Modifier.weight(1f)) {
                Text(
                    text = track.title,
                    style = MaterialTheme.typography.titleLarge,
                    color = Color.White,
                    fontWeight = FontWeight.Bold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.basicMarquee(iterations = Int.MAX_VALUE, initialDelayMillis = 2500)
                )
                Text(
                    text = controller.currentArtist.ifBlank { track.subtitle },
                    style = MaterialTheme.typography.bodyMedium,
                    color = Color.White.copy(alpha = 0.72f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            IconButton(onClick = {
                controller.toggleFavorite()
                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }) {
                Icon(
                    if (controller.isFavorite) Icons.Rounded.Favorite else Icons.Rounded.FavoriteBorder,
                    contentDescription = "收藏",
                    tint = if (controller.isFavorite) Color(0xFFFF375F) else Color.White.copy(alpha = 0.85f)
                )
            }
            if (showLyricsToggle) {
                IconButton(onClick = onToggleLyrics) {
                    Icon(
                        Icons.Rounded.Lyrics,
                        contentDescription = "切换歌词",
                        tint = if (showLyrics) Color(0xFF60A5FA) else Color.White.copy(alpha = 0.85f)
                    )
                }
            }
            IconButton(onClick = onOpenQueue) {
                Icon(
                    Icons.AutoMirrored.Rounded.QueueMusic,
                    contentDescription = "播放队列",
                    tint = Color.White.copy(alpha = 0.82f)
                )
            }
        }

        // Scrubber + Live Timestamps
        Column {
            Slider(
                value = displayPos.toFloat().coerceIn(0f, maxDur.toFloat()),
                onValueChange = { dragPosMs = it.toLong() },
                onValueChangeFinished = {
                    dragPosMs?.let { controller.seekTo(it) }
                    dragPosMs = null
                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                },
                valueRange = 0f..maxDur.toFloat(),
                colors = SliderDefaults.colors(
                    thumbColor = Color.White,
                    activeTrackColor = Color.White,
                    inactiveTrackColor = Color.White.copy(alpha = 0.24f)
                ),
                modifier = Modifier.fillMaxWidth()
            )
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(videoTime(displayPos), style = MaterialTheme.typography.labelSmall, color = Color.White.copy(alpha = 0.72f))
                Text(videoTime(controller.durationMs), style = MaterialTheme.typography.labelSmall, color = Color.White.copy(alpha = 0.72f))
            }
        }

        // 5-Button OuterTune Transport Row
        Row(
            modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceEvenly
        ) {
            IconButton(onClick = {
                controller.toggleShuffle()
                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }) {
                Icon(
                    Icons.Rounded.Shuffle,
                    contentDescription = "随机播放",
                    tint = if (controller.queueState.shuffleEnabled) Color(0xFF60A5FA) else Color.White.copy(alpha = 0.65f),
                    modifier = Modifier.size(24.dp)
                )
            }
            IconButton(onClick = {
                controller.previous()
                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }) {
                Icon(Icons.Rounded.SkipPrevious, "上一首", tint = Color.White, modifier = Modifier.size(36.dp))
            }
            Box(
                modifier = Modifier
                    .size(if (showLyrics && showLyricsToggle) 62.dp else 72.dp)
                    .animateContentSize()
                    .clip(RoundedCornerShape(playPauseCorner))
                    .background(Color.White)
                    .clickable {
                        controller.togglePlayPause()
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    },
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    if (controller.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                    contentDescription = "播放/暂停",
                    tint = Color(0xFF0E1420),
                    modifier = Modifier.size(38.dp)
                )
            }
            IconButton(onClick = {
                controller.next(userInitiated = true)
                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }) {
                Icon(Icons.Rounded.SkipNext, "下一首", tint = Color.White, modifier = Modifier.size(36.dp))
            }
            IconButton(onClick = {
                controller.cycleRepeat()
                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }) {
                Icon(
                    if (controller.queueState.repeatMode == RepeatMode.ONE) Icons.Rounded.RepeatOne else Icons.Rounded.Repeat,
                    contentDescription = "循环模式",
                    tint = if (controller.queueState.repeatMode == RepeatMode.OFF) Color.White.copy(alpha = 0.65f) else Color(0xFF60A5FA),
                    modifier = Modifier.size(24.dp)
                )
            }
        }
    }
}

/**
 * Embedded OuterTune Stage for Music Center Tab 3 ("✨ 歌词") so even without opening the dialog,
 * users get the full album-art + auto-scrolling bilingual lyrics + one-tap fullscreen expand!
 */
@Composable
internal fun OuterTuneEmbeddedMusicStage(controller: AndroidAudioController, modifier: Modifier = Modifier) {
    val cur = controller.queueState.currentEntry
    val palette = remember(cur?.title) { fallbackPaletteFor(cur?.title ?: "OpenList") }

    Box(
        modifier = modifier
            .fillMaxSize()
            .clip(RoundedCornerShape(22.dp))
            .background(Brush.verticalGradient(palette))
    ) {
        if (cur == null) {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Icon(Icons.Rounded.MusicNote, null, tint = Color.White.copy(alpha = 0.55f), modifier = Modifier.size(48.dp))
                Text("从「歌曲」点选一首歌开始播放", color = Color.White, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                Text("支持全屏 OuterTune 沉浸舞台、专辑动态背景与网易云/LRCLIB 同步双语歌词", color = Color.White.copy(alpha = 0.65f), style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center)
            }
        } else {
            Column(Modifier.fillMaxSize().padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Box(
                        Modifier.size(44.dp).clip(RoundedCornerShape(10.dp)).background(Color.White.copy(alpha = 0.14f)),
                        contentAlignment = Alignment.Center
                    ) {
                        val bmp = controller.coverBitmap
                        if (bmp != null) Image(bmp.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                        else Icon(Icons.Rounded.Album, null, tint = Color.White)
                    }
                    Spacer(Modifier.width(10.dp))
                    Column(Modifier.weight(1f)) {
                        Text(cur.title, color = Color.White, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(
                            controller.lyricSourceLabel.ifBlank { controller.currentArtist },
                            color = Color.White.copy(alpha = 0.68f),
                            style = MaterialTheme.typography.labelSmall,
                            maxLines = 1
                        )
                    }
                    FilledTonalButton(
                        onClick = { controller.showFullPlayer = true },
                        shape = CircleShape,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
                    ) {
                        Icon(Icons.Rounded.OpenInFull, null, modifier = Modifier.size(14.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("全屏沉浸", style = MaterialTheme.typography.labelMedium)
                    }
                }
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    OuterTuneSyncedLyricsView(controller = controller)
                }
            }
        }
    }
}
