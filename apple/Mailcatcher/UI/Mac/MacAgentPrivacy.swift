#if os(macOS)
import Foundation
import NaturalLanguage

/// Replaces private details with a word in square brackets. The patterns follow
/// `internal/capture/privacy.go`, which reports the same things as findings.
/// It leans towards replacing too much, and still can't catch everything.
struct Redactor: Sendable {
    /// Whole names and single words from the recipient's name.
    let recipient: [String]
    private let others: [String]
    private let codes: [String]

    init(_ message: Message) {
        let to = Self.names(in: message.to), from = Self.names(in: message.from) + Self.names(in: message.replyTo)
        let people = ([message.to] + (message.rcptTo ?? [])).flatMap { Self.find(Self.address, $0) }
        // "priya@…" is a name too, unless it is a shared mailbox.
        let shared: Set = ["login", "team", "help", "support", "info", "noreply", "reply", "quotes", "accounts", "notifications", "hello",
                           "admin", "sales", "billing", "test", "mail", "contact", "office", "user", "example", "postmaster"]
        var known = to + people
        for name in to { known += name.split(separator: " ").map(String.init).filter { $0.count > 2 } }
        for person in people {
            let words = person.prefix { $0 != "@" }.split { !$0.isLetter }.map(String.init)
            known += words.filter { $0.count > 2 && !shared.contains($0.lowercased()) }
        }
        recipient = Self.longestFirst(known)
        others = Self.longestFirst(from)
        // "482 913" and "482913" are the same code.
        let code = (message.action?.code ?? "").filter { $0.isLetter || $0.isNumber }.map(String.init)
        codes = code.isEmpty ? [] : [code.joined(separator: "[ -]?")]
    }

    /// Everything private. Links become their host.
    func clean(_ text: String) -> String {
        var out = secrets(text)
        out = Self.swap(Self.web, out) { URL(string: $0)?.host() ?? "[link]" }
        out = Self.put(Self.address, "[address]", out)
        out = Self.put(Self.longDigits, "[number]", out)
        out = Self.swap(Self.phone, out) { found in
            let digits = found.filter(\.isNumber).count, date = found.range(of: #"^(\d{4}-\d\d-\d\d|\d\d?[-.]\d\d?[-.]\d{4})$"#, options: .regularExpression) != nil
            return 8...15 ~= digits && !date ? "[phone]" : found
        }
        out = Self.put(Self.street, "[street]", out)
        out = Self.hide(recipient + others, "[name]", out)
        return people(out)
    }

    /// Only what could sign someone in or spend their money.
    func secrets(_ text: String) -> String {
        var out = Self.put(Self.privateKey, "[key]", text)
        for rule in [Self.knownKey, Self.namedKey, Self.webToken] { out = Self.put(rule, "[key]", out) }
        out = Self.put(Self.labelled, "$1[key]", out)
        out = Self.swap(Self.random, out) { word in
            word.contains(where: \.isNumber) && word.contains(where: \.isUppercase) && word.contains(where: \.isLowercase) ? "[key]" : word
        }
        out = Self.put(Self.password, "$1[password]", out)
        // Cards first, or a sign-in code's rule could take their first digits.
        out = Self.swap(Self.longDigits, out) { Self.isCard($0) ? "[card]" : $0 }
        for code in codes { out = Self.put(Self.rule("(?<![A-Za-z0-9])\(code)(?![A-Za-z0-9])"), "[code]", out) }
        out = Self.put(Self.code, "$1[code]", out)
        out = Self.put(Self.cardEnding, "$1[digits]", out)
        return Self.put(Self.cardExpiry, "$1[date]", out)
    }

    /// Takes the recipient out and leaves everyone else.
    func withoutRecipient(_ text: String) -> String { Self.hide(recipient, "[recipient]", text) }
    func showsRecipient(_ text: String) -> Bool { withoutRecipient(text) != text }
    func showsSecret(_ text: String) -> Bool { ["[key]", "[card]", "[password]"].contains { secrets(text).contains($0) && !text.contains($0) } }

    /// Keeps the parts of a link that come from a template. A sign-in link's
    /// token sits in its query or in one long part of its path.
    static func link(_ raw: String) -> String {
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme else { return "[link]" }
        guard let host = parts.host else { return scheme + ":…" }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map { part -> String in
            let digits = part.contains(where: \.isNumber), fixed = part.count <= 40 && !part.contains("@") && !part.contains("=")
                && !(part.count > 3 && digits) && (part.count < 16 || part.lowercased() == part)
            return fixed ? String(part) : "…"
        }.joined(separator: "/")
        return scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "") + path + (parts.query != nil || parts.fragment != nil ? "?…" : "")
    }
    static func links(in text: String) -> String { swap(web, text, link) }

