#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import MailcatcherCore

private let start = Date(timeIntervalSince1970: 1_798_000_000)
private func iso(_ date: Date) -> String { date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }

private func mail(_ id: String, _ template: String = "", at offset: Double = 0, run: String = "r42", number: Int? = 42, project: String = "Shop", station: String = "Linux",
                  subject: String = "Hello", to: String = "sam@example.test", text: String = "Body", html: String = "", links: [String] = [], files: [String] = [],
                  size: Int = 4000, layout: String? = nil, messageID: String? = nil, code: String? = nil, findings: [Finding] = []) -> Message {
    Message(id: id, project: project, projectSender: nil, workstation: station, run: run, runName: nil, capturedAt: start.addingTimeInterval(offset), subject: subject,
            from: "shop@example.test", to: to, replyTo: "", mailFrom: "", rcptTo: [to], template: template, experiment: "", tags: nil, headers: nil, text: text, html: html,
            imageHosts: nil, sourceBytes: nil, parts: nil, source: "", size: size, smtpMillis: 1, links: links, images: 0,
            attachments: files.map { Attachment(name: $0, type: $0.hasSuffix("pdf") ? "application/pdf" : "image/png", size: 10, cid: "", data: nil) }, findings: findings,
            messageID: messageID, layout: layout, action: code.map { MailAction(code: $0) }, runNumber: number)
}

private func station(_ id: String, _ version: String? = "0.2.4", managed: Bool? = true, pending: Int? = 0, seen: Date? = start, clear: Date? = start,
                     online: Bool = true, here: Bool = false, reachable: Bool = true) -> FleetStation {
    FleetStation(facts: StationStatus(id: id, name: id, pending: pending, expiredUploads: nil, lastSeen: seen.map(iso), lastSync: clear.map(iso), version: version, managed: managed),
                 online: online, here: here, reachable: reachable)
}

// MARK: Facts

@Test func aFactNobodyReportedIsADashAndNeverZero() {
    let old = station("Old", nil, managed: nil, pending: nil)
    #expect([old.version, old.space, old.today, old.runningFor(), old.waitingText] == Array(repeating: "–", count: 5))
    #expect(station("New").waitingText == "0")
    #expect(FleetStation.bytes(1_200_000_000) == "1.2 GB" && FleetStation.bytes(212_400_000_000) == "212 GB")
}

@Test func aRelayOutageIsNotEveryWorkstationGoingOffline() {
    let quiet = station("Linux", online: false, reachable: false)
    #expect(quiet.summary == "Status unknown" && !quiet.needsAttention)
    #expect(station("Linux", online: false).needsAttention && station("New", clear: nil).summary == "Connecting")
}

// MARK: Updates

@Test func updatePlanOrdersAndExplains() {
    let rows = UpdateRow.plan([station("Done", "0.3.0"), station("Mac", here: true), station("Off", online: false), station("Old", nil, managed: nil),
                               station("Closed", managed: false), station("Ready"), station("Busy")], target: "0.3.0", busy: ["Busy"])
    #expect(rows.map(\.id) == ["Ready", "Mac", "Busy", "Off", "Old", "Closed", "Done"])
    #expect(rows.filter(\.updatable).map(\.id) == ["Ready", "Mac", "Busy"])
    #expect(rows.first { $0.id == "Closed" }?.command == "sudo mcatch service enable-management")
    #expect(rows.first { $0.id == "Old" }?.command == "sudo mcatch service update")
    #expect(rows.first { $0.id == "Off" }?.command == nil)
    #expect(UpdateRow.plan([station("Mac", here: true)], target: "0.3.0", bundled: "Mac")[0].kind == .bundled)
    #expect(UpdateRow.plan([station("A", reachable: false)], target: "0.3.0")[0].kind == .unknown)
    #expect(FleetVersion("0.10.0")! > FleetVersion("0.9.9")! && FleetVersion("dev") == nil)
}

