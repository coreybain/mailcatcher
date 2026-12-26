package app.mailcatcher.android

import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AlertTest {
    private val now = Instant.parse("2026-12-26T12:00:00Z").toEpochMilli()
    private val prefs = JSONObject()
    private val ledger = AlertLedger(prefs)
    private val installation get() = prefs.getString("installationId")
    private fun AlertLedger.event(installation: String, message: String) =
        live(installation, LivePage("opaque", listOf(message)))
    private fun sample(id: String, offset: Long = 1) = Mail.parse(JSONObject()
        .put("id", id).put("capturedAt", Instant.ofEpochMilli(now + offset).toString())
        .put("project", "project").put("workstation", "Linux"))
    private fun issue(id: String) = sample(id).copy(run = "run", findings = listOf(
        Finding("warning", "mime.no_plain_text", "body", "Missing plain text", "")
    ))

    @Test fun existingInboxAndDelayedOldCapturesDoNotProduceBursts() {
        val baseline = List(100) { sample("old-$it", -10) }
        assertTrue(ledger.poll(baseline, now).isEmpty())
        ledger.change(AlertKind.MAIL, true, baseline, now)
        val recent = listOf(sample("next"), sample("old-from-remote", -1)) + baseline
        val notices = ledger.poll(recent, now + 200)
        assertEquals("next", notices.single().message)
        assertTrue(ledger.poll(recent, now + 300).isEmpty())
        assertTrue(ledger.event(installation, "next").isEmpty())
    }

    @Test fun foregroundWorkerAndLiveShareOneLedgerAcrossRestarts() {
        ledger.change(AlertKind.MAIL, true, emptyList(), now)
        ledger.change(AlertKind.ISSUE, true, emptyList(), now)
        val first = ledger.event(installation, "a").single()
        val restored = AlertLedger(JSONObject(prefs.toString()))
        assertTrue(restored.event(installation, "a").isEmpty())
        assertTrue(restored.poll(listOf(issue("a")), now + 100).isEmpty())
        assertEquals("a", restored.consume(first.route))
        assertNull(restored.consume(first.route))
        val second = restored.poll(listOf(issue("b").copy(run = "other")), now + 150).single()
        assertEquals(AlertKind.ISSUE, second.kind)
        assertEquals("b", restored.consume(second.route))
        assertTrue(restored.event(installation, "b").isEmpty())
    }

    @Test fun warningTapsResolveToAnAffectedMessageAndNewMailIsIndependent() {
        ledger.change(AlertKind.ISSUE, true, emptyList(), now)
        val alerts = ledger.poll(listOf(sample("clean"), issue("bad"), issue("same-run")), now + 1)
        assertEquals("bad", ledger.consume(alerts.single().route))
        assertTrue(ledger.poll(listOf(issue("repeat")), now + 10).isEmpty())
        ledger.change(AlertKind.MAIL, true, emptyList(), now + 20)
        assertEquals("new", ledger.poll(listOf(sample("new", 25)), now + 30).single().message)
        ledger.change(AlertKind.ISSUE, false, emptyList(), now + 40)
        assertTrue(prefs.notificationsEnabled)
    }

    @Test fun migrationSeedsOldRunsWithoutReplayingAlerts() {
        prefs.put("alerts", true)
        assertTrue(ledger.poll(listOf(issue("old")), now + 100).isEmpty())
        assertTrue(ledger.poll(listOf(issue("repeat").copy(captured = Instant.ofEpochMilli(now + 150))), now + 200).isEmpty())
    }

    @Test fun disableAndRepairInvalidateOutstandingNoticesAndLateEvents() {
        ledger.change(AlertKind.MAIL, true, emptyList(), now)
        val old = installation
        assertEquals(4, UUID.fromString(old).version())
        prefs.put("pushAttempted", true)
        val notice = ledger.event(old, "target").single()
        assertNull(AlertLedger(JSONObject()).consume(notice.route))
        assertEquals(listOf(notice.route), ledger.change(AlertKind.MAIL, false, emptyList(), now + 10))
        assertEquals(listOf(old), prefs.registeredInstallations())
        assertNull(ledger.consume(notice.route))
        ledger.change(AlertKind.MAIL, true, emptyList(), now + 20)
        assertNotEquals(old, installation)
        assertTrue(ledger.event(old, "late").isEmpty())
        assertTrue(ledger.event(installation, "..").isEmpty())
        assertTrue(ledger.event(installation, "a/b").isEmpty())
        assertNull(ledger.consume("target"))
    }

    @Test fun tapLoadsExactMessageBeyondAnyFilteredPageAndRejectsExpiredOrWrongMail() {
        val server = MockWebServer()
        val timestamp = Instant.now()
        fun response(id: String, date: Instant) = MockResponse().setBody(
            JSONObject().put("id", id).put("capturedAt", date.toString()).toString())
        server.enqueue(response("wanted", timestamp))
        server.enqueue(response("other", timestamp))
        server.enqueue(response("wanted", timestamp.minusSeconds(86401)))
        server.enqueue(MockResponse().setResponseCode(404))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "test"))
            ledger.change(AlertKind.MAIL, true, emptyList(), now)
            val route = ledger.event(installation, "wanted").single().route
            val newer = List(501) { sample("later-$it", 2) }
            assertEquals(501, ledger.poll(newer, now + 3).size)
            val filtered = MailFilter(project = "another-project")
            assertTrue(newer.none(filtered::matches))
            val id = requireNotNull(AlertLedger(JSONObject(prefs.toString())).consume(route))
            runBlocking {
                assertEquals("wanted", relay.target(id, 86400).second.id)
                repeat(3) {
                    val result = runCatching { relay.target(id, 86400) }
                    assertEquals(404, (result.exceptionOrNull() as RequestFailure).code)
                }
            }
            assertEquals(4, server.requestCount)
            repeat(4) { assertEquals("/v1/messages/wanted", server.takeRequest().path) }
        } finally { server.shutdown() }
    }

    @Test fun eventBatchCommitsCursorAndUniqueAlertsTogether() {
        ledger.change(AlertKind.MAIL, true, emptyList(), now)
        val id = installation
        val next = LivePage("cursor", listOf("one", "two", "one", ""))
        assertEquals(listOf("one", "two"), ledger.live(id, next).map { it.message })
        assertEquals("cursor", prefs.str("liveCursor"))
        assertTrue(ledger.live(id, next).isEmpty())
        assertTrue(ledger.live("old-device", LivePage("old", listOf("wrong"))).isEmpty())
        assertEquals("cursor", prefs.str("liveCursor"))
        ledger.change(AlertKind.MAIL, false, emptyList(), now + 100)
        assertFalse(prefs.has("liveCursor"))
    }
}
