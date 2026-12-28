#if os(macOS)
import ImageIO
import PDFKit
import SwiftUI

/// What an attachment can be shown as. Nothing here runs or follows links.
enum FilePreview {
    case pdf(PDFDocument), picture(CGImage, width: Int, height: Int), text(String), locked, none

    private static let words = ["json", "csv", "tsv", "txt", "md", "log", "xml", "yml", "yaml", "ics", "eml", "html", "htm", "css", "js"]

    init(_ file: Attachment) {
        guard let data = file.data, !data.isEmpty else { self = .none; return }
        let type = file.type.lowercased(), kind = (file.fileName as NSString).pathExtension.lowercased()
        if data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil, let document = PDFDocument(data: data) {
            self = document.isLocked ? .locked : document.pageCount > 0 ? .pdf(document) : .none
        } else if let picture = Self.picture(data) { self = picture }
        else if type.hasPrefix("text/") || Self.words.contains(kind) || type.hasSuffix("json") || type.hasSuffix("xml"), let text = Self.read(data) { self = .text(text) }
        else { self = .none }
    }

    /// Decoded no larger than it is shown, so a huge picture can't use up memory.
    private static func picture(_ data: Data) -> FilePreview? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0, width * height < 200_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) else { return nil }
        return .picture(image, width: width, height: height)
    }

    private static func read(_ data: Data) -> String? {
        let part = data.prefix(256 * 1024)
        // Cutting a character in half at the limit shouldn't lose the file.
        guard let text = (0..<4).lazy.compactMap({ String(data: part.dropLast($0), encoding: .utf8) }).first ?? String(data: part, encoding: .isoLatin1), !text.contains("\0") else { return nil }
        return text + (data.count > part.count ? "\n\nOnly the first 256 KB is shown. Save the file to see the rest." : "")
    }

    var pages: Int { if case .pdf(let document) = self { document.pageCount } else { 1 } }

    func detail(_ size: Int) -> String {
        let bytes = "\((Double(size) / 1000).formatted(.number.precision(.fractionLength(0)))) KB"
        return switch self {
        case .pdf(let document): "\(document.pageCount) \(document.pageCount == 1 ? "page" : "pages"), \(bytes)"
        case .picture(_, let width, let height): "\(width) × \(height), \(bytes)"
        default: bytes
        }
    }
}

