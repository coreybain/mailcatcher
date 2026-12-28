import Foundation

/// What the email's own style blocks and body tag add to its preview. The
/// service has already dropped anything that could load or cover something.
struct MailStyles: Codable, Equatable, Sendable {
    var css: String?
    /// The email's own rules for dark mode.
    var dark: String?
    /// The body tag's own attributes.
    var body: [String: String]?

    /// A style block can't hold a "<", so nothing in one can close it early.
    fileprivate static func block(_ css: String?, _ name: String, _ rest: String = "") -> String {
        guard let css, !css.isEmpty, !css.contains("<") else { return "" }
        return "<style data-mail=\"\(name)\"\(rest)>\(css)</style>"
    }

    fileprivate var attributes: String {
        (body ?? [:]).filter { ["align", "bgcolor", "class", "color", "dir", "id", "lang", "style"].contains($0.key) }.sorted { $0.key < $1.key }.map { key, value in
            " \(key)=\"\(value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;"))\""
        }.joined()
    }
}

enum PreviewDocument {
    /// Important rules in a layer beat the email's own. Many emails make the page
    /// as tall as its window, or stop it scrolling, and neither works here.
    ///
    /// Dark rules wait behind a media query that never matches. The Mac app
    /// turns them on for its dark preview.
    static func wrap(_ fragment: String, _ styles: MailStyles? = nil) -> String {
        """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="no-referrer">
        <style>
        :root { color-scheme: light; background: white; color: #151619 }
        body { font: 16px -apple-system, sans-serif; margin: 0; overflow-wrap: anywhere }
        img { max-width: 100%; height: auto }
        a,button,input,form { pointer-events: none }
        @layer mc { html, body { height: auto !important; min-height: 0 !important; max-height: none !important; overflow: visible !important } }
        </style>\(MailStyles.block(styles?.css, "light"))\(MailStyles.block(styles?.dark, "dark", " media=\"not all\""))</head><body\(styles?.attributes ?? "")>\(fragment)</body></html>
        """
    }
}
