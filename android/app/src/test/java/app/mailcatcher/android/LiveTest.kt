package app.mailcatcher.android

import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

class LiveTest {
    private val server = MockWebServer()
    private val installation = UUID.randomUUID().toString()
    private lateinit var relay: Relay

    @Before fun setup() {
        server.start()
        relay = Relay(Connection("http://127.0.0.1:${server.port}", "test"))
    }

    @After fun close() = server.shutdown()

    private fun registered() = MockResponse().setBody("""{"registered":true}""")
    private fun events(cursor: String, ids: String = "[]") =
        MockResponse().setBody("""{"cursor":"$cursor","messageIds":$ids}""")

    @Test fun registrationAndEventsUseOnlyTheAuthenticatedRelay() {
        val opaque = "a+b/c?name=x&n=%"
        server.enqueue(registered())
        server.enqueue(events(opaque, """["one","two"]"""))
        server.enqueue(events("next"))
        server.enqueue(MockResponse().setResponseCode(204))
        runBlocking {
            relay.registerLive(installation)
            val first = relay.events(installation, null)
            assertEquals(LivePage(opaque, listOf("one", "two")), first)
            assertEquals("next", relay.events(installation, first.cursor).cursor)
            relay.removePush(installation)
        }
        val calls = List(4) { server.takeRequest() }
        assertEquals(listOf("PUT", "GET", "GET", "DELETE"), calls.map { it.method })
        calls.forEach { assertEquals("Bearer test", it.getHeader("Authorization")) }
        assertEquals("/v1/push/$installation", calls[0].path)
        assertEquals("/v1/push/$installation/events", calls[1].path)
        assertEquals(opaque, calls[2].requestUrl?.queryParameter("after"))
        assertEquals("/v1/push/$installation", calls[3].path)
        val body = JSONObject(calls[0].body.readUtf8())
        assertEquals("live", body.getString("platform"))
        assertEquals(1, body.length())
    }

    private class Stop : CancellationException()

    @Test fun retryIsBoundedAndEmptyPagesDoNotSpin() {
        for (status in listOf(404, 503, 503, 503)) server.enqueue(MockResponse().setResponseCode(status))
        server.enqueue(registered())
        server.enqueue(events("c1"))
        server.enqueue(events("c1"))
        server.enqueue(events("c2", """["new"]"""))
        val waits = mutableListOf<Long>()
        val states = mutableListOf<LiveState>()
        runBlocking {
            try {
                followLive(relay, installation, null,
                    register = { relay.registerLive(installation); true },
                    onPage = { if (it.messageIds.isNotEmpty()) throw Stop() },
                    status = { states.add(it) }, pause = { waits += it })
                fail("Expected an event")
            } catch (_: Stop) {}
        }
        assertEquals(listOf(15_000L, 30_000L, 60_000L, 60_000L, 1_000L, 2_000L), waits)
        assertTrue(LiveState.FALLBACK in states)
        assertEquals(LiveState.CONNECTED, states.last())
    }

    @Test fun invalidCursorRestartsWithoutReplayingMailAndConcurrentPollBacksOff() {
        server.enqueue(registered())
        server.enqueue(MockResponse().setResponseCode(400))
        server.enqueue(MockResponse().setResponseCode(429))
        server.enqueue(events("new", """["old","fresh"]"""))
        val prefs = JSONObject().put("newMail", true).put("installationId", installation)
        val ledger = AlertLedger(prefs)
        ledger.live(installation, LivePage("stale", listOf("old")))
        val alerts = mutableListOf<Alert>()
        val delays = mutableListOf<Long>()
        runBlocking {
            try {
                followLive(relay, installation, "stale", register = { relay.registerLive(installation); true },
                    onPage = {
                        alerts.addAll(ledger.live(installation, it))
                        if (it.cursor == "new") throw Stop()
                    }, status = {}, pause = { delays.add(it) })
                fail("Expected live page")
            } catch (_: Stop) {}
        }
        val calls = List(server.requestCount) { server.takeRequest() }
        assertEquals(listOf("PUT", "GET", "GET", "GET"), calls.map { it.method })
        assertEquals("stale", calls[1].requestUrl?.queryParameter("after"))
        assertNull(calls[2].requestUrl?.query)
        assertNull(calls[3].requestUrl?.query)
        assertEquals(listOf(2_000L, 4_000L), delays)
        assertEquals("fresh", alerts.single().message)
        assertEquals("new", prefs.getString("liveCursor"))
    }

    @Test fun leavingForegroundCancelsAnOutstandingLongPoll() {
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
        runBlocking {
            val waiting = async(start = CoroutineStart.UNDISPATCHED) { relay.events(installation, null) }
            assertNotNull(server.takeRequest(2, TimeUnit.SECONDS))
            withTimeout(2_000) { waiting.cancelAndJoin() }
            assertTrue(waiting.isCancelled)
        }
    }

    @Test fun inactivePairingNeverStartsPolling() {
        runBlocking {
            followLive(relay, installation, null, register = { false }, onPage = { fail() }, status = {})
        }
        assertEquals(0, server.requestCount)
    }
}