@MainActor private final class FakeFleet {
    var log = [String]()
    var scripts: [String: [String]]
    var onSend: (String) -> Void = { _ in }
    init(_ scripts: [String: [String]]) { self.scripts = scripts }
    func command(_ id: String) -> FleetCommand {
        let state = scripts[id]!.count > 1 ? scripts[id]!.removeFirst() : scripts[id]![0]
        return FleetCommand(id: "c", workstation: id, kind: "update", state: state, from: "0.2.4", to: "0.3.0")
    }
    func service(patience: Int = 50) -> UpdateRun.Service {
        .init(send: { self.log.append($0); self.onSend($0); return self.command($0) }, poll: { self.command($0.workstation) }, pause: { await Task.yield() }, ending: { "Finished" }, patience: patience)
    }
}
private let queue = ["A", "B", "C"].map { UpdateRun.Item(id: $0, name: $0) }

@MainActor @Test func updatesRunOneAtATimeInOrder() async {
    let fleet = FakeFleet(["A": ["queued", "waiting", "done"], "B": ["downloading", "lost", "done"], "C": ["done"]]), run = UpdateRun()
    await run.start(queue, fleet.service())
    #expect(fleet.log == ["A", "B", "C"] && queue.allSatisfy { run.progress[$0.id]?.succeeded == true })
    #expect(run.summary == "Finished" && !run.running)
}

@MainActor @Test func aFailedUpdateStopsTheRest() async {
    let fleet = FakeFleet(["A": ["done"], "B": ["restoring", "lost", "restored"], "C": ["done"]]), run = UpdateRun()
    await run.start(queue, fleet.service())
    #expect(fleet.log == ["A", "B"] && run.progress["C"]?.phase == .skipped && run.progress["B"]?.retry == true)
    #expect(run.summary == "Stopped after B. C wasn’t changed.")
}

@MainActor @Test func stopWaitsForTheCurrentOne() async {
    let fleet = FakeFleet(["A": ["downloading", "restarting", "done"], "B": ["done"], "C": ["done"]]), run = UpdateRun()
    fleet.onSend = { _ in run.stop() }
    await run.start(queue, fleet.service())
    #expect(fleet.log == ["A"] && run.progress["A"]?.succeeded == true && run.summary == "Stopped. B and C weren’t changed.")
}

@MainActor @Test func aLostWorkstationIsNeverCalledRestored() async {
    let fleet = FakeFleet(["A": ["restarting", "lost"], "B": ["done"], "C": ["done"]]), run = UpdateRun()
    await run.start(queue, fleet.service(patience: 5))
    let lost = run.progress["A"]!
    #expect(lost.state == "lost" && lost.settled && UpdateRun.text(lost, waiting: "") == "Not answering. Can’t confirm its version yet")
    #expect(fleet.log == ["A"])
}

@Test func theLastLineSaysWhoIsLeft() {
    let done = station("A", "0.3.0"), off = station("B", online: false)
    #expect(UpdateRun.finished(UpdateRow.plan([done, done, done, done], target: "0.3.0"), target: "0.3.0") == "All four workstations are on 0.3.0.")
    #expect(UpdateRun.finished(UpdateRow.plan([done, off, off], target: "0.3.0"), target: "0.3.0") == "Done. Offline workstations are still on 0.2.4.")
}

// MARK: Outages

@Test func eachOutageAlertsOnce() throws {
    var tracker = OutageTracker()
    func check(_ list: [FleetStation], _ minute: Double) -> [StationAlert] { tracker.check(list, now: start.addingTimeInterval(minute * 60)) { _ in StationAlerts() } }
    let quiet = station("Linux", pending: 12, online: false)
    #expect(check([station("Linux")], 0).isEmpty && check([quiet], 4).isEmpty)
    let alert = try #require(check([quiet], 5).first)
    #expect(alert.title == "Linux stopped reporting" && alert.body.hasSuffix(", with 12 emails waiting to upload."))
    #expect(check([quiet], 6).isEmpty && check([quiet], 60).isEmpty)
    // A restart of the app keeps its memory of the outage.
    tracker = try JSONDecoder().decode(OutageTracker.self, from: JSONEncoder().encode(tracker))
    #expect(check([quiet], 61).isEmpty && check([quiet], 70).isEmpty)
    let back = station("Linux", seen: start.addingTimeInterval(4200))
    #expect(check([back], 70).isEmpty && check([back], 76).count == 1)
}

