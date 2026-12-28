package app.mailcatcher.android

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.MenuBook
import androidx.compose.material.icons.automirrored.outlined.Send
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import java.nio.ByteBuffer
import java.util.Base64
import org.json.JSONObject

/** The shared settings this reader uses. The relay applies the sorting rules, so the counts are for display only. */
internal data class ProjectSettings(
    val displayName: String = "",
    val icon: String = "",
    val color: Int? = null,
    val logo: String = "",
    val domains: Int = 0,
    val recipients: Int = 0,
    val keywords: Int = 0,
    val archived: Boolean = false,
) {
    val hasAppearance get() = icon.isNotEmpty() || color != null || logo.isNotEmpty()
    val otherRules get() = listOfNotNull(
        domains.takeIf { it > 0 }?.quantity("domain"),
        recipients.takeIf { it > 0 }?.quantity("recipient"),
        keywords.takeIf { it > 0 }?.quantity("keyword"),
    ).joinToString(", ")

    companion object {
        private val hex = Regex("#[0-9A-Fa-f]{6}")
        fun parse(row: JSONObject) = ProjectSettings(
            row.str("displayName").trim(), row.str("icon"),
            row.str("color").takeIf(hex::matches)?.drop(1)?.toInt(16),
            row.str("logo").takeIf { it.length <= LOGO_CHARACTERS }.orEmpty(),
            row.optJSONArray("domains")?.length() ?: 0,
            row.optJSONArray("recipients")?.length() ?: 0,
            row.optJSONArray("keywords")?.length() ?: 0,
            row.optBoolean("archived"),
        )
    }
}

private const val LOGO_BYTES = 64 * 1024
private const val LOGO_CHARACTERS = (LOGO_BYTES + 2) / 3 * 4
private const val LOGO_SIDE = 4096
private const val LOGO_TARGET = 160

/** Checks the encoded length before allocating the decoded copy. */
internal fun logoBytes(raw: String): ByteArray? {
    if (raw.isEmpty() || raw.length > LOGO_CHARACTERS) return null
    val bytes = runCatching { Base64.getDecoder().decode(raw) }.getOrNull() ?: return null
    fun startsWith(vararg signature: Int) =
        bytes.size > signature.size && signature.indices.all { bytes[it] == signature[it].toByte() }
    val known = startsWith(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a) || startsWith(0xff, 0xd8, 0xff)
    return bytes.takeIf { known && it.size <= LOGO_BYTES }
}

internal fun decodeLogo(raw: String): ImageBitmap? {
    val bytes = logoBytes(raw) ?: return null
    return runCatching {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
            val width = info.size.width
            val height = info.size.height
            // A small file can still declare a huge canvas. Throwing here stops before any pixels are allocated.
            require(info.mimeType in setOf("image/png", "image/jpeg") && width <= LOGO_SIDE && height <= LOGO_SIDE)
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val longest = maxOf(width, height)
            if (longest > LOGO_TARGET) decoder.setTargetSize(
                (width * LOGO_TARGET / longest).coerceAtLeast(1), (height * LOGO_TARGET / longest).coerceAtLeast(1))
        }.let { bitmap: Bitmap -> bitmap.asImageBitmap() }
    }.getOrNull()
}

/** Maps an SF Symbol to a similar Material icon. Unknown names return null and keep the project's default icon. */
internal fun projectSymbol(name: String): ImageVector? {
    val base = name.removeSuffix(".fill")
    return symbol(base) ?: symbol(base.substringBefore('.'))
}

