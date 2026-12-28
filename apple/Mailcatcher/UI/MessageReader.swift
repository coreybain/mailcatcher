import SwiftUI

enum MessageFormat: String, CaseIterable, Identifiable {
    case preview = "Preview", text = "Text", source = "Source"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .preview: "envelope.open"
        case .text: "text.alignleft"
        case .source: "chevron.left.forwardslash.chevron.right"
        }
    }
}

#if os(iOS)
private enum ReaderSheet: String, Identifiable {
    case links, tags, comparison, files, inspection, project, example
    case details
    var id: Self { self }
}

struct MessageReader: View {
    @Environment(Mailbox.self) private var mailbox
    let summary: Message
    @State private var full: Message?
    @State private var failure: String?
    @State private var format: MessageFormat = .preview
    @State private var sheet: ReaderSheet?
    @State private var inspector = false
    @State private var tab: InspectorTab = .checks
    @State private var notice: String?
    @State private var collapsed = false
    @State private var scrollToTop = false

    private var item: Message { full ?? summary }

    var body: some View {
        VStack(spacing: 0) {
            if full == nil {
                ReaderSubject(title: item.title).lineLimit(3)
            }
            if let full {
                PreviewImages(message: full, anchor: full.id, active: format == .preview) { preview, images in
                    ScrollingMessage(message: preview, format: format, collapsed: $collapsed, scrollToTop: scrollToTop)
                        .id(format)
                    Divider()
                    actions(full, images: images)
                }
            } else if let failure {
                ContentUnavailableView {
                    Label("Couldn’t load mail", systemImage: "envelope.badge")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: format) { collapsed = false }
        .toolbar {
            ToolbarItem(placement: .principal) {
                ReaderToolbarTitle(message: item, collapsed: collapsed,
                                   showDetails: { sheet = .details }, returnToTop: { scrollToTop.toggle() })
            }
            ToolbarItem { more }
        }
        .onChange(of: summary.project) { full?.project = summary.project }
        .onChange(of: summary.findings) { full?.findings = summary.findings }
        .task(id: summary.labels) { await load() }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .links: MessageLinks(message: item)
            case .tags: TagEditor(message: item)
            case .project:
                if item.project == "Unsorted" {
                    ProjectEditor(mailbox: mailbox, sender: item.projectSender)
                } else {
                    ProjectEditor(mailbox: mailbox, project: item.project)
                }
            case .example: CompareView(message: item, examples: true)
            case .comparison: CompareView(message: item)
            case .files: AttachmentList(message: item)
            case .inspection: SheetFrame(title: "Inspector") { inspection }
            case .details: ReaderDetails(message: item, editTags: { sheet = .tags }, inspect: { inspect(.checks) })
            }
        }
        .alert("Mailcatcher", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") {}
        } message: { Text(notice ?? "") }
    }


