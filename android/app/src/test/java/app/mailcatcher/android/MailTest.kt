package app.mailcatcher.android

import java.time.Instant
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.MockResponse
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.junit.Assert.*
import org.junit.Test

class MailTest {
    private fun sample(id: String) = JSONObject()
        .put("id", id).put("capturedAt", "2026-12-12T08:09:11.012345678Z")
        .put("project", "Hinterland").put("workstation", "Linux 01")
        .put("run", "42").put("experiment", "cabin").put("runName", "Booking")
        .put("to", "alex@example.test").put("text", "Booking reference: HL-2841")
    private val a = Mail.parse(sample("a")).copy(tags = listOf("variant-a", "checkout"))
    private val b = Mail.parse(sample("b")).copy(tags = listOf("variant-b", "checkout"))

    @Test fun acceptsMissingAndNullFields() {
        val m = Mail.parse(sample("one").put("headers", JSONObject.NULL).put("links", JSONObject.NULL)
            .put("findings", JSONObject.NULL).put("attachments", JSONArray("[{\"name\":\"file.txt\",\"data\":null}]"))
            .put("parts", JSONArray("[{\"type\":\"text/plain\",\"charset\":\"UTF-8\"}]")))
        assertEquals("UTF-8", m.parts.single().charset)
        assertTrue(m.headers.isEmpty() && m.links.isEmpty() && m.issues.isEmpty())
        assertEquals("", m.attachments.single().data)
        assertEquals("Linux 01  ·  Booking", m.origin)
        assertEquals("HL-2841", m.quickValue())
    }

    @Test fun tagsIntersectAlongsideProjectAndWorkstation() {
        val f = MailFilter(text = "ALEX", project = "Hinterland", station = "Linux 01", tags = setOf("checkout", "variant-a"))
        assertTrue(f.matches(a))
        assertFalse(f.matches(b))
        assertFalse(f.matches(a.copy(workstation = "Other")))
        assertFalse(f.matches(a.copy(project = "Lobby")))
        assertTrue(MailFilter(project = "Hinterland").matches(a.copy(run = "", tags = emptyList())))
    }

    @Test fun pairsOnlyWithinRunExperimentAndStation() {
        assertEquals(a to b, matchPair(b, listOf(a, b, b.copy(workstation = "Mac"), b.copy(project = "Elsewhere"),
            b.copy(run = "43"), b.copy(experiment = "next"))))
        assertThrows(IllegalArgumentException::class.java) { matchPair(a, listOf(a)) }
        assertThrows(IllegalArgumentException::class.java) { matchPair(a, listOf(a, b, b.copy(id = "extra"))) }
        assertThrows(IllegalArgumentException::class.java) { matchPair(a, listOf(a.copy(tags = listOf("variant-a", "variant-b")))) }
        assertThrows(IllegalArgumentException::class.java) { matchPair(a.copy(run = ""), listOf(a, b)) }
    }

    @Test fun checksAreIdenticalAndCountDistinctTargets() {
        val m = Mail.parse(sample("a").put("links", JSONArray(listOf("https://example.test/", "https://example.test/"))))
        assertTrue(checks(m, "HL-2841").values.all { it })
        val htmlOnly = m.copy(text = "", html = "<p>HL-2841</p>", links = listOf("http://localhost:3000/stay"))
        assertEquals(2, checks(htmlOnly, "HL-2841").values.count { it })
        assertEquals(1, checks(htmlOnly, "other").values.count { it })
    }

    @Test fun previewRequiresHttpsAndPreservesDestinationWithoutCredentials() {
        assertEquals("https://relay.test", serverOrigin("  https://relay.test/  ", false))
        assertEquals("http://10.0.2.2:1080", serverOrigin("http://10.0.2.2:1080", true))
        listOf("http://10.0.2.2:1080", "https://user@host", "https://example.test/path", "file:///tmp").
            forEach { assertThrows(IllegalArgumentException::class.java) { serverOrigin(it, false) } }
        val link = "http://localhost:3000/stay/a%20b?key=a%2Bb&n=1#foo"
        assertEquals("https://dev.example.test/stay/a%20b?key=a%2Bb&n=1#foo", mappedPreview(link, "https://dev.example.test"))
        assertNull(mappedPreview(link, "http://example.test"))
        assertNull(mappedPreview("https://example.com/", "https://dev.example.test"))
        assertNull("mailto:test@example.com".webUrl())
        assertNotEquals(a.mappingKey(link), b.copy(workstation = "Mac").mappingKey(link))
    }