@Test func theRelaysOwnOutageStaysSilent() {
    var tracker = OutageTracker()
    let fleet = [station("A"), station("B")]
    func check(_ list: [FleetStation], _ minute: Double) -> Int { tracker.check(list, now: start.addingTimeInterval(minute * 60)) { _ in StationAlerts() }.count }
    #expect(check(fleet, 0) == 0)
    tracker.relayLost()
    #expect(check(fleet, 30) == 0 && check(fleet, 32) == 0)
    // Still quiet five minutes after the relay came back. That is news.
    #expect(check(fleet, 35) == 2)
}

@Test func aLongQueueAlertsUntilItEmpties() {
    var tracker = OutageTracker()
    func check(_ pending: Int, queue: Bool = true) -> [StationAlert.Kind] { tracker.check([station("A", pending: pending)], now: start) { _ in StationAlerts(queue: queue) }.map(\.kind) }
    #expect(check(25).isEmpty && check(26, queue: false).isEmpty && check(26) == [.queue] && check(40).isEmpty && check(24).isEmpty && check(30).isEmpty)
    #expect(check(0).isEmpty && check(30) == [.queue])
}

@Test func onlyOurOwnAlertsOpenAWorkstation() {
    let alert = StationAlert(station: "abc", kind: .found, title: "", body: "", message: "m1")
    #expect(StationTap(userInfo: alert.userInfo)?.message == "m1")
    #expect(StationTap(userInfo: ["messageId": "m1", "workstation": "abc"]) == nil && StationTap(userInfo: ["workstationAlert": "silent", "workstation": "../x"]) == nil)
}

// MARK: Find Missing Email

private let search = TraceSearch(words: "sam@example.test", span: .recent, began: start)
private func look(_ stations: [FleetStation], _ messages: [Message] = [], uploaded: Set<String> = [], relay: Bool? = true, held: [String: Int] = [:], trashed: Set<String> = [], after: Double = 1) -> TraceReport {
    TraceReport.look(search, .init(stations: stations, messages: messages, uploaded: uploaded, trashed: trashed, relayAnswers: relay, held: held), now: start.addingTimeInterval(after))
}

@Test func noMatchNeedsAReportFromAfterTheSearch() {
    let fresh = station("A", clear: start.addingTimeInterval(1)), stale = station("B", clear: start.addingTimeInterval(-1))
    #expect(look([fresh]).outcome == .nowhere && look([fresh]).title == "No workstation captured it")
    #expect(look([fresh, stale]).outcome == .looking)
    let later = look([fresh, stale], after: 60)
    #expect(later.outcome == .unsure(["B"]) && later.rows[1].text.hasPrefix("Can’t tell yet"))
    #expect(look([station("A", pending: 3, clear: nil)]).outcome == .unsure(["A"]))
}

@Test func anOfflineWorkstationMayStillHaveIt() {
    let report = look([station("A", clear: start.addingTimeInterval(1)), station("Linux", pending: 12, online: false)])
    #expect(report.title == "It may still be on Linux" && report.outcome == .unsure(["Linux"]) && report.rows[1].tone == .warn)
    #expect(report.hops.map(\.mark) == [.unseen, .unseen, .held, .none, .none] && report.rows[1].text.hasSuffix("with 12 emails waiting to upload"))
}

@Test func theTrailFinishesWhenItReturns() {
    let back = look([station("Linux", pending: 9)], held: ["Linux": 12])
    #expect(back.title == "Linux is back" && back.rows[0].text == "Back online, uploading 9 emails")
    let found = look([station("Linux", clear: start.addingTimeInterval(1))], [mail("m1", at: -60)], uploaded: ["m1"], held: ["Linux": 12])
    #expect(found.outcome == .found("m1") && found.title == "Found it")
    let empty = look([station("Linux", clear: start.addingTimeInterval(1))], held: ["Linux": 12])
    #expect(empty.outcome == .nowhere && empty.rows[0].text == "Uploaded 12 emails, no match")
}