    @ViewBuilder private func actions(_ message: Message, images: ImageOptions?) -> some View {
        HStack(spacing: 18) {
            if let reference = message.reference {
                CopyButton(title: "Copy \(reference)", value: reference).lineLimit(1)
            } else if !message.to.isEmpty {
                CopyButton(title: "Copy recipient", value: message.to)
            } else {
                CopyButton(title: "Copy ID", value: message.id)
            }
            Spacer(minLength: 0)
            if let images { images }
            if !message.files.isEmpty {
                Button("Attachments", systemImage: "paperclip") { sheet = .files }
                    .labelStyle(.iconOnly).help("Save attachments")
            }
            if !message.addresses.isEmpty {
                Button(message.addresses.count == 1 ? "1 link" : "\(message.addresses.count) links", systemImage: "link") { sheet = .links }
                    .labelStyle(.iconOnly)
                    .help("Review link destinations")
            }
            Button("Inspector", systemImage: "info.circle") { inspect(.checks) }.labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .controlSize(.large).frame(minHeight: 54).padding(.horizontal, 20)
    }

    private var formatMenu: some View {
        Picker("Display", selection: $format) {
            ForEach(MessageFormat.allCases) { mode in
                Label(mode.rawValue, systemImage: mode.symbol).tag(mode)
            }
        }.pickerStyle(.inline)
    }

    private var more: some View {
        Menu {
            formatMenu
            if item.projectSender != nil {
                Button(item.project == "Unsorted" ? "Assign sender…" : "Edit senders…", systemImage: "folder.badge.plus") { sheet = .project }
            }
            if mailbox.projectOptions != nil {
                let saved = mailbox.savedIDs.contains(item.id)
                Button(saved ? "Remove from Saved Examples" : "Save as Example", systemImage: saved ? "bookmark.slash" : "bookmark") {
                    Task {
                        do { try await mailbox.projectAction(saved ? .unsave : .save, name: item.project, ids: [item.id]) }
                        catch { notice = error.localizedDescription }
                    }
                }
                Button("Compare with Saved Example…", systemImage: "rectangle.split.2x1") { sheet = .example }
            }
            Button("Edit Tags…", systemImage: "tag") { sheet = .tags }
            Button("Compare A/B…", systemImage: "rectangle.split.2x1") { sheet = .comparison }
            Button("Analytics", systemImage: "chart.bar") { inspect(.analytics) }
            Button("Message Details", systemImage: "envelope") { sheet = .details }
            Button("Delivery Details", systemImage: "list.bullet.rectangle") { inspect(.details) }
            if item.hasRun {
                Menu("Watch Run", systemImage: "bell") {
                    Button("Warnings and Errors") { watch("warning") }
                    Button("Errors Only") { watch("error") }
                    if mailbox.watched[item.watchKey] != nil {
                        Button("Stop Watching", role: .destructive) { watch(nil) }
                    }
                }
            }
            Divider()
            CopyButton(title: "Copy Message ID", value: item.id)
            if full != nil { Button("Save Files…", systemImage: "square.and.arrow.down") { sheet = .files } }
            if let full { CopyButton(title: "Copy Source", value: full.source) }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }.help("More actions")
    }

    private var inspection: some View {
        InspectorView(message: item, tab: $tab)
    }

    private func inspect(_ destination: InspectorTab) {
        tab = destination
        sheet = .inspection
    }

    private func watch(_ threshold: String?) {
        Task {
            do {
                try await mailbox.watch(item, threshold: threshold)
                if threshold != nil { notice = "Mailcatcher will alert you once for this run while the app is checking for new mail." }
            } catch { notice = error.localizedDescription }
        }
    }

    private func load() async {
        failure = nil
        do { full = try await mailbox.message(summary.id) }
        catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}

struct MessageBody: View {
    let message: Message
    let format: MessageFormat
    var body: some View {
        if format == .preview && !message.html.isEmpty {
            RenderedMail(html: message.html, styles: message.styles)
        } else {
            ScrollView {
                MessageText(message: message, format: format)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct MessageText: View {
    let message: Message
    let format: MessageFormat

    var body: some View {
        if format == .preview && message.text.isEmpty {
            ContentUnavailableView("No readable body", systemImage: "envelope.open", description: Text("Choose Source to inspect the original message."))
        } else if format == .text && message.text.isEmpty {
            ContentUnavailableView("No plain-text part", systemImage: "text.alignleft", description: Text("Choose Preview or Source to read this message."))
        } else {
            Text(verbatim: format == .source ? message.source : message.text)
                .font(format == .source ? .system(.callout, design: .monospaced) : .body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
    }
}

struct ScrollingMessage: View {
    let message: Message
    let format: MessageFormat
    @Binding var collapsed: Bool
    let scrollToTop: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if format == .preview && !message.html.isEmpty {
            RenderedMail(html: message.html, styles: message.styles, subject: message.title, collapsed: $collapsed, scrollToTop: scrollToTop)
        } else {
            GeometryReader { viewport in
                let collapseThreshold = bottomPadding
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            subject
                                .id(message.id)
                                .onGeometryChange(for: Bool.self) { geometry in
                                    geometry.frame(in: .named("reader")).maxY <= collapseThreshold
                                } action: { collapsed = $0 }
                            MessageText(message: message, format: format)
                                .frame(minHeight: viewport.size.height, alignment: .top)
                        }
                    }
                    .coordinateSpace(name: "reader")
                    .onChange(of: scrollToTop) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            proxy.scrollTo(message.id, anchor: .top)
                        }
                    }
                }
            }
        }
    }

    private var bottomPadding: CGFloat { ReaderSubject.bottomPadding }
    private var subject: some View { ReaderSubject(title: message.title) }
}
#endif