private fun symbol(name: String): ImageVector? = when (name) {
    "mountain.2", "mountain" -> Icons.Outlined.Landscape
    "globe", "network" -> Icons.Outlined.Public
    "square.3.layers.3d", "square.stack.3d.up", "square.stack" -> Icons.Outlined.Layers
    "leaf" -> Icons.Outlined.Eco
    "tree" -> Icons.Outlined.Park
    "hexagon" -> Icons.Outlined.Hexagon
    "paperplane" -> Icons.AutoMirrored.Outlined.Send
    "sun" -> Icons.Outlined.WbSunny
    "moon" -> Icons.Outlined.DarkMode
    "cloud" -> Icons.Outlined.Cloud
    "drop" -> Icons.Outlined.WaterDrop
    "flame" -> Icons.Outlined.LocalFireDepartment
    "bolt" -> Icons.Outlined.Bolt
    "sparkles" -> Icons.Outlined.AutoAwesome
    "sailboat", "ferry" -> Icons.Outlined.Sailing
    "airplane" -> Icons.Outlined.Flight
    "car" -> Icons.Outlined.DirectionsCar
    "bicycle" -> Icons.Outlined.PedalBike
    "cart" -> Icons.Outlined.ShoppingCart
    "bag" -> Icons.Outlined.ShoppingBag
    "creditcard" -> Icons.Outlined.CreditCard
    "storefront" -> Icons.Outlined.Storefront
    "house" -> Icons.Outlined.Home
    "building" -> Icons.Outlined.Business
    "briefcase" -> Icons.Outlined.WorkOutline
    "bed" -> Icons.Outlined.Hotel
    "fork" -> Icons.Outlined.Restaurant
    "cup" -> Icons.Outlined.LocalCafe
    "ticket" -> Icons.Outlined.ConfirmationNumber
    "gift" -> Icons.Outlined.CardGiftcard
    "calendar" -> Icons.Outlined.CalendarToday
    "person" -> Icons.Outlined.Person
    "person.2", "person.3" -> Icons.Outlined.Group
    "heart" -> Icons.Outlined.FavoriteBorder
    "star" -> Icons.Outlined.StarOutline
    "flag" -> Icons.Outlined.Flag
    "bookmark" -> Icons.Outlined.BookmarkBorder
    "tag" -> Icons.Outlined.LocalOffer
    "pawprint" -> Icons.Outlined.Pets
    "envelope" -> Icons.Outlined.Email
    "tray" -> Icons.Outlined.Inbox
    "archivebox" -> Icons.Outlined.Archive
    "folder" -> Icons.Outlined.Folder
    "doc" -> Icons.Outlined.Description
    "bell" -> Icons.Outlined.Notifications
    "bubble", "message" -> Icons.Outlined.ChatBubbleOutline
    "phone" -> Icons.Outlined.Phone
    "iphone" -> Icons.Outlined.PhoneIphone
    "laptopcomputer" -> Icons.Outlined.Laptop
    "desktopcomputer" -> Icons.Outlined.Computer
    "server" -> Icons.Outlined.Dns
    "terminal" -> Icons.Outlined.Terminal
    "chevron.left.forwardslash.chevron.right", "curlybraces" -> Icons.Outlined.Code
    "hammer", "wrench" -> Icons.Outlined.Build
    "gear", "gearshape" -> Icons.Outlined.Settings
    "puzzlepiece" -> Icons.Outlined.Extension
    "ladybug", "ant" -> Icons.Outlined.BugReport
    "flask", "testtube" -> Icons.Outlined.Science
    "shield" -> Icons.Outlined.Shield
    "lock" -> Icons.Outlined.Lock
    "key" -> Icons.Outlined.Key
    "chart" -> Icons.Outlined.BarChart
    "book", "books" -> Icons.AutoMirrored.Outlined.MenuBook
    "graduationcap" -> Icons.Outlined.School
    "cross" -> Icons.Outlined.LocalHospital
    "camera" -> Icons.Outlined.PhotoCamera
    "photo" -> Icons.Outlined.Image
    "music" -> Icons.Outlined.MusicNote
    "film", "video" -> Icons.Outlined.Movie
    "gamecontroller" -> Icons.Outlined.SportsEsports
    "paintbrush" -> Icons.Outlined.Brush
    "paintpalette" -> Icons.Outlined.Palette
    "shippingbox" -> Icons.Outlined.Inventory2
    else -> null
}

/** Shifts a shared color toward white or black until the icon has 3:1 contrast on this theme. */
internal fun readableTint(rgb: Int, surface: Color): Color {
    val chosen = Color(0xff000000 or rgb.toLong())
    val target = if (surface.luminance() < .5f) Color.White else Color.Black
    fun contrast(color: Color): Float {
        val a = color.luminance() + .05f
        val b = surface.luminance() + .05f
        return maxOf(a, b) / minOf(a, b)
    }
    return (0..10).asSequence().map { lerp(chosen, target, it / 10f) }.firstOrNull { contrast(it) >= 3f } ?: target
}

/** Decorative. Always place the project's name beside it. */
@Composable internal fun ProjectBadge(project: String, settings: ProjectSettings?, logo: ImageBitmap?, size: Dp) {
    if (logo != null) {
        Image(logo, null, Modifier.size(size).clip(RoundedCornerShape(size / 5)))
        return
    }
    val key = Math.floorMod(project.hashCode(), 4)
    val surface = colors.surface
    val accent = settings?.color?.let { remember(it, surface) { readableTint(it, surface) } }
        ?: listOf(colors.primary, green, amber, colors.tertiary)[key]
    val icon = settings?.icon?.let(::projectSymbol)
        ?: listOf(Icons.Outlined.Landscape, Icons.Outlined.Layers, Icons.Outlined.WbSunny, Icons.Outlined.Interests)[key]
    if (size < 32.dp) Icon(icon, null, Modifier.size(size), tint = accent)
    else Box(Modifier.size(size).background(accent.copy(alpha = .13f), CircleShape), Alignment.Center) {
        Icon(icon, null, tint = accent)
    }
}
