package app.mailcatcher.android

import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DeviceAlertTest {
    private val now = System.currentTimeMillis()
    private val options = JSONObject()
    private val ledger = AlertLedger(options).also { it.change(AlertKind.MAIL, true, emptyList(), now) }
    private val id = options.getString("installationId")
    private val valid = mapOf("installationId" to id, "messageId" to "message-41")
    private val payload = requireNotNull(DeviceAlert.parse(valid))

    @Test fun onlyTheTwoStringIdentifiersAreAccepted() {
        assertEquals(DeviceAlert(id, "message-41"), payload)
        assertNull(DeviceAlert.parse(valid + ("subject" to "surprise")))
        assertNull(DeviceAlert.parse(valid - "installationId"))
        assertNull(DeviceAlert.parse(valid + ("installationId" to 12)))
        assertNull(DeviceAlert.parse(valid + ("messageId" to 12)))
        assertNull(DeviceAlert.parse(valid + ("messageId" to "../other")))
    }

    @Test fun messageIdentifiersFollowTheWebbuildrContract() {
        listOf("a", "test_one-Z9", "X".repeat(64)).forEach {
            assertNotNull(DeviceAlert.parse(valid + ("messageId" to it)))
        }
        listOf("", "bad.id", "a/b", "x y", "a\nb", "ü", "x".repeat(65)).forEach {
            assertNull(DeviceAlert.parse(valid + ("messageId" to it)))
        }
    }

    @Test fun registrationCallbackPersistsAcrossRestartsAndRetriesOnlyPendingUpload() {
        assertTrue(options.needsRegistration(now))
        assertEquals(FidUpload.NONE, options.acceptFid("unrequested", now))
        options.put("androidAttempted", true)
        assertEquals(FidUpload.REPLACE, options.acceptFid("first", now))
        val restored = JSONObject(options.toString())
        assertFalse(restored.needsRegistration(now + 1))
        assertEquals("first", restored.getString("androidFid"))
        assertTrue(restored.optBoolean("androidPending"))
        assertTrue(restored.finishFidUpload(id, "first", false))
        assertEquals(DeliveryMode.LIVE, restored.deliveryMode(true))
        assertTrue(restored.optBoolean("androidPending"))
        assertEquals(FidUpload.KEEP, restored.acceptFid("first", now + 2))
        assertTrue(restored.finishFidUpload(id, "first", true))
        val uploadedAt = restored.getLong("androidUpdated")
        assertEquals(DeliveryMode.DEVICE, restored.deliveryMode(true))
        assertFalse(restored.optBoolean("androidPending"))
        assertEquals(FidUpload.NONE, restored.acceptFid("first", uploadedAt + 1))
        assertEquals(FidUpload.KEEP, restored.acceptFid("first", uploadedAt + 13 * 3_600_000L))
        assertTrue(restored.optBoolean("androidPending"))
    }

    @Test fun rotatedOrRevokedFidCannotBeAcknowledgedByAnOlderRequest() {
        options.put("androidAttempted", true)
        assertEquals(FidUpload.REPLACE, options.acceptFid("old"))
        assertEquals(FidUpload.REPLACE, options.acceptFid("new"))
        assertFalse(options.finishFidUpload(id, "old", true))
        assertEquals("new", options.getString("androidFid"))
        assertTrue(options.optBoolean("androidPending"))
        assertTrue(options.finishFidUpload(id, "new", true))
        ledger.change(AlertKind.MAIL, false, emptyList(), now + 1)
        assertFalse(options.has("androidFid"))
        assertFalse(options.has("androidPending"))
        assertFalse(options.has("androidReceived"))
        assertFalse(options.finishFidUpload(id, "new", true))
        assertEquals(FidUpload.NONE, options.acceptFid("late"))
    }

    @Test fun pushTakesOverTheCurrentInstallationAndUsesOneTimeColdStartRoutes() {
        assertEquals(DeliveryMode.LIVE, options.deliveryMode(false))
        assertEquals(DeliveryMode.PENDING, options.deliveryMode(true))
        assertTrue(ledger.device(payload).isEmpty())
        assertTrue(options.recordRegistration(id, true))
        assertEquals(DeliveryMode.DEVICE, options.deliveryMode(true))
        assertEquals(DeliveryMode.LIVE, options.deliveryMode(false))
        assertTrue(ledger.live(id, LivePage("stale", listOf("ignored"))).isEmpty())
        assertFalse(options.has("liveCursor"))
        assertTrue(ledger.device(payload.copy(installation = UUID.randomUUID().toString())).isEmpty())
        val notice = ledger.device(payload).single()
        val restored = AlertLedger(JSONObject(options.toString()))
        assertEquals(payload.message, restored.consume(notice.route))
        assertNull(restored.consume(notice.route))
        assertTrue(restored.device(payload).isEmpty())
        val mail = Mail.parse(JSONObject().put("id", payload.message).put("capturedAt", Instant.ofEpochMilli(now + 1).toString()))
        assertTrue(restored.poll(listOf(mail), now + 2).isEmpty())
    }

    @Test fun disableAndRepairRejectLateRegistrationOrDelivery() {
        options.put("pushAttempted", true).put("androidAttempted", true)
        options.recordRegistration(id, true)
        val posted = ledger.device(payload).single()
        assertEquals(listOf(posted.route), ledger.change(AlertKind.MAIL, false, emptyList(), now + 2))
        assertEquals(listOf(id), options.registeredInstallations())
        assertFalse(options.has("androidRegistered"))
        assertFalse(options.has("androidAttempted"))
        assertTrue(ledger.device(payload.copy(message = "late")).isEmpty())
        ledger.change(AlertKind.MAIL, true, emptyList(), now + 3)
        assertNotEquals(id, options.getString("installationId"))
        assertFalse(options.recordRegistration(id, true))
        assertNull(ledger.consume(posted.route))
        assertTrue(ledger.device(payload.copy(message = "later")).isEmpty())
    }

    @Test fun unavailableAndroidDeliveryFallsBackToLiveWithoutDuplicateAlerts() {
        options.recordRegistration(id, true)
        val posted = ledger.device(payload).single()
        assertTrue(options.recordRegistration(id, false))
        assertEquals(DeliveryMode.LIVE, options.deliveryMode(true))
        val alerts = ledger.live(id, LivePage("next", listOf(payload.message, "fresh")))
        assertEquals("fresh", alerts.single().message)
        assertEquals(payload.message, ledger.consume(posted.route))
        assertTrue(options.recordRegistration(id, true))
        assertFalse(options.has("liveCursor"))
        assertTrue(ledger.device(payload.copy(message = "fresh")).isEmpty())
    }

    @Test fun registrationAndFidRotationUseTheSameRelayInstallation() {
        val server = MockWebServer()
        repeat(2) { server.enqueue(MockResponse().setBody("""{"registered":true}""")) }
        server.enqueue(MockResponse().setResponseCode(503))
        server.enqueue(MockResponse().setBody("""{"registered":true}"""))
        server.enqueue(MockResponse().setResponseCode(204))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "test"))
            runBlocking {
                relay.registerAndroid(id, "sample")
                relay.registerAndroid(id, "rotated")
                val failure = runCatching { relay.registerAndroid(id, "retry") }.exceptionOrNull()
                assertEquals(503, (failure as RequestFailure).code)
                relay.registerLive(id)
                relay.removePush(id)
            }
            val calls = List(5) { server.takeRequest() }
            for (call in calls) {
                assertEquals("Bearer test", call.getHeader("Authorization"))
                assertEquals("/v1/push/$id", call.path)
            }
            assertEquals(listOf("PUT", "PUT", "PUT", "PUT", "DELETE"), calls.map { it.method })
            for ((index, value) in listOf("sample", "rotated", "retry").withIndex()) {
                val body = JSONObject(calls[index].body.readUtf8())
                assertEquals("android", body.getString("platform"))
                assertEquals(value, body.getString("token"))
                assertEquals(2, body.length())
            }
            assertEquals("""{"platform":"live"}""", calls[3].body.readUtf8())
        } finally { server.shutdown() }
    }
}