@Test func foundMailSaysWhereItIs() {
    let fleet = [station("Linux", clear: start.addingTimeInterval(1))]
    #expect(look(fleet, [mail("m1", at: -60)], uploaded: ["m1"]).title == "It’s in your inbox")
    #expect(look(fleet, [mail("m1", at: -60)]).hops[2] == .init(mark: .held, text: "Waiting"))
    #expect(look(fleet, [mail("m1", at: -60)], uploaded: ["m1"], trashed: ["m1"]).outcome == .trashed)
    #expect(look(fleet, [mail("m1", at: -5000)], uploaded: ["m1"]).outcome == .nowhere)
    #expect(look([station("Linux", online: false, reachable: false)], relay: false).outcome == .unsure([]))
}

// MARK: Journeys

private func judge(_ steps: [JourneyStep], _ messages: [Message], at now: Double, waiting: Int = 0, online: Bool = true, clear: Double? = nil, arrivals: [String: Double] = [:], horizon: Double? = nil, relay: Bool = true) -> [StepResult] {
    let witness = JourneyWitness(name: "Linux", online: online, waiting: waiting, clear: start.addingTimeInterval(clear ?? now), seen: start)
    return JourneyCheck.evaluate(steps, in: JourneyRun.all(in: messages)[0], .init(witnesses: [witness], arrivals: arrivals.mapValues { start.addingTimeInterval($0) },
                                 horizon: horizon.map { start.addingTimeInterval($0) }, relayAnswers: relay, now: start.addingTimeInterval(now)))
}
private let steps = [JourneyStep(title: "Created", template: "created"), JourneyStep(title: "Receipt", template: "receipt")]

@Test func aStepWaitsThenRunsLateThenGoesMissing() {
    let sent = [mail("a", "created")]
    #expect(judge(steps, sent, at: 10)[1].state == .waiting)
    #expect(judge(steps, sent, at: 40)[1].state == .overdue && judge(steps, sent, at: 40)[1].title == "Overdue by 10 seconds")
    #expect(judge(steps, sent, at: 90)[1].state == .missing && judge(steps, sent, at: 90)[0].state == .received)
    // Its last report was before the due time, so nobody can rule it out yet.
    #expect(judge(steps, sent, at: 90, clear: 20)[1].state == .overdue)
}

@Test func mailHeldElsewhereMeansCantTell() {
    let sent = [mail("a", "created")]
    #expect(judge(steps, sent, at: 90, waiting: 1, clear: 20)[1].detail == "Linux has 1 email waiting to upload.")
    #expect(judge(steps, sent, at: 90, online: false, clear: 20)[1].state == .unknown)
    #expect(judge(steps, sent, at: 90, clear: 20, relay: false)[1].detail == "The relay isn’t answering.")
    #expect(judge(steps, sent, at: 90, horizon: 1)[1].state == .unknown)
    // Offline now, but it reported an empty queue after the email was due.
    #expect(judge(steps, sent, at: 90, waiting: 1, online: false, clear: 31)[1].state == .missing)
}

@Test func latenessUsesCaptureTimeNotUploadTime() {
    let sent = [mail("a", "created"), mail("b", "receipt", at: 14)]
    let late = judge(steps, sent, at: 90, arrivals: ["b": 52])[1]
    #expect(late.state == .uploadedLate && late.asExpected && late.detail == "Linux captured it at +14 s. The upload reached the relay at +52 s.")
    #expect(judge(steps, sent, at: 90, arrivals: ["b": 20])[1].state == .received)
    let slow = judge(steps, [mail("a", "created"), mail("b", "receipt", at: 42)], at: 90)[1]
    #expect(slow.state == .sentLate && !slow.asExpected)
}

@Test func countsFollowTheRule() {
    let twice = [mail("a", "created"), mail("b", "receipt", at: 1, messageID: "x"), mail("c", "receipt", at: 1.4, messageID: "y")]
    let many = judge(steps, twice, at: 90)[1]
    #expect(many.label == "Received twice" && many.detail == "Expected once. Two captures, 0.4 seconds apart, with different Message-IDs.")
    var rule = steps
    rule[1].times = 0
    #expect(judge(rule, twice, at: 90)[1].state == .received)
    rule[1].times = 2
    #expect(judge(rule, twice, at: 90)[1].state == .received)
    #expect(judge(rule, Array(twice.prefix(2)), at: 10)[1].state == .waiting)
    let once = judge(rule, Array(twice.prefix(2)), at: 90)[1]
    #expect(once.label == "Received once" && once.detail == "Expected twice. Only one capture matched.")
}