struct MacQuickLook: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let file: Int
    let page: Int
    @State private var files: [Attachment]?
    @State private var preview: FilePreview?

    var body: some View {
        let current = files.flatMap { $0.indices.contains(file) ? $0[file] : nil }
        Panel(width: 560, height: 472, dim: 0.133, close: close) {
            HStack(spacing: 8) {
                IconButton("Close", "xmark", size: 13, action: close)
                HStack(spacing: 7) {
                    Text(state.privacy ? "Attachment \(file + 1)" : current?.fileName ?? "").bold().lineLimit(1).truncationMode(.middle)
                    if let current, let preview { Text(preview.detail(current.size)).type(11.5).foregroundStyle(Look.muted).fixedSize() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let files, files.count > 1 {
                    Text("\(file + 1) of \(files.count)").type(11.5).monospacedDigit().foregroundStyle(Look.muted).fixedSize()
                    HStack(spacing: 0) {
                        IconButton("Previous File", "chevron.left", size: 13) { move(-1) }.disabled(file == 0)
                        IconButton("Next File", "chevron.right", size: 13) { move(1) }.disabled(file == files.count - 1)
                    }
                }
                Button("Save…") { if let current, let data = current.data { FileSaver.save(data, as: current.fileName, state) } }
                    .buttonStyle(.mac(small: true)).disabled(current?.data == nil)
            }
            .padding(.horizontal, 10).frame(height: 42).bottomEdge()
            Group {
                if state.privacy { HiddenContent("Attachment") } else if let preview, let current { content(preview, current) } else { Spinner().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Look.bar)
        }
        .modifier(KeyWatcher(press: press))
        .task(id: state.selection) {
            guard let source = state.selection, let message = try? await data.load(source) else { return close() }
            files = InboxRules.files(message)
            if files?.isEmpty != false { close() }
        }
        .task(id: Shown(file: file, ready: files != nil)) {
            preview = nil
            if let current { preview = FilePreview(current) }
        }
    }
    private struct Shown: Equatable { let file: Int; let ready: Bool }

    private func close() { state.panel = nil }
    /// What is open now. The key monitor is made once and would remember the
    /// first page.
    private var place: (file: Int, page: Int)? {
        if case .quickLook(let file, let page) = state.panel { (file, page) } else { nil }
    }
    private func move(_ step: Int) {
        guard let place, let files, files.indices.contains(place.file + step) else { return }
        state.panel = .quickLook(file: place.file + step, page: 0)
    }
    private func turn(_ step: Int) {
        guard let place, let preview, (0..<preview.pages).contains(place.page + step) else { return }
        state.panel = .quickLook(file: place.file, page: place.page + step)
    }

    private func press(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        switch event.keyCode {
        case 123: move(-1)
        case 124: move(1)
        case 125: turn(1)
        case 126: turn(-1)
        case 49, 53: close()
        default: return false
        }
        return true
    }

    @ViewBuilder private func content(_ preview: FilePreview, _ file: Attachment) -> some View {
        switch preview {
        case .pdf(let document):
            HStack(spacing: 0) {
                if document.pageCount > 1 { strip(document) }
                PDFPane(document: document, page: min(page, document.pageCount - 1)).accessibilityLabel("Page \(page + 1) of \(document.pageCount)")
            }
        case .picture(let image, _, _):
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: min(500, max(330, CGFloat(image.width) / 4)), maxHeight: 386).clipShape(.rect(cornerRadius: 3))
                .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel(file.fileName)
        case .text(let text): TextPane(text: text, label: file.fileName)
        case .locked: notice("lock", "This PDF needs a password", "Save it to open it in Preview.")
        case .none: notice("doc", "No preview for this kind of file", file.type)
        }
    }

    private func notice(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(Look.muted)
            Text(title).type(14, .bold)
            Text(detail).foregroundStyle(Look.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func strip(_ document: PDFDocument) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(0..<document.pageCount, id: \.self) { index in
                        Button { state.panel = .quickLook(file: file, page: index) } label: { PageThumbnail(document: document, index: index) }
                            .buttonStyle(.plain).frame(width: 60, height: 83).clipShape(.rect(cornerRadius: 3))
                            .overlay { RoundedRectangle(cornerRadius: 3).stroke(index == page ? Look.accent : Look.edge, lineWidth: index == page ? 2.5 : 1) }
                            .accessibilityLabel("Page \(index + 1)").accessibilityAddTraits(index == page ? .isSelected : []).id(index)
                    }
                }
                .padding(.vertical, 12)
            }
            .scrollIndicators(.never)
            .onChange(of: page) { proxy.scrollTo(page) }
        }
        .frame(width: 92).trailingEdge()
    }
}

private struct PageThumbnail: View {
    let document: PDFDocument
    let index: Int
    @Environment(\.displayScale) private var scale
    var body: some View {
        if let page = document.page(at: index) {
            Image(nsImage: page.thumbnail(of: CGSize(width: 60 * max(2, scale), height: 83 * max(2, scale)), for: .cropBox)).resizable().scaledToFit()
                .frame(width: 60, height: 83).background(.white)
        }
    }
}

/// One page at a time. Pinch to look closer.
private struct PDFPane: NSViewRepresentable {
    let document: PDFDocument
    let page: Int

    /// A PDF can carry links and actions. None of them do anything here.
    final class Quiet: PDFView {
        override func perform(_ action: PDFAction) {}
        override func layout() { super.layout(); fit() }
        var fitted: CGSize = .zero
        func fit() {
            guard bounds.size != fitted, bounds.width > 60, let page = currentPage else { return }
            fitted = bounds.size
            let paper = page.bounds(for: displayBox).size, turned = page.rotation % 180 != 0
            let size = turned ? CGSize(width: paper.height, height: paper.width) : paper
            let fit = min((bounds.width - 60) / max(1, size.width), min(326, bounds.height - 40) / max(1, size.height))
            minScaleFactor = fit
            maxScaleFactor = fit * 6
            scaleFactor = fit
        }
    }

    final class Coordinator: NSObject, PDFViewDelegate {
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Quiet {
        let view = Quiet()
        view.delegate = context.coordinator
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.autoScales = false
        view.backgroundColor = NSColor(Look.bar)
        view.pageShadowsEnabled = true
        return view
    }

    func updateNSView(_ view: Quiet, context: Context) {
        if view.document !== document { view.document = document; view.fitted = .zero }
        if let next = document.page(at: page), view.currentPage !== next { view.go(to: next); view.fitted = .zero }
        view.fit()
    }
}
#endif