    @Test fun simulatedFixesStaySeparateFromTheCapture() {
        val link = "http://localhost:3000/stay/2841"
        val original = a.copy(text = "", html = "<p>Your booking <strong>HL-2841</strong></p>", size = 10_000,
            links = listOf(link, "http://localhost:4000/other"))
        val preview = simulateFixes(original, mapOf(link to "https://dev.example.test"))
        assertTrue(preview.text.contains("HL-2841"))
        assertEquals(listOf(link to "https://dev.example.test/stay/2841"), preview.previews)
        assertTrue(preview.estimatedBytes > original.size)
        assertEquals("", original.text)
        assertEquals(link, original.links.first())
    }

    @Test fun incompleteLinkListsFailBothLinkAssertions() {
        for (rule in listOf("inspection.limit", "link.unsupported", "link.limit", "inspection.incomplete")) {
            val partial = a.copy(links = listOf("https://example.test/"),
                findings = listOf(Finding("unchecked", rule, "", "", "")))
            val checked = checks(partial, "HL-2841")
            assertFalse(checked.getValue("One link"))
            assertFalse(checked.getValue("HTTPS only"))
        }
    }

    @Test fun comparisonCountsUseTheSingularForOneItem() {
        assertEquals("1 link", 1.quantity("link"))
        assertEquals("1 file", 1.quantity("file"))
        assertEquals("2 issues", 2.quantity("issue"))
        assertEquals("0 matches", 0.quantity("match", "matches"))
    }

    @Test fun alertsRespectThresholdScopeAndDeduplication() {
        val warning = Finding("warning", "mime.no_plain_text", "", "", "")
        val warned = a.copy(findings = listOf(warning))
        val broken = b.copy(run = "another", findings = listOf(warning.copy(severity = "error")))
        val samples = listOf(warned, warned, broken, broken.copy(run = ""))
        val prefs = JSONObject()
        assertEquals(listOf(warned.runKey, broken.runKey), samples.alertRuns(prefs))
        assertEquals(listOf(broken.runKey), samples.alertRuns(prefs.put("errorsOnly", true)))
        prefs.put("watchedOnly", true).put("watch", JSONArray(listOf(warned.runKey)))
        assertTrue(samples.alertRuns(prefs).isEmpty())
        assertEquals(listOf(warned.runKey), samples.alertRuns(prefs.put("errorsOnly", false)))
    }