@Test func replayingARunTicksItsStepsOffInOrder() throws {
    let run = JourneyRun.all(in: [mail("a", "created"), mail("b", "sent", at: 90), mail("c", "sent", at: 91)])[0]
    let steps = [JourneyStep(title: "Created", template: "created", times: 1, within: 30), JourneyStep(title: "Sent", template: "sent", times: 1, within: 120), JourneyStep(title: "Receipt", template: "receipt", times: 1, within: 30)]
    func labels(_ count: Int) -> [String] {
        let then = run.after(count)
        return JourneyCheck.evaluate(steps, in: then, .init(now: then.messages.last!.capturedAt)).map(\.label)
    }
    #expect(labels(1) == ["Received", "Waiting", "Waiting"])
    #expect(labels(2) == ["Received", "Received", "Waiting"])
    #expect(labels(3) == ["Received", "Received twice", "Waiting"])
    #expect(run.after(0).messages.count == 1 && run.after(1).id == run.id)
}

@Test func runsStayApartAndSummarise() {
    let runs = JourneyRun.all(in: [mail("a", "created", run: "r2", number: 2), mail("b", "created", at: -100, run: "r1", number: 1), mail("c", run: ""), mail("d", "receipt", at: 3, run: "r2", number: 2)])
    #expect(runs.map(\.title) == ["Run 1", "Run 2"] && runs[1].messages.map(\.id) == ["a", "d"])
    let results = judge(steps, [mail("a", "created")], at: 90)
    #expect(JourneyCheck.summary(results, in: runs[1]) == "Run 2: 1 of 2 steps as expected")
    #expect(JourneyCheck.summary(judge(steps, [mail("a", "created")], at: 5), in: runs[1]) == "Run 2: in progress")
}

@Test func aNewJourneyKeepsOrderAndCounts() {
    let run = JourneyRun.all(in: [mail("a", "quote-ready"), mail("b", ""), mail("c", "receipt", at: 40), mail("d", "receipt", at: 41)])[0]
    let drafts = JourneyCheck.drafts(from: run) { $0.template }.map(\.step)
    #expect(drafts.map(\.title) == ["Quote ready", "Receipt"] && drafts.map(\.times) == [1, 2] && drafts.map(\.within) == [30, 120])
}

// MARK: Tests from an email

/// Runs the text through a real shell with a stand-in for mcatch.
private func shell(_ script: String) throws -> [String] {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tool = folder.appending(path: "mcatch")
    try "#!/bin/sh\nif [ \"$1\" = run ]; then while [ \"$1\" != -- ]; do shift; done; shift; exec \"$@\"; fi\nfor a in \"$@\"; do printf '%s\\n' \"$a\" >> \"$LOG\"; done\necho '{\"message\":\"m1\"}'\n".write(to: tool, atomically: true, encoding: .utf8)
    try "#!/bin/sh\nexit 0\n".write(to: folder.appending(path: "npm"), atomically: true, encoding: .utf8)
    try "#!/bin/sh\ncat >/dev/null\necho m1\n".write(to: folder.appending(path: "jq"), atomically: true, encoding: .utf8)
    for name in ["mcatch", "npm", "jq"] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: name).path) }
    let process = Process(), log = folder.appending(path: "log")
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", script]
    process.currentDirectoryURL = folder
    process.environment = ["PATH": folder.path + ":/usr/bin:/bin", "LOG": log.path]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
}

@Test(arguments: ["It's $(touch pwned) `id` \"quoted\" \\ ${HOME} !!", "-rf / ; echo '; SH", "'''", "Ünï 😀 #1 & | > <"])
func anySubjectReachesTheShellUnchanged(_ subject: String) throws {
    let test = MailTest(mail("a", "welcome", subject: subject, text: "Hello there friend"))
    let arguments = try shell(test.terminal(["subject", "contains", "text"]))
    #expect(arguments == ["wait", "--subject", subject, "--json", "check", "m1", "--contains", "Hello there friend", "--require-text"])
}

