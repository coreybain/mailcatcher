import Foundation

enum PreviewDocument {
    static func wrap(_ fragment: String) -> String {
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
        </style></head><body>\(fragment)</body></html>
        """
    }
}
