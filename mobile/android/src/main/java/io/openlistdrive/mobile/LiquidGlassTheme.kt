package io.openlistdrive.mobile

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.openlistdrive.shared.LiquidGlassTokens
import io.openlistdrive.shared.OpenListPath

/**
 * Apple Liquid Glass-inspired Jetpack Compose theme & surface modifiers for Android,
 * backed directly by the shared KMP `LiquidGlassTokens` and `OpenListPath` modules.
 */
object LiquidGlassDesign {
    val coreVersion: String = LiquidGlassTokens.CORE_VERSION
    val cardRadius: Dp = LiquidGlassTokens.defaultSpec.cornerRadiusCardDp.dp
    val sheetRadius: Dp = LiquidGlassTokens.defaultSpec.cornerRadiusSheetDp.dp
    val tileRadius: Dp = LiquidGlassTokens.defaultSpec.cornerRadiusTileDp.dp

    fun normalizeRemotePath(raw: String?): String = OpenListPath.normalize(raw)

    fun colorScheme(isDark: Boolean): ColorScheme = if (isDark) {
        darkColorScheme(
            primary = Color(0xFF38BDF8),
            secondary = Color(0xFF63D9CE),
            tertiary = Color(0xFF818CF8),
            background = Color(0xFF0B0F17),
            surface = Color(0xCC141B26),
            surfaceVariant = Color(0xB81E2736),
            outline = Color(0x38FFFFFF)
        )
    } else {
        lightColorScheme(
            primary = Color(0xFF0A84FF),
            secondary = Color(0xFF00897B),
            tertiary = Color(0xFF5E5CE6),
            background = Color(0xFFF2F5FA),
            surface = Color(0xD9FFFFFF),
            surfaceVariant = Color(0xCCE6EDF7),
            outline = Color(0x55FFFFFF)
        )
    }
}

fun Modifier.liquidGlassCard(isDark: Boolean, cornerRadius: Dp = LiquidGlassDesign.cardRadius): Modifier {
    val shape = RoundedCornerShape(cornerRadius)
    val fill = if (isDark) Color(0xB3161E2B) else Color(0xCCFFFFFF)
    val rimTop = if (isDark) Color(0x47FFFFFF) else Color(0x88FFFFFF)
    val rimBottom = if (isDark) Color(0x12FFFFFF) else Color(0x22FFFFFF)
    return this
        .clip(shape)
        .background(fill, shape)
        .border(
            width = 0.75.dp,
            brush = Brush.verticalGradient(listOf(rimTop, rimBottom)),
            shape = shape
        )
}

fun Modifier.liquidGlassCapsule(isDark: Boolean): Modifier {
    val fill = if (isDark) Color(0xBF182232) else Color(0xD9FFFFFF)
    val rim = if (isDark) Color(0x44FFFFFF) else Color(0x80FFFFFF)
    return this
        .clip(CircleShape)
        .background(fill, CircleShape)
        .border(width = 0.75.dp, color = rim, shape = CircleShape)
}
