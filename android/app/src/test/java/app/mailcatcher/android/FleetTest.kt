package app.mailcatcher.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FleetTest {
    @Test fun approvalIsBoundToOneRequest() {
        val id = "abcdefgh12345678912345"
        val url = "https://login.example.org/signin/?request=$id"
        assertEquals(url, webbuildrURL(url, id, "001234"))
        for (bad in listOf(url.replace("https:", "http:"), "$url#test", "$url&token=x", url.dropLast(1))) {
            assertThrows(IllegalArgumentException::class.java) { webbuildrURL(bad, id, "001234") }
        }
    }

    @Test fun keepsReaderAndMachineRolesSeparate() {
        val fleet = Fleet.parse(JSONObject("""{
          "mode":"relay","deviceID":"one","readers":[{"id":"one","name":"Pixel"}],
          "workstations":[{"id":"two","name":"Linux","pending":4}],"webbuildr":true
        }"""))
        assertEquals(fleet.deviceID, fleet.readers.single().id)
        assertEquals(4, fleet.workstations.single().pending)
        assertTrue(fleet.webbuildr)
        assertTrue(Fleet.parse(JSONObject()).readers.isEmpty())
    }
}
