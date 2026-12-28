import Foundation
import Testing
@testable import MailcatcherCore

private func routed(_ sender: String, recipient: String = "alex@example.test", subject: String = "Your booking") throws -> Message {
    let message = try sample(sender, [], run: "", project: "Unsorted", subject: subject)
    var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    data["projectSender"] = sender
    data["rcptTo"] = [recipient]
    return try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: data))
}

@Test func rulePriorityAndSuggestions() throws {
    var hotel = ProjectOptions(), accounts = ProjectOptions()
    hotel.domains = ["hotel.test"]
    accounts.recipients = ["billing@example.test"]
    hotel.keywords = ["booking"]
    let match = ProjectMatcher(["Hotel": [], "Accounts": ["bill@hotel.test"]], ["Hotel": hotel, "Accounts": accounts])
    #expect(try match.project(for: routed("bill@hotel.test")) == "Accounts")
    #expect(try match.project(for: routed("one@hotel.test", recipient: "billing@example.test")) == "Hotel")
    #expect(try match.project(for: routed("one@other.test", recipient: "BILLING@example.test")) == "Accounts")
    #expect(try match.project(for: routed("one@other.test")) == "Hotel")
    #expect(try match.project(for: routed("one@sub.hotel.test", subject: "Hello")) == "Unsorted")
    #expect(try match.project(for: sample("kept", [], run: "", project: "Pinned", subject: "Booking")) == "Pinned")
    #expect(try match.project(for: sample("test", [], project: "Test Run", subject: "Booking")) == "Test Run")
    var explicit = try routed("bill@hotel.test")
    explicit.projectHeader = true
    #expect(match.project(for: explicit) == "Unsorted")
    let suggestions = try ProjectMatcher.suggestions(in: [routed("a@hotel.test"), routed("b@hotel.test"), routed("me@else.test")])
    #expect(suggestions.map(\.domain) == ["hotel.test"])
    #expect(suggestions.map(\.count) == [2])
}

@Test func projectChecksAffectAlertsAndQuietHours() throws {
    var prefs = ProjectPreferences()
    prefs.notifications = "issues"
    let original = try sample("id", ["staging"])
    #expect(!prefs.allows(original, hour: 10))
    #expect(original.environmentLabel(nil) == "Staging")
    var options = ProjectOptions()
    options.expectedSender = "other@example.test"
    options.expectedLinkHost = "studio.example.test"
    options.environment = "production"
    let checked = original.checked(for: options)
    #expect(checked.issues.map(\.rule) == ["project.sender", "project.link"])
    #expect(checked.checked(for: options) == checked)
    #expect(checked.checked(for: nil) == original)
    #expect(checked.environmentLabel(options) == "Production")
    prefs.quiet = true
    #expect(!prefs.allows(checked, hour: 23))
    #expect(!prefs.allows(checked, hour: 1))
    #expect(prefs.allows(checked, hour: 7))
    prefs.mutedUntil = .distantFuture
    #expect(!prefs.allows(checked, hour: 10))
    prefs.mutedUntil = .distantPast
    #expect(prefs.allows(checked, hour: 10))
    prefs.notifications = "errors"
    #expect(!prefs.allows(checked, hour: 10))
    prefs.notifications = "off"
    #expect(!prefs.allows(checked, hour: 10))
}

@Test @MainActor func projectPreferencesFollowTheirInbox() throws {
    let key = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: key))
    defer { defaults.removePersistentDomain(forName: key) }
    let library = ProjectLibrary(defaults: defaults)
    library.select("one")
    var value = ProjectPreferences()
    value.pinned = true
    library.set(value, for: "Studio")
    library.mark(["a","b"], read: true)
    library.mark(["a"], read: false)
    library.select("two")
    #expect(!library.preferences(for: "Studio").pinned)
    #expect(library.readIDs.isEmpty)
    library.select("one")
    #expect(library.preferences(for: "Studio").pinned)
    #expect(library.readIDs == ["b"])
}

@Test func decodingOlderProjectSettingsDefaults() throws {
    let settings = try JSONDecoder().decode(ProjectOptions.self, from: Data(##"{"icon":"bolt","color":"#0077cc"}"##.utf8))
    #expect(settings.title("Studio") == "Studio")
    #expect(settings.smtpPort == 0 && !settings.archived && settings.domains.isEmpty)
    let saved = try JSONEncoder().encode(settings)
    #expect(try JSONDecoder().decode(ProjectOptions.self, from: saved) == settings)
}

@Test func latestRunRespectsWorkstationAndItsLocalAlias() throws {
    var prefs = ProjectPreferences()
    let newest = try sample("newest", [], station: "Studio")
    let ordinary = try sample("ordinary", [], run: "", station: "Laptop")
    let local = try sample("local", [], station: "Laptop.local")
    let older = try sample("older", [], station: "Laptop")
    let messages = [newest, ordinary, local, older]
    #expect(prefs.latestRun(in: messages, alias: nil)?.id == newest.id)
    prefs.workstation = "Laptop"
    #expect(prefs.latestRun(in: messages, alias: nil)?.id == older.id)
    #expect(prefs.latestRun(in: messages, alias: ("Laptop.local", "Laptop"))?.id == local.id)
    prefs.workstation = "Laptop.local"
    #expect(prefs.latestRun(in: [newest, ordinary, older], alias: ("Laptop.local", "Laptop"))?.id == older.id)
    #expect(prefs.latestRun(in: [newest, ordinary, older], alias: nil) == nil)
}

@Test func providerRulesPreserveDomainBoundariesAndPriority() throws {
    var group = ProjectOptions(), exact = ProjectOptions()
    group.domains = ["*.quote.cloud"]
    exact.domains = ["news.quote.cloud"]
    let matcher = ProjectMatcher(["All": [], "News": [], "Login": ["login@quote.cloud"]], ["All": group, "News": exact])
    #expect(try matcher.project(for: routed("hi@quote.cloud")) == "All")
    #expect(try matcher.project(for: routed("hi@notquote.cloud")) == "Unsorted")
    #expect(try matcher.project(for: routed("hi@one.two.quote.cloud")) == "All")
    #expect(try matcher.project(for: routed("hi@news.quote.cloud")) == "News")
    #expect(try matcher.project(for: routed("login@quote.cloud")) == "Login")
}