    /// Names a person's name list can't know, found by the Mac's own tagger.
    private func people(_ text: String) -> String {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var found: [String] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
            if tag == .personalName, !text[range].contains("[") { found.append(String(text[range])) }
            return true
        }
        return Self.hide(Self.longestFirst(found), "[name]", text)
    }

    // MARK: Patterns

    private static func rule(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static let privateKey = rule(#"-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----[\s\S]*?(?:-----END (?:[A-Z]+ )?PRIVATE KEY-----|\z)"#)
    private static let knownKey = rule(#"\b(?:(?:sk_live_|sk_test_|rk_live_|rk_test_|whsec_|ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|glpat-|xox[abprs]-|xapp-|sk-ant-|sk-proj-|npm_|dop_v1_|shpat_|shpss_|hf_|pypi-)[A-Za-z0-9_\-]{8,}|SG\.[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{16,}|(?:AKIA|ASIA)[A-Z0-9]{16}\b|AIza[A-Za-z0-9_\-]{35}|sk-[A-Za-z0-9]{20,})"#)
    private static let namedKey = rule(#"\b[A-Za-z][A-Za-z0-9]{1,20}_(?:live|test|prod|secret|sk|key)_[A-Za-z0-9_\-]{8,}"#)
    private static let webToken = rule(#"\beyJ[A-Za-z0-9_\-]{8,}(?:\.[A-Za-z0-9_\-]*){1,2}"#)
    private static let labelled = rule(#"(?i)(\b(?:api|access|secret|private|auth|client|signing|webhook|bearer)[ _-]?(?:key|token|secret)s?\b\s*(?:is\b)?\s*[:=]?\s*)[A-Za-z0-9_\-+/=]{16,}"#)
    private static let random = rule(#"(?<![A-Za-z0-9_/.\-])[A-Za-z0-9_\-]{24,}(?![A-Za-z0-9_\-])"#)
    private static let password = rule(#"(?i)(\bpassword\b\s*(?:is\s*:?|:|=)\s*)\S+"#)
    private static let code = rule(#"(?i)((?<!\[)\b(?:code|pin|otp|passcode)\b[^\d\n.\[]{0,24})(?:\d{3}[ -]\d{3}|\d{4,8})\b"#)
    private static let longDigits = rule(#"\b\d(?:[ -]?\d){12,18}\b"#)
    private static let cardEnding = rule(#"(?i)(\b(?:ending|ends|last (?:four|4)(?: digits)?)(?: (?:in|with|is))?:?\s*|[•*x]{2,}[ -]?)\d{4}\b"#)
    private static let cardExpiry = rule(#"(?i)(\bexp(?:iry|ires|iration)?(?: date)?\b[.: ]*)(?:0[1-9]|1[0-2])\s*/\s*(?:20)?\d{2}\b"#)
    private static let web = rule(#"(?i)\bhttps?://[^\s<>"')\]]+"#)
    private static let address = rule(#"[A-Za-z0-9._%+'\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+"#)
    private static let phone = rule(#"(?<![\w$.])(?:\+\d{1,3}[ .-]?(?:\(\d{1,4}\)[ .-]?)?\d{1,4}(?:[ .-]?\d{2,4}){1,4}|\(?0\d{1,4}\)?(?:[ .-]\d{2,4}){1,4}|\(?\d{3}\)?[ .-]\d{3}[ .-]\d{4})(?!\w)"#)
    private static let street = rule(#"\b\d{1,5}[A-Za-z]?(?:/\d{1,5})? (?:[A-Z][\w'’\-]+ ){1,4}(?:Street|St|Road|Rd|Avenue|Ave|Lane|Ln|Drive|Dr|Court|Ct|Place|Pl|Way|Boulevard|Blvd|Parade|Terrace|Crescent|Highway|Hwy|Close|Square|Quay)\b\.?"#)

    static func isCard(_ text: String) -> Bool {
        let digits = text.compactMap(\.wholeNumberValue)
        guard 13...19 ~= digits.count else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let value = item.offset % 2 == 1 ? item.element * 2 : item.element
            return total + (value > 9 ? value - 9 : value)
        }
        return sum % 10 == 0
    }

    private static func names(in header: String) -> [String] {
        find(rule(#"[^<,;]+(?=<)"#), header).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ").union(.whitespacesAndNewlines)) }
            .filter { $0.count > 2 && !$0.contains("@") }
    }

    private static func longestFirst(_ list: [String]) -> [String] { Array(Set(list)).sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count } }

    private static func hide(_ words: [String], _ with: String, _ text: String) -> String {
        words.reduce(text) { out, word in
            put(rule("(?i)(?<![\\p{L}\\p{N}\\[])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{L}\\p{N}\\]])"), with, out)
        }
    }

    private static func put(_ rule: NSRegularExpression, _ with: String, _ text: String) -> String {
        rule.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: with)
    }

    private static func find(_ rule: NSRegularExpression, _ text: String) -> [String] {
        rule.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    private static func swap(_ rule: NSRegularExpression, _ text: String, _ change: (String) -> String) -> String {
        var out = "", last = text.startIndex
        for match in rule.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            out += text[last..<range.lowerBound] + change(String(text[range]))
            last = range.upperBound
        }
        return out + text[last...]
    }
}
#endif
