import Foundation
import Testing
@testable import MailcatcherCore

@Test(arguments: [
    ("Mailcatcher <hello@fleet.test>", "Mailcatcher"),
    ("  Alex <alex@example.test>  ", "Alex"),
    (#""Taylor, Alex" <alex@example.test>"#, "Taylor, Alex"),
    ("<dev@example.test>", "dev@example.test"),
    ("dev@example.test", "dev@example.test"),
    ("A <a@example.test>, B <b@example.test>", "A <a@example.test>, B <b@example.test>"),
    ("a@example.test, B <b@example.test>", "a@example.test, B <b@example.test>"),
    ("  ", "Undisclosed"),
    ("<>", "Undisclosed")
])
func compactMailbox(header: String, expected: String) {
    #expect(MailAddress.compact(header, fallback: "Undisclosed") == expected)
}

func sample(_ id: String, _ labels: [String], run: String = "42", project: String = "Studio",
            station: String = "Linux", experiment: String = "receipts", finding: String? = nil,
            subject: String = "Your receipt", html: String = "", severity: String = "unchecked") throws -> Message {
    let fields: [String: Any] = [
        "id": id, "project": project, "workstation": station, "run": run, "experiment": experiment,
        "capturedAt": "2026-12-26T01:51:04.123456789Z", "template": "booking", "tags": labels,
        "from": "Studio <mail@example.test>", "to": "alex@example.test", "mailFrom": "", "replyTo": "",
        "rcptTo": NSNull(), "headers": NSNull(), "source": "Subject: Your receipt\r\n\r\nBooking ST-1024", "html": html, "text": "Booking ST-1024",
        "links": ["https://example.test/receipt/1024"], "images": 0, "smtpMillis": 29, "size": 200,
        "subject": subject, "attachments": NSNull(), "findings": finding.map { [["rule": $0, "severity": severity, "location": "link", "message": "Unavailable", "fix": "Retry"]] } ?? []
    ]
    return try Client.decoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: fields))
}

@Test func summaryAndFilters() throws {
    let mail = try sample("m1", ["checkout", "variant-a"])
    #expect(mail.reference == "ST-1024")
    #expect(mail.files.isEmpty && mail.issues.isEmpty && mail.headerLines.isEmpty)
    #expect(mail.matches("alex", tags: ["checkout", "variant-a"], issuesOnly: false))
    #expect(!mail.matches("alex", tags: ["checkout", "variant-b"], issuesOnly: false))
    #expect(!mail.matches("", tags: [], issuesOnly: true))
    #expect(Client.date("2026-12-26T01:51:04Z") != nil)
}

