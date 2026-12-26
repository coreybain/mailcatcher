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

private enum ReaderSheet: String, Identifiable {
    case links, tags, comparison, files, inspection
    #if os(iOS)
    case details
    #endif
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
    #if os(macOS)
    @State private var details = false
    @State private var readerWidth: CGFloat = 670
    #endif
    @State private var collapsed = false
    @State private var scrollToTop = false

    private var item: Message { full ?? summary }

    var body: some View {
        VStack(spacing: 0) {
            if full == nil {
                #if os(macOS)
                MacReaderSubject(message: item) { inspect(.checks) }
                #else
                ReaderSubject(title: item.title).lineLimit(3)
                #endif
            }
            if let full {
                #if os(macOS)
                ScrollingMessage(message: full, format: format, collapsed: $collapsed, scrollToTop: scrollToTop) {
                    inspect(.checks)
                }
                .id(format)
                #else
                ScrollingMessage(message: full, format: format, collapsed: $collapsed, scrollToTop: scrollToTop)
                    .id(format)
                #endif
                Divider()
                actions(full)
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
        #if os(macOS)
        .frame(minWidth: 320)
        .inspector(isPresented: $inspector) {
            inspection.inspectorColumnWidth(min: 280, ideal: max(280, min(336, readerWidth - 320)), max: 480)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard width > 0 else { return }
            readerWidth = width
            if inspector && !inspectorFits {
                inspector = false
                sheet = .inspection
            }
        }
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: format) { collapsed = false }
        .toolbar {
            #if os(macOS)
            if #available(macOS 26, *) {
                ToolbarSpacer(.flexible, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) { toolbarTitle }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .principal) { toolbarTitle }
            }
            ToolbarItem(placement: .primaryAction) {
                if showsFormatTabs {
                    Picker("Display", selection: $format) {
                        ForEach(MessageFormat.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }.labelsHidden().pickerStyle(.segmented)
                } else {
                    Menu("Display", systemImage: format.symbol) {
                        formatMenu
                    }.menuIndicator(.hidden).help("Display format")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Inspector", systemImage: "info.circle") {
                    if inspector { inspector = false } else { inspect(tab) }
                }.keyboardShortcut("i", modifiers: .command).help("Show inspector")
            }
            #else
            ToolbarItem(placement: .principal) {
                ReaderToolbarTitle(message: item, collapsed: collapsed,
                                   showDetails: { sheet = .details }, returnToTop: { scrollToTop.toggle() })
            }
            #endif
            ToolbarItem { more }
        }
        .task(id: summary.labels) { await load() }
        .sheet(item: $sheet) { destination in
            switch destination {
            case .links: MessageLinks(message: item)
            case .tags: TagEditor(message: item)
            case .comparison: CompareView(message: item)
            case .files: AttachmentList(message: item)
            case .inspection: SheetFrame(title: "Inspector") { inspection }
            #if os(iOS)
            case .details: ReaderDetails(message: item, editTags: { sheet = .tags }, inspect: { inspect(.checks) })
            #endif
            }
        }
        .alert("Run notifications", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") {}
        } message: { Text(notice ?? "") }
    }

    #if os(macOS)
    // The toolbar spans the reader and the inspector. Reserve room for the
    // format control, inspector, More and the standard window margins.
    private var showsFormatTabs: Bool { readerWidth >= 540 }
    private var inspectorFits: Bool { readerWidth >= 320 + 280 }

    private var toolbarTitle: some View {
        MacReaderTitle(message: item, collapsed: collapsed, returnToTop: { scrollToTop.toggle() },
                       editTags: { sheet = .tags }, inspect: { inspect(.checks) }, details: $details)
            .frame(maxWidth: 380)
            .frame(width: max(148, readerWidth - (showsFormatTabs ? 342 : 165)), alignment: .leading)
    }
    #endif

    @ViewBuilder private func actions(_ message: Message) -> some View {
        HStack(spacing: 18) {
            if let reference = message.reference {
                CopyButton(title: "Copy \(reference)", value: reference).lineLimit(1)
            } else if !message.to.isEmpty {
                CopyButton(title: "Copy recipient", value: message.to)
            } else {
                CopyButton(title: "Copy ID", value: message.id)
            }
            Spacer(minLength: 0)
            if !message.files.isEmpty {
                Button("Attachments", systemImage: "paperclip") { sheet = .files }
                    .labelStyle(.iconOnly).help("Save attachments")
            }
            if !message.addresses.isEmpty {
                Button(message.addresses.count == 1 ? "1 link" : "\(message.addresses.count) links", systemImage: "link") { sheet = .links }
                    #if os(iOS)
                    .labelStyle(.iconOnly)
                    #endif
                    .help("Review link destinations")
            }
            #if os(iOS)
            Button("Inspector", systemImage: "info.circle") { inspect(.checks) }.labelStyle(.iconOnly)
            #endif
        }
        .buttonStyle(.borderless)
        #if os(macOS)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .font(.body.weight(.medium))
        #else
        .controlSize(.large).frame(minHeight: 54).padding(.horizontal, 20)
        #endif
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
            #if os(iOS)
            formatMenu
            #endif
            Button("Edit Tags…", systemImage: "tag") { sheet = .tags }
            Button("Compare A/B…", systemImage: "rectangle.split.2x1") { sheet = .comparison }
            Button("Analytics", systemImage: "chart.bar") { inspect(.analytics) }
            #if os(iOS)
            Button("Message Details", systemImage: "envelope") { sheet = .details }
            #else
            Button("Message Details", systemImage: "envelope") { details = true }
            #endif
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
        #if os(macOS)
        if inspectorFits { inspector = true } else { sheet = .inspection }
        #else
        sheet = .inspection
        #endif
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
            RenderedMail(html: message.html)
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
    #if os(macOS)
    let inspect: () -> Void
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if format == .preview && !message.html.isEmpty {
            #if os(macOS)
            MacScrollingPreview(message: message, collapsed: $collapsed, scrollToTop: scrollToTop, inspect: inspect)
            #else
            RenderedMail(html: message.html, subject: message.title, collapsed: $collapsed, scrollToTop: scrollToTop)
            #endif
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

    #if os(macOS)
    private var bottomPadding: CGFloat { MacReaderSubject.bottomPadding }
    private var subject: some View { MacReaderSubject(message: message, inspect: inspect) }
    #else
    private var bottomPadding: CGFloat { ReaderSubject.bottomPadding }
    private var subject: some View { ReaderSubject(title: message.title) }
    #endif
}
