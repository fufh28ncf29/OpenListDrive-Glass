package io.openlistdrive.shared

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

@Serializable
data class LiquidGlassTokenSpec(
    val designLanguage: String = "Apple Liquid Glass",
    val version: String = "1.0.0-glass",
    val cornerRadiusCardDp: Int = 20,
    val cornerRadiusSheetDp: Int = 24,
    val cornerRadiusTileDp: Int = 14,
    val cornerRadiusCapsuleDp: Int = 999,
    val specularRimWidthDp: Double = 0.75,
    val specularTopAlphaLight: Double = 0.52,
    val specularBottomAlphaLight: Double = 0.12,
    val specularTopAlphaDark: Double = 0.28,
    val specularBottomAlphaDark: Double = 0.06,
    val accentBlueHex: String = "#0A84FF",
    val accentCyanHex: String = "#38BDF8",
    val accentIndigoHex: String = "#5E5CE6",
    val glassSurfaceLightHex: String = "#B8FFFFFF",
    val glassSurfaceDarkHex: String = "#8A161B26",
    val ambientGlowPrimaryHex: String = "#260A84FF",
    val ambientGlowSecondaryHex: String = "#1F38BDF8"
)

/**
 * Shared Apple Liquid Glass design tokens consumed across macOS, iOS, Android, and Windows
 * so all four native UIs maintain unified proportions, specular rim contrast, and color accents.
 */
object LiquidGlassTokens {
    const val CORE_VERSION: String = "1.0.0-glass"
    val defaultSpec: LiquidGlassTokenSpec = LiquidGlassTokenSpec()
    private val json = Json { encodeDefaults = true; prettyPrint = true }

    fun toJson(): String = json.encodeToString(defaultSpec)
}