@Test func stationsWithMatchingNamesRemainDistinct() throws {
    let response = Data(#"{"mode":"relay","name":"Fleet","workstations":[{"id":"a","name":"Linux"},{"id":"b","name":"Linux","lastSeen":"2026-12-26T01:51:04Z"}]}"#.utf8)
    let status = try Client.decoder().decode(ServiceStatus.self, from: response)
    let stations = try #require(status.workstations)
    #expect(stations.map(\.id) == ["a", "b"])
    #expect(stations[0].lastSeen == nil && stations[1].lastSeen != nil)
}

@Test func variantsCannotCrossProjectsOrRuns() throws {
    let a = try sample("a", ["variant-a"])
    let b = try sample("b", ["variant-b"])
    let noise = [
        try sample("unrelated", ["variant-b"], run: "13"),
        try sample("ordinary", ["variant-a"], run: ""),
        try sample("another", ["variant-a"], project: "Different"),
        try sample("station", ["variant-a"], station: "Mac"),
        try sample("experiment", ["variant-b"], experiment: "other")
    ]
    let pair = try Comparison.pair(for: a, in: [a, b] + noise)
    #expect(pair.a.id == "a" && pair.b.id == "b")
    #expect(pair.checks(for: a, reference: "ST-1024").allSatisfy { $0.passed })
    #expect(!pair.checks(for: b, reference: "ST-1234").allSatisfy { $0.passed })
    #expect(throws: ClientError.self) { try Comparison.pair(for: a, in: [a] + noise) }
    let second = try sample("second", ["variant-a"])
    #expect(throws: ClientError.self) { try Comparison.pair(for: a, in: [a, b, second]) }
    let shared = try sample("both", ["variant-a", "variant-b"])
    #expect(throws: ClientError.self) { try Comparison.pair(for: shared, in: [shared]) }
}

@Test func restrictDestinations() throws {
    let url = "http://localhost:3000/orders/a%2Fb?token=A%2B%3D#confirm"
    let target = "https://studio.example.test"
    #expect(LinkTarget.preview(url, at: target)?.absoluteString == "https://studio.example.test/orders/a%2Fb?token=A%2B%3D#confirm")
    #expect(LinkTarget.preview(url, at: target + "/different") == nil)
    #expect(LinkTarget.preview(url, at: "http://studio.example.test") == nil)
    #expect(LinkTarget.preview("https://actual.example.test", at: target) == nil)
    #expect(LinkTarget.webURL("mailto:local@example.test") == nil)
    #expect(LinkTarget.webURL("file:///etc/hosts") == nil)
    #expect(throws: ClientError.self) { try Client(server: "http://relay.example.test") }
    #expect(throws: ClientError.self) { try Client(server: "https://user:pass@relay.example.test") }
    #expect(throws: ClientError.self) { try Client(server: "https://relay.example.test?token=dummy") }
    #expect(try Client(server: "http://127.0.0.1:1080").base.port == 1080)
}

@Test func offlineDocument() {
    let html = PreviewDocument.wrap("<strong>Receipt</strong>")
    #expect(html.contains("default-src 'none'"))
    #expect(html.contains("img-src data:"))
    #expect(html.contains("form-action 'none'"))
    #expect(html.contains("base-uri 'none'"))
    #expect(html.contains("<body><strong>Receipt</strong>"))
}

@Test(arguments: ["link.limit", "link.unsupported", "inspection.limit", "inspection.incomplete"])
func incompleteInspectionBlocksLinkAssertions(_ rule: String) throws {
    let a = try sample("a", ["variant-a"], finding: rule)
    let b = try sample("b", ["variant-b"])
    let pair = try Comparison.pair(for: a, in: [a, b])
    let failed = pair.checks(for: a, reference: "").filter { !$0.passed }.map(\.label)
    #expect(failed == ["One link", "HTTPS links"])
}

@Test func fleetCombinesOnlyThisMacOnItsOwnRelay() throws {
    func decode(_ json: String) throws -> ServiceStatus {
        try Client.decoder().decode(ServiceStatus.self, from: Data(json.utf8))
    }
    let relay = try #require(URL(string: "https://fleet.example.test/"))
    let listener = try decode(#"{"mode":"listener","name":"M1-Macbook.local","uploaderID":"up","relayURL":"https://fleet.example.test","relayState":"paused"}"#)
    let status = try decode(#"{"mode":"relay","name":"Fleet","deviceID":"me","workstations":[{"id":"up","name":"M1 Macbook","pending":2},{"id":"twin","name":"M1 Macbook"}],"readers":[{"id":"me","name":"My reader"},{"id":"other","name":"M1 Macbook"}]}"#)
    let paired = try #require(status.localUploader(for: listener, relay: relay))
    let rows = FleetDevice.rows(status: status, local: paired, paused: true, reachable: true)
    #expect(rows.map(\.id) == ["up", "twin", "other"])
    #expect(rows[0].current && rows[0].uploader && rows[0].reader?.id == "me")
    #expect(rows[0].summary == "Uploads paused")
    #expect(rows[0].station.pending == 2)
    #expect(rows[1].reader == nil && !rows[1].paused && !rows[1].current)
    #expect(!rows[2].uploader && !rows[2].current)
    let other = try #require(URL(string: "https://another.example.test"))
    #expect(status.localUploader(for: listener, relay: other) == nil)
    #expect(FleetDevice.rows(status: status, local: nil, paused: false, reachable: true).count == 4)
}

@Test func legacyFleetRecognizesLocalHostnameOnlyWhenUnique() throws {
    let relay = try #require(URL(string: "https://fleet.example.test"))
    let listener = try Client.decoder().decode(ServiceStatus.self, from: Data(#"{"mode":"listener","name":"M1-Macbook.local","relayURL":"https://fleet.example.test","relayState":"connected"}"#.utf8))
    let status = try Client.decoder().decode(ServiceStatus.self, from: Data(#"{"mode":"relay","name":"Fleet","deviceID":"me","workstations":[{"id":"up","name":"M1 Macbook"}],"readers":[{"id":"me","name":"M1 Macbook"}]}"#.utf8))
    #expect(status.localUploader(for: listener, relay: relay)?.id == "up")
    let duplicate = try Client.decoder().decode(ServiceStatus.self, from: Data(#"{"mode":"relay","name":"Fleet","deviceID":"me","workstations":[{"id":"up","name":"M1 Macbook"},{"id":"other","name":"M1 Macbook"}],"readers":[{"id":"me","name":"M1 Macbook"}]}"#.utf8))
    #expect(duplicate.localUploader(for: listener, relay: relay) == nil)
}