    @Test fun imageRequestUsesOnlyChosenHosts() {
        val mail = Mail.parse(sample("a").put("imageHosts", JSONArray(listOf("cdn.example.test", "other.example.test"))))
        assertEquals(listOf("cdn.example.test", "other.example.test"), mail.imageHosts)
        assertTrue(a.imageHosts.isEmpty())
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"html":"<img>","failed":0}"""))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "test"))
            runBlocking { relay.previewImages(mail.id, mail.imageHosts.take(1)) }
            val request = server.takeRequest()
            assertEquals("POST", request.method)
            assertEquals("/v1/messages/a/images", request.path)
            assertEquals("""{"hosts":["cdn.example.test"]}""", request.body.readUtf8())
        } finally { server.shutdown() }
    }

    @Test fun renderedFragmentDisablesActiveResources() {
        val page = safeHtml("""<script>alert(1)</script><form><input/></form><a href="https://example.test">View</a>
            <img src="data:image/jpeg;base64,YWJj" onload="alert(2)"><img src="https://example.test/x">
            <img src="data:image/svg+xml;base64,ZXZpbA=="><base href="https://example.test/">
            <iframe src="https://example.test/"></iframe>""")
        val doc = Jsoup.parse(page)
        assertTrue(doc.select("script,iframe,form,input,base,[onload],[href]").isEmpty())
        assertEquals("data:image/jpeg;base64,YWJj", doc.select("[src]").single().attr("src"))
        assertEquals("View", doc.text())
        assertTrue(page.contains("default-src 'none'"))
    }

    @Test fun thePreviewKeepsTheEmailsOwnPhoneRules() {
        val styles = Styles.parse(JSONObject("""{"css":"@media (max-width:600px){.col{display:block!important;}}","dark":".col{color:white}","body":{"class":"page","onload":"x()"}}"""))
        val doc = Jsoup.parse(safeHtml("""<div class="col" id="a">One</div>""", styles))
        assertTrue(doc.select("style").any { "max-width:600px" in it.data() })
        assertFalse(doc.html().contains("color:white"))
        assertEquals("One", doc.select("body.page > #a.col").text())
        assertFalse(doc.body().hasAttr("onload"))
        assertEquals("", Styles.parse(JSONObject("""{"css":".a{}</style><script>"}""")).css)
        assertEquals(Styles(), Styles.parse(null))
    }

    @Test fun expiredUploadsMakeHistoryPartialEvenWithoutPendingMail() {
        val station = JSONObject().put("name", "Linux 01")
        val status = JSONObject().put("workstations", JSONArray().put(station))
        val oldServer = Fleet.parse(status)
        assertEquals(0L, oldServer.expiredUploads)
        assertEquals(0L, oldServer.workstations.single().expiredUploads)
        assertFalse(oldServer.partial)

        station.put("expiredUploads", 5)
        val relay = Fleet.parse(status)
        assertTrue(relay.hasExpiredUploads)
        assertTrue(relay.partial)
        assertEquals(5L, relay.workstations.single().expiredUploads)

        val local = Fleet.parse(JSONObject().put("mode", "listener").put("expiredUploads", 1))
        assertTrue(local.partial)
        assertEquals(1L, local.expiredUploads)

        val queued = Fleet.parse(JSONObject().put("pending", 1))
        assertTrue(queued.partial)
        assertFalse(queued.hasExpiredUploads)
    }

    @Test fun expiredMailDoesNotReappearOffline() {
        val stamp = Instant.parse("2026-12-12T08:09:11.012345678Z").toEpochMilli()
        val snapshot = Snapshot(JSONArray().put(sample("a")), JSONObject().put("retentionHours", 1), stamp)
        assertEquals(1, snapshot.retained(stamp + 3_599_999).size)
        assertTrue(snapshot.retained(stamp + 3_600_000).isEmpty())
        val short = Snapshot(JSONArray().put(sample("a")),
            JSONObject().put("retentionHours", 0).put("retentionSeconds", 90), stamp)
        assertEquals("90 seconds", short.fleet.retentionLabel)
        assertEquals(1, short.retained(stamp + 89_999).size)
        assertTrue(short.retained(stamp + 90_000).isEmpty())
    }

    @Test fun projectRulesPreserveEmptyProjectsAndPreviousSenders() {
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"projects":{"Bookings":[]}}"""))
        server.enqueue(MockResponse().setBody("""{"messages":[]}"""))
        server.enqueue(MockResponse().setBody("""{"projects":{"Bookings":["studio@example.test"]}}"""))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "reader"))
            runBlocking {
                val rules = relay.inbox().fleet.projects
                assertEquals(emptyList<String>(), rules?.get("Bookings"))
                val sender = "studio@example.test"
                val updated = relay.editProject("Bookings", listOf(sender), rules?.get("Bookings"), false)
                assertEquals(listOf(sender), updated["Bookings"])
                assertEquals(sender, Mail.parse(sample("a").put("projectSender", sender)).projectSender)
            }
            server.takeRequest()
            server.takeRequest()
            val request = server.takeRequest()
            assertEquals("PUT", request.method)
            assertEquals("/v1/projects", request.path)
            assertEquals("Bearer reader", request.getHeader("Authorization"))
            val body = JSONObject(request.body.readUtf8())
            assertEquals(0, body.getJSONArray("previous").length())
            assertEquals("studio@example.test", body.getJSONArray("senders").getString(0))
        } finally { server.shutdown() }
    }

    @Test fun relayAuthenticatesRequestsAndNeverFollowsRedirects() {
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"mode":"relay","workstations":null}"""))
        server.enqueue(MockResponse().setBody("""{"messages":null}"""))
        server.enqueue(MockResponse().setBody("""{"id":"id","code":"000042","secret":"poll"}"""))
        server.enqueue(MockResponse().setResponseCode(202).setBody("""{"state":"pending"}"""))
        server.enqueue(MockResponse().setBody(sample("a").put("tags", JSONArray(listOf("new"))).toString()))
        server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/unexpected"))
        server.start()
        try {
            val relay = Relay(Connection("http://127.0.0.1:${server.port}", "test"))
            runBlocking {
                assertTrue(relay.inbox().retained().isEmpty())
                assertNull(relay.poll(relay.requestPair("Phone")))
                assertEquals(listOf("new"), Mail.parse(relay.tags("a", listOf("new"))).tags)
                assertEquals(302, (runCatching { relay.detail("redirect") }.exceptionOrNull() as RequestFailure).code)
            }
            val requests = List(server.requestCount) { server.takeRequest() }
            assertEquals("""{"tags":["new"]}""", requests[4].body.readUtf8())
            assertEquals(listOf("GET /v1/status?projects=1 Bearer test", "GET /v1/messages?limit=100 Bearer test",
                "POST /v1/pair null", "GET /v1/pair/id Bearer poll", "PATCH /v1/messages/a Bearer test",
                "GET /v1/messages/redirect Bearer test"), requests.map { "${it.method} ${it.path} ${it.getHeader("Authorization")}" })
        } finally { server.shutdown() }
    }
}
