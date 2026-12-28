package app.mailcatcher.android

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import java.time.Instant
import java.util.Base64
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ProjectsTest {
    private val captured = Instant.parse("2026-12-12T08:00:00Z")
    private fun row(id: String, project: String = "harbour-app") = JSONObject()
        .put("id", id).put("capturedAt", captured.toString()).put("project", project)
        .put("projectSender", "studio@example.test")
    private fun after(hours: Long) = captured.plusSeconds(hours * 3600).toEpochMilli()

    private val status = JSONObject("""{
      "mode":"relay","retentionHours":24,
      "projects":{"harbour-app":["studio@example.test"],"Old":[]},
      "projectSettings":{
        "harbour-app":{"displayName":" Harbour ","icon":"sailboat.fill","color":"#1A2b3C",
          "domains":["example.test"],"recipients":["a@example.test","b@example.test"],"keywords":["booking"],
          "autoTags":["x"],"environment":"staging","expectedSender":"a@example.test","smtpPort":1026,"future":{"a":1}},
        "Old":{"archived":true,"retentionHours":12},"Long":{"retentionHours":72},
        "Broken":"text","Empty":{},"Null":null
      },
      "savedIDs":["kept"],"trashedIDs":["gone"]
    }""")

    @Test fun readsSharedAppearanceByExactName() {
        val fleet = Fleet.parse(status)
        val settings = fleet.settings.getValue("harbour-app")
        assertEquals("Harbour", fleet.title("harbour-app"))
        assertEquals("Harbour-App", fleet.title("Harbour-App"))
        assertEquals("Old", fleet.title("Old"))
        assertEquals(0x1a2b3c, settings.color)
        assertTrue(settings.hasAppearance)
        assertEquals("1 domain, 2 recipients, 1 keyword", settings.otherRules)
        assertTrue(fleet.settings.getValue("Old").archived)
        assertEquals(ProjectSettings(), fleet.settings["Empty"])
        assertEquals(setOf("harbour-app", "Old", "Long", "Empty"), fleet.settings.keys)
    }

    @Test fun olderServersAndInvalidValuesKeepDefaults() {
        val old = Fleet.parse(JSONObject("""{"projects":{"One":[]}}"""))
        assertTrue(old.settings.isEmpty() && old.saved.isEmpty() && old.trashed.isEmpty())
        assertEquals("One", old.title("One"))
        for (bad in listOf("red", "#12345", "#1234567", "123456", "#12345g")) {
            assertNull(ProjectSettings.parse(JSONObject().put("color", bad)).color)
        }
        val nulls = JSONObject("""{"displayName":null,"icon":null,"color":null,"logo":null,"domains":null,"archived":null}""")
        assertEquals(ProjectSettings(), ProjectSettings.parse(nulls))
    }

    @Test fun trashedMailIsHiddenAndTheRelayAppliesProjectRetention() {
        val rows = JSONArray(listOf(row("kept"), row("gone"), row("plain"), row("short", "Old"), row("long", "Long")))
        val snapshot = Snapshot(rows, status, captured.toEpochMilli())
        fun ids(hours: Long) = snapshot.retained(after(hours)).map { it.id }
        // "short" is past its project's 12 hours. Only the relay knows whether someone restored it.
        assertEquals(listOf("kept", "plain", "short", "long"), ids(23))
        assertTrue(ids(24).isEmpty())
        assertEquals(setOf("kept"), snapshot.fleet.saved)
    }

    @Test fun searchMatchesTheTitleWhileFiltersKeepTheStableName() {
        val mail = Mail.parse(row("a"))
        assertTrue(MailFilter(text = "harbour ").matches(mail.copy(project = "app-7"), "Harbour"))
        assertTrue(MailFilter(project = "harbour-app").matches(mail, "Harbour"))
        assertFalse(MailFilter(project = "Harbour").matches(mail, "Harbour"))
    }

    @Test fun editingSendersKeepsTheCurrentFilters() {
        val current = MailFilter(text = "code", project = "One", tags = setOf("done"), issuesOnly = true)
        assertEquals(current, current.afterEditing("One", false))
        assertEquals(current.copy(project = null), current.afterEditing("One", true))
        assertEquals(current, current.afterEditing("Two", true))
        assertEquals(MailFilter(project = "Two"), current.afterEditing("Two", false))
    }

    @Test fun senderEditsLeaveSharedSettingsAndAssignmentsToTheRelay() {
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"projects":{"harbour-app":[]}}"""))
        server.enqueue(MockResponse().setBody(status.toString()))
        // No sender rule matches this address now. The relay still sorts it by domain.
        server.enqueue(MockResponse().setBody(JSONObject().put("messages", JSONArray(listOf(row("a")))).toString()))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "reader"))
            runBlocking {
                relay.editProject("harbour-app", emptyList(), listOf("studio@example.test"), false)
                val next = relay.inbox()
                assertEquals("harbour-app", next.messages.toMails().single().project)
                assertEquals("Harbour", next.fleet.title("harbour-app"))
            }
            val body = JSONObject(server.takeRequest().body.readUtf8())
            assertEquals(setOf("name", "senders", "previous", "remove"), body.keySet())
        } finally { server.shutdown() }
    }

    @Test fun logosAreBoundedBeforeDecoding() {
        val png = byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
        fun encoded(bytes: ByteArray) = Base64.getEncoder().encodeToString(bytes)
        val largest = png.copyOf(64 * 1024)
        assertArrayEquals(largest, logoBytes(encoded(largest)))
        assertNotNull(logoBytes(encoded(byteArrayOf(-1, 0xd8.toByte(), -1, 0))))
        assertNull(logoBytes(encoded(png.copyOf(64 * 1024 + 1))))
        assertNull(logoBytes(encoded("<svg></svg>".toByteArray())))
        assertNull(logoBytes("not base64!"))
        assertNull(logoBytes(""))
        val huge = "A".repeat(1_000_000)
        assertNull(logoBytes(huge))
        assertEquals("", ProjectSettings.parse(JSONObject().put("logo", huge)).logo)
    }

    @Test fun symbolsMapToMaterialIconsOrFallBack() {
        assertEquals(Icons.Outlined.Sailing, projectSymbol("sailboat.fill"))
        assertEquals(Icons.Outlined.ShoppingCart, projectSymbol("cart.badge.plus"))
        assertEquals(Icons.Outlined.Public, projectSymbol("globe.americas.fill"))
        assertEquals(Icons.Outlined.Group, projectSymbol("person.2.fill"))
        assertNull(projectSymbol(""))
        assertNull(projectSymbol("made.up.symbol"))
    }

    @Test fun sharedColorsStayVisibleInBothThemes() {
        val day = Color(0xfff9fbff)
        val night = Color(0xff0d1929)
        assertEquals(Color(0xff1260ac), readableTint(0x1260ac, day))
        fun contrast(a: Color, b: Color) =
            (maxOf(a.luminance(), b.luminance()) + .05f) / (minOf(a.luminance(), b.luminance()) + .05f)
        for (rgb in listOf(0x000000, 0xffffff, 0xffff00, 0x0d1929)) for (surface in listOf(day, night)) {
            assertTrue(contrast(readableTint(rgb, surface), surface) >= 3f)
        }
    }
}