@Test func aSubjectWithALineBreakIsLeftOut() {
    let test = MailTest(mail("a", "welcome", subject: "One\nSH\nrm -rf /"))
    #expect(!test.expectations.contains { $0.id == "subject" } && !test.terminal(["subject"]).contains("rm -rf"))
}

@Test func workflowKeepsGitHubFromExpandingMail() {
    let text = MailTest(mail("a", "welcome", subject: "Hi ${{ secrets.TOKEN }}")).workflow(["subject"])
    #expect(text.contains("${{ '${{' }} secrets.TOKEN }}") && text.hasPrefix("- name: Check welcome\n  run: |\n    mcatch run --project Shop --name welcome -- sh <<'SH'\n"))
    #expect(text.split(separator: "\n").dropFirst(2).allSatisfy { $0.hasPrefix("    ") })
}

@Test func expectationsComeFromTheEmail() {
    let quote = mail("a", "quote-ready", subject: "Your quote", text: "", html: "<style>p{}</style><h1>Your quote is ready</h1><table><tr><td>Wiring</td><td>$2,850</td></tr><tr><td>Total</td><td>$4,620</td></tr></table>",
                     links: ["https://shop.example.test/q/1"], files: ["Quote.pdf", "photo.png"], size: 42_000)
    let test = MailTest(quote)
    #expect(test.expectations.map(\.label) == ["Subject is “Your quote”", "Contains $4,620", "Has 1 link, over HTTPS", "Has a PDF attached", "Is under 60 KB", "Has a plain-text version"])
    #expect(test.expectations.filter { !$0.on }.map(\.id) == ["text"] && test.expectations.filter(\.on).allSatisfy { MailTest.passes($0.rule, quote) })
    let script = test.script(["subject", "contains", "links", "attachment", "size"])
    #expect(script == "ID=$(mcatch wait --subject 'Your quote' --json | jq -r .message)\nmcatch check \"$ID\" \\\n  --contains '$4,620' \\\n  --links 1 --https-only \\\n  --attachment '*.pdf' \\\n  --max-size 60KB")
}

@Test func aSignInCodeIsNeverAnExpectation() {
    let words = MailTest.distinctive(mail("a", text: "482913\nUse this code to finish signing in\n", code: "482913"))
    #expect(words == "Use this code to finish signing in")
}

@MainActor @Test func hoverFindsThePartInTheEmail() async throws {
    let html = "<div><p>Hi</p><table><tr><td>Wiring</td><td>$2,850</td></tr><tr><td>Total</td><td><b>$4,620</b></td></tr></table><a href=\"https://a.test\">Pay</a></div>"
    let view = WKWebView()
    view.loadHTMLString(PreviewDocument.wrap(html), baseURL: nil)
    for _ in 0..<100 where view.isLoading { try await Task.sleep(for: .milliseconds(50)) }
    func find(_ words: String) async throws -> String? { try await view.callAsyncJavaScript(MacTestPanel.finder, arguments: ["words": words], contentWorld: .defaultClient) as? String }
    #expect(try await [find("$4,620"), find(""), find("nowhere")] == ["0.1.0.1", "0.2", nil])
    // Privacy Mode wraps the words. The path has to stay the same.
    _ = try await view.callAsyncJavaScript("for (const t of [...document.querySelectorAll('p,td,b,a')]) t.innerHTML = '<mc-w>' + t.innerHTML + '</mc-w>'; return true", contentWorld: .defaultClient)
    #expect(try await [find("Hi"), find("$4,620")] == ["0.0", "0.1.0.1"])
}

@Test func onlyNewMailOfTheSameKindCounts() {
    let original = mail("a", "welcome", at: -100)
    func next(_ message: Message) -> Bool { MailTest.isNext(message, after: start, known: ["a"], like: original) }
    #expect(next(mail("b", "welcome", at: 2)))
    #expect(!next(mail("a", "welcome", at: 2)) && !next(mail("c", "receipt", at: 2)) && !next(mail("d", "welcome", at: 2, project: "Other")))
    // Captured earlier, uploaded now.
    #expect(!next(mail("e", "welcome", at: -60)))
}
#endif
