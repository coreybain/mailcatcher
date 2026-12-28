#if os(macOS)
import Foundation
import Testing
@testable import MailcatcherCore

/// Builds a message from only the fields a test cares about.
private func mail(_ id: String, _ changes: [String: Any] = [:]) throws -> Message {
    var fields: [String: Any] = [
        "id": id, "project": "QuoteCloud", "workstation": "BB Studio", "run": "", "experiment": "", "template": "", "tags": [String](),
        "capturedAt": "2026-12-28T10:34:18.204Z", "subject": "Quote accepted", "from": "Quotes <quotes@quote.cloud>", "to": "dana@harbour.test",
        "projectSender": "quotes@quote.cloud", "rcptTo": ["dana@harbour.test"], "mailFrom": "", "replyTo": "", "headers": NSNull(), "source": "",
        "html": "", "text": "", "links": [String](), "images": 0, "smtpMillis": 1, "size": 1, "attachments": NSNull(), "findings": [[String: String]]()
    ]
    fields.merge(changes) { $1 }
    return try Client.decoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: fields))
}
private func file(_ name: String, _ type: String, cid: String = "") -> [String: Any] { ["name": name, "type": type, "size": 1, "cid": cid] }
private func finding(_ severity: String) -> [String: String] { ["rule": "r", "severity": severity, "location": "", "message": "", "fix": ""] }

struct InboxStateTests {
    // MARK: Stacks

    @Test(arguments: [
        ("project", "Billing"), ("projectSender", "other@quote.cloud"), ("subject", "Quote accepted "), ("workstation", "M1"),
        ("run", "42"), ("template", "quote-accepted"), ("experiment", "totals")
    ])
    func differentMailNeverSharesARow(_ field: String, _ value: String) throws {
        #expect(try Stacks.group([mail("a"), mail("b", [field: value])]).count == 2)
    }

    @Test func recipientsAndVariantsStayApartButOrdinaryTagsDoNot() throws {
        let base = try mail("a", ["rcptTo": ["b@x.test", "A@x.test"]])
        #expect(try Stacks.group([base, mail("b", ["rcptTo": ["a@x.test", "b@x.test"]])]).count == 1)
        #expect(try Stacks.group([base, mail("b", ["rcptTo": ["a@x.test"]])]).count == 2)
        #expect(try Stacks.group([mail("a", ["tags": ["variant-a"]]), mail("b", ["tags": ["variant-b"]])]).count == 2)
        #expect(try Stacks.group([mail("a", ["tags": ["checkout"]]), mail("b", ["tags": ["smoke"]])]).count == 1)
    }

    @Test func aTemplateStacksDifferentSubjectsAndKeepsTheOrder() throws {
        let list = try [mail("3", ["template": "sign-in", "subject": "One"]), mail("2", ["subject": "Between"]), mail("1", ["template": "sign-in", "subject": "Two"])]
        let stacks = Stacks.group(list)
        #expect(stacks.map { $0.messages.map(\.id) } == [["3", "1"], ["2"]])
        #expect(Stacks.group(list, stacking: false).map(\.id) == ["3", "2", "1"])
        // The row keeps its identity when an email joins it.
        #expect(try Stacks.group([mail("4", ["template": "sign-in"])] + list)[0].id == stacks[0].id)
    }

    private func sent(_ seconds: [Double], digest: String = "d") throws -> [Message] {
        try seconds.enumerated().map { index, second in
            try mail("m\(index)", ["digest": digest, "capturedAt": Date(timeIntervalSince1970: 1_800_000_000 + second).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))])
        }
    }

    @Test(arguments: [
        ([0, 0.42, 1.19], 3), ([0, 1.9], 2), ([0, 2.5], 0), ([0, 4, 8], 3), ([0, 30, 60], 0), ([0, 60, 61], 2), ([0], 0)
    ] as [([Double], Int)])
    func duplicatesNeedAShortBurst(_ seconds: [Double], _ size: Int) throws {
        #expect(try (Stacks.bursts(in: sent(seconds).reversed()).first?.messages.count ?? 0) == size)
    }

    @Test func duplicatesNeedTheSameContentAndPerson() throws {
        let copies = try sent([0, 0.42, 1.19]), burst = try #require(Stacks.burst(around: copies[1], in: copies))
        #expect(burst.messages.map(\.id) == ["m0", "m1", "m2"] && burst.label == "3 in 1.2 s")
        #expect(Stacks.burst(around: copies[1], in: copies, separate: ["d"]) == nil)
        #expect(try Stacks.bursts(in: [sent([0])[0], sent([1], digest: "other")[0]]).isEmpty)
        #expect(try Stacks.bursts(in: [mail("a"), mail("b")]).isEmpty)
        let stranger = try mail("x", ["digest": "d", "rcptTo": ["sam@westlake.test"], "capturedAt": "2027-01-15T08:00:00.500Z"])
        #expect(Stacks.burst(around: stranger, in: copies + [stranger]) == nil)
    }

    @Test func onlyTheSamePersonsNewerCodeIsOffered() throws {
        let old = try mail("old", ["action": ["code": "111 111"]])
        let newer = try mail("new", ["action": ["code": "222 222"], "capturedAt": "2026-12-28T10:35:00Z"])
        let other = try mail("other", ["action": ["code": "333 333"], "rcptTo": ["sam@westlake.test"], "capturedAt": "2026-12-28T10:36:00Z"])
        #expect(Stacks.newerCode(than: old, in: [other, newer, old])?.id == "new")
        #expect(Stacks.newerCode(than: newer, in: [other, newer, old]) == nil)
        #expect(try Stacks.ending(mail("a", ["messageID": "176.99-C09E@quote.cloud"])) == "c09e")
    }

    // MARK: Folders

    private let context = InboxContext(corrections: ["Billing\nubuntu": "Production"], alias: (local: "bb.local", fleet: "BB Studio"), starred: ["starred"], saved: ["saved"], read: ["read"])

    @Test func folderRulesMatchAllOrAny() throws {
        let warned = try mail("a", ["findings": [finding("warning")]]), pdf = try mail("b", ["attachments": [file("q.pdf", "application/pdf")]])
        var folder = SmartFolder(rules: ["Checks": "Has warnings", "Attachment": "Has a file"])
        #expect(!InboxRules.matches(warned, folder, context) && !InboxRules.matches(pdf, folder, context))
        folder.any = true
        #expect(InboxRules.matches(warned, folder, context) && InboxRules.matches(pdf, folder, context))
        #expect(try !InboxRules.matches(mail("c"), folder, context))
        #expect(try InboxRules.matches(mail("c"), SmartFolder(rules: ["Kind": "Any"]), context))
        #expect(try !InboxRules.matches(mail("c"), SmartFolder(rules: ["Something newer": "Yes"]), context))
    }

    @Test(arguments: [
        ("Kind", "Sign-in", ["subject": "Reset your password"], true), ("Kind", "Sign-in", ["subject": "Signed contract"], false),
        ("Kind", "Billing", ["template": "invoice", "subject": "Hello"], true), ("Kind", "Quote", ["template": "invoice", "subject": "Your quote"], false),
        ("Environment", "Production", ["project": "Billing", "workstation": "ubuntu"], true), ("Environment", "Unknown", [:], true),
        ("Checks", "Passed", [:], true), ("Workstation", "BB Studio", ["workstation": "bb.local"], true), ("Project", "QuoteCloud", [:], true)
    ] as [(String, String, [String: String], Bool)])
    func eachRule(_ rule: String, _ value: String, _ fields: [String: String], _ expected: Bool) throws {
        #expect(try InboxRules.matches(mail("a", fields), SmartFolder(rules: [rule: value]), context) == expected)
    }

    @Test func aNamedDesignCoversEveryEmailThatUsesIt() throws {
        var named = context
        named.templates = ["QuoteCloud\nL1": "invoice"]
        let folder = SmartFolder(rules: ["Kind": "Billing"])
        #expect(try InboxRules.matches(mail("a", ["layout": "L1", "subject": "Hello"]), folder, named))
        #expect(try !InboxRules.matches(mail("a", ["layout": "L1", "subject": "Hello", "project": "Studio"]), folder, named))
    }

    @Test func aServiceThatFindsCodesDecidesWhatSignInMeans() throws {
        var knowing = context
        knowing.knowsActions = true
        let folder = SmartFolder(rules: ["Kind": "Sign-in"])
        #expect(try !InboxRules.matches(mail("a", ["subject": "Your password was changed"]), folder, knowing))
        #expect(try InboxRules.matches(mail("a", ["action": ["link": "https://x.test"]]), folder, knowing))
    }

    @Test func picturesInsideAnEmailAreNotFiles() throws {
        let inline = try mail("a", ["attachments": [file("logo.png", "image/png", cid: "logo")]])
        #expect(!InboxRules.matches(inline, SmartFolder(rules: ["Attachment": "Has a file"]), context))
        #expect(!InboxRules.contains(inline, "logo.png", context))
    }

    @Test func aSavedSearchKeepsItsWordsPlaceAndFilters() throws {
        var filters = InboxFilters(run: .test(station: "BB Studio", id: "42"), tags: ["checkout"], saved: true, station: "BB Studio", environment: "Unknown")
        let folder = InboxRules.folder(name: "accepted", search: "accepted", scope: .project("QuoteCloud"), filters: filters, unread: true, issues: true, folders: [])
        let fields: [String: Any] = ["run": "42", "tags": ["checkout", "smoke"], "findings": [finding("error")]]
        #expect(try InboxRules.matches(mail("saved", fields), folder, context))
        for (key, value) in ["run": "43", "tags": ["smoke"], "findings": [], "workstation": "M1", "project": "Billing", "subject": "Quote sent", "links": ["http://localhost:3000"]] as [String: Any] {
            #expect(try !InboxRules.matches(mail("saved", fields.merging([key: value]) { $1 }), folder, context), "\(key) was forgotten")
        }
        #expect(try !InboxRules.matches(mail("unsaved", fields), folder, context))
        // It survives being written and read back.
        #expect(try JSONDecoder().decode(SmartFolder.self, from: JSONEncoder().encode(folder)) == folder)
        filters = InboxFilters(run: .ordinary)
        let ordinary = InboxRules.folder(name: "x", search: "", scope: .starred, filters: filters, unread: false, issues: false, folders: [])
        #expect(try InboxRules.matches(mail("starred"), ordinary, context) && !InboxRules.matches(mail("starred", ["run": "1"]), ordinary, context))
        #expect(try !InboxRules.matches(mail("plain"), ordinary, context))
    }

    @Test func aSearchSavedInAFolderOutlivesIt() throws {
        let parent = SmartFolder(name: "PDFs", any: true, rules: ["Attachment": "Has a PDF", "Checks": "Has warnings"])
        let child = InboxRules.folder(name: "q", search: "quote", scope: .folder(parent.id), filters: InboxFilters(), unread: false, issues: false, folders: [parent])
        #expect(try InboxRules.matches(mail("a", ["attachments": [file("Q.PDF", "application/octet-stream")]]), child, context))
        #expect(try !InboxRules.matches(mail("a"), child, context))
    }

    @Test func foldersFromBeforeThisVersionStillOpen() throws {
        let old = Data(#"{"id":"x","name":"Old","any":false,"rules":{"Kind":"Quote"},"unread":false,"issues":true}"#.utf8)
        let folder = try JSONDecoder().decode(SmartFolder.self, from: old)
        #expect(folder.issues && folder.inside == nil && folder.search == nil)
    }

    // MARK: Search

    @Test(arguments: ["accepted quote", "dana@harbour", "QUOTES@", "bb studio", "quotecloud", "Q-2041.pdf", "café"])
    func searchCoversEveryPart(_ words: String) throws {
        let message = try mail("a", ["subject": "Quote accepted at the cafe", "attachments": [file("Quote-Q-2041.pdf", "application/pdf")]])
        #expect(InboxRules.contains(message, words, context))
        #expect(!InboxRules.contains(message, words + " zebra", context))
    }

    @Test func severalWordsHaveToStartOne() throws {
        #expect(try InboxRules.contains(mail("a"), "bb st", context))
        #expect(try !InboxRules.contains(mail("a", ["project": "Webbuildr", "workstation": "M1"]), "bb st", context))
        #expect(try InboxRules.contains(mail("a", ["project": "Webbuildr"]), "bbuil", context))
    }

    @Test func filtersAreOfferedOncePerKind() {
        let stations = ["BB Studio", "Yoshi Studio"], projects = ["Studio", "Billing"]
        #expect(SearchToken.offers(for: "bb st", chosen: [], stations: stations, projects: projects, context) == [.station("BB Studio")])
        #expect(SearchToken.offers(for: "studio", chosen: [.station("BB Studio")], stations: stations, projects: projects, context) == [.project("Studio")])
        #expect(SearchToken.offers(for: "pd", chosen: [], stations: stations, projects: projects, context) == [.pdf])
        #expect(SearchToken.offers(for: "p", chosen: [], stations: stations, projects: projects, context).isEmpty)
    }

    // MARK: Environments

    @Test func environmentReasons() throws {
        var options = ProjectOptions()
        let staging = try mail("a", ["links": ["https://staging.quote.cloud/q/1"], "workstation": "staging-box"])
        let guess = MailEnvironment.of(staging, options: options)
        #expect(guess.name == "Staging" && !guess.confirmed && guess.reason == "The link opens staging.quote.cloud and staging-box is named staging.")
        options.environment = "production"
        let chosen = MailEnvironment.of(staging, options: options, project: "Quotes")
        #expect(chosen.name == "Production" && chosen.confirmed && chosen.reason == "Project Settings sets this for all Quotes mail.")
        let fixed = MailEnvironment.of(staging, options: options, correction: "Development")
        #expect(fixed.name == "Development" && fixed.source == .correction && fixed.reason == "You set this for QuoteCloud mail from staging-box.")
        #expect(try MailEnvironment.of(mail("a", ["links": ["http://127.0.0.1:3000"]]), options: nil).reason == "The link opens 127.0.0.1.")
        #expect(try MailEnvironment.of(mail("a", ["tags": ["production"]]), options: nil).reason == "This email is tagged production.")
    }

    @Test func unknownStaysUnknownAndAddressesStayOut() throws {
        let unknown = try MailEnvironment.of(mail("a", ["links": ["https://quote.cloud"]]), options: nil)
        #expect(unknown.name == "Unknown" && !unknown.confirmed)
        let sender = try MailEnvironment.of(mail("a", ["projectSender": "dana@dev.quote.cloud"]), options: nil)
        #expect(sender.name == "Development" && !sender.reason.contains("dana"))
    }

    // MARK: Privacy and suggestions

    @Test func privateSubjectsNeverUseTheEmailsWords() throws {
        func shown(_ message: Message, _ template: String? = nil) -> String { Privacy.subject(message, hidden: true, template: template, projects: ["QuoteCloud"]) }
        #expect(try shown(mail("a", ["template": "sign-in"])) == "sign-in")
        #expect(try shown(mail("a"), "quote-accepted") == "quote-accepted")
        #expect(try shown(mail("a")) == "Email from QuoteCloud")
        #expect(try shown(mail("a", ["project": "Unsorted", "from": "QuoteCloud <n@quote.cloud>"])) == "Email from QuoteCloud")
        #expect(try shown(mail("a", ["project": "Unsorted", "from": "Dana Okafor <dana@harbour.test>"])) == "Email without a project")
        #expect(try Privacy.subject(mail("a"), hidden: false, template: nil, projects: []) == "Quote accepted")
    }

    @Test func suggestionsNeedOneClearProject() throws {
        let stray: [String: Any] = ["project": "Unsorted", "projectSender": "news@quote.cloud"]
        let list = try [mail("1", stray), mail("2", stray), mail("3", stray.merging(["projectSender": "me@else.test"]) { $1 })]
        let rules = ["QuoteCloud": ["login@quote.cloud"], "Billing": ["pay@billing.test"], "Unsorted": []]
        let found = try #require(ProjectSuggestion.next(in: list, rules: rules, options: [:], hidden: []))
        #expect(found.project == "QuoteCloud" && found.sender == "news@quote.cloud" && found.ids == ["1", "2"])
        #expect(ProjectSuggestion.next(in: list, rules: rules, options: [:], hidden: [found.key]) == nil)
        #expect(ProjectSuggestion.next(in: Array(list.prefix(1)), rules: rules, options: [:], hidden: []) == nil)
        #expect(ProjectSuggestion.next(in: list, rules: rules.merging(["Other": ["x@quote.cloud"]]) { $1 }, options: [:], hidden: []) == nil)
        var archived = ProjectOptions()
        archived.archived = true
        #expect(ProjectSuggestion.next(in: list, rules: rules, options: ["QuoteCloud": archived], hidden: []) == nil)
    }
}
#endif
