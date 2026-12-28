#if os(macOS)
import SwiftUI

/// The main window: sidebar, list, reader or a wide view, and an inspector.
struct MacWindow: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacPersonal.self) private var personal
    @Environment(MacState.self) private var state
    let showSettings: (SettingsPage) -> Void

    var body: some View {
        @Bindable var state = state
        GeometryReader { window in
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    if state.showsSidebar {
                        MacSidebar(showSettings: showSettings)
                            .frame(width: Look.sidebarWidth).background(Look.bar).trailingEdge()
                            .transition(.move(edge: .leading))
                    }
                    if !state.wide { MacListColumn(showSettings: showSettings).frame(width: state.listWidth).trailingEdge() }
                    main.frame(maxWidth: .infinity, maxHeight: .infinity).background(Look.base).clipped()
                    if state.showsInspector {
                        Group { if state.place == .fleet { MacStationPanel() } else { MacInspector() } }
                            .frame(width: Look.inspectorWidth).background(Look.bar).leadingEdge()
                            .transition(.move(edge: .trailing))
                    }
                }
                .calm(.timingCurve(0.3, 0.7, 0.2, 1, duration: 0.26), value: state.showsSidebar)
                .calm(.timingCurve(0.3, 0.7, 0.2, 1, duration: 0.26), value: state.showsInspector)
                panel.calm(.timingCurve(0.2, 0.9, 0.3, 1, duration: 0.26), value: state.panel)
                if let toast = state.toast { MacToastView(toast: toast).id(toast.id) }
            }
            .background(Look.base)
            .onChange(of: window.size.width, initial: true) { _, width in if width > 0 { state.width = width } }
        }
        .overlayPreferenceValue(PopAnchors.self) { anchors in PopHost(anchors: anchors) }
        .environment(\.font, .system(size: 13)).foregroundStyle(Look.ink)
        .modifier(InboxSheets())
        .ignoresSafeArea()
        .background(WindowButtons())
        .task(id: mailbox.messages.first?.id) { await data.refresh() }
        .task(id: data.status?.libraryRevision) { await data.refresh() }
        .onChange(of: source, initial: true) { _, source in personal.select(source) }
        .onAppear { data.mailbox = mailbox }
        .task(id: mailbox.canOpenAlerts) { await openAlert() }
    }

    /// A tapped notification opens its email, even one older than the inbox.
    private func openAlert() async {
        guard mailbox.canOpenAlerts, let tap = mailbox.alerts.tap else { return }
        do {
            let message = try await mailbox.openAlert(tap)
            guard !Task.isCancelled, mailbox.alerts.tap == tap else { return }
            state.show(.inbox)
            state.open(message.id)
        } catch {
            guard !Task.isCancelled, mailbox.alerts.tap == tap else { return }
            state.say("This email has expired, or its connection is offline")
        }
        mailbox.alerts.consumed(tap)
    }

    private var source: String { (mailbox.relay ?? mailbox.local)?.base.absoluteString ?? "local" }

    @ViewBuilder private var main: some View {
        if state.compare != nil { MacCompare() } else {
            switch state.place {
            case .mail: MacReader()
            case .journeys: MacJourneys()
            case .templates: MacTemplates()
            case .fleet: MacFleet()
            }
        }
    }

    @ViewBuilder private var panel: some View {
        switch state.panel {
        case .search(let commands): MacSearchPanel(commands: commands)
        case .quickLook(let file, let page): MacQuickLook(file: file, page: page)
        case .update: MacUpdatePanel()
        case .trace(let query): MacTracePanel(query: query)
        case .test(let id): MacTestPanel(messageID: id)
        case .newJourney: MacNewJourneyPanel()
        case .fixes: MacFixesPanel()
        case nil: EmptyView()
        }
    }
}

/// Top row of the leftmost column. Leaves room for the window's own buttons.
struct WindowControlsRow: View {
    @Environment(MacState.self) private var state
    var height: CGFloat = 44
    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 72)
            if state.showsSidebar { Spacer(minLength: 0) }
            IconButton(state.showsSidebar ? "Hide Sidebar" : "Show Sidebar", "sidebar.left") { state.toggleSidebar() }
        }
        .padding(.trailing, state.showsSidebar ? 12 : 0).frame(height: height).background(WindowDrag())
    }
}

/// An empty compact toolbar puts the window's buttons at the mock-up's height
/// while the system keeps drawing and placing them.
private struct WindowButtons: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.toolbar == nil else { return }
            window.toolbar = NSToolbar(identifier: "main")
            window.toolbarStyle = .unifiedCompact
            window.titlebarSeparatorStyle = .none
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Empty space that moves the window, like a title bar.
struct WindowDrag: NSViewRepresentable {
    final class Grip: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> NSView { Grip() }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// `.vh`: the header of Journeys, Templates, Fleet and Compare.
struct WideHeader<Trailing: View>: View {
    @Environment(MacState.self) private var state
    let title: String
    var size: CGFloat = 20
    var back: (() -> Void)?
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 9) {
            if !state.showsSidebar { WindowControlsRow().padding(.leading, -18) }
            if let back { IconButton("Back", "chevron.left", size: 13, action: back) }
            Text(title).type(size, .bold, tracking: -0.45).lineLimit(1).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 18).frame(height: 54).background(WindowDrag()).bottomEdge()
    }
}

struct MacToastView: View {
    @Environment(MacState.self) private var state
    let toast: MacToast
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Look.green)
            Text(toast.text).type(12.5).lineLimit(1)
            if let undo = toast.undo { Button(toast.action) { state.toast = nil; undo() }.buttonStyle(.macLink(12.5)) }
        }
        .padding(.horizontal, 14).padding(.vertical, 9).popCard(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 16)
        .transition(.offset(y: 12).combined(with: .opacity)).accessibilityAddTraits(.updatesFrequently)
    }
}

// MARK: Anchored cards

enum PopEdge: Sendable { case bottom, trailing, end, leading, beside }

struct PopAnchors: PreferenceKey {
    static let defaultValue: [MacPop: Anchor<CGRect>] = [:]
    static func reduce(value: inout [MacPop: Anchor<CGRect>], nextValue: () -> [MacPop: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

extension View {
    /// Marks the control a card points at.
    func popAnchor(_ pop: MacPop) -> some View { anchorPreference(key: PopAnchors.self, value: .bounds) { [pop: $0] } }
}

struct PopHost: View {
    @Environment(MacState.self) private var state
    let anchors: [MacPop: Anchor<CGRect>]

    var body: some View {
        GeometryReader { window in
            if let pop = state.pop, let anchor = anchors[pop] {
                Color.clear.contentShape(.rect).onTapGesture { state.pop = nil }.accessibilityHidden(true)
                PopLayout(target: window[anchor], edge: pop.edge) {
                    MacPopContent(pop: pop).popCard(pop == .filter || pop == .display ? 9 : 12)
                        .onExitCommand { state.pop = nil }
                        .transition(.scale(scale: 0.965).combined(with: .opacity))
                }
                .id(pop)
            }
        }
        .calm(.timingCurve(0.2, 0.9, 0.3, 1, duration: 0.17), value: state.pop)
    }
}

/// Same placement as the mock-up: beside the control, kept 20 points inside
/// the window, flipped above when there's no room below.
private struct PopLayout: Layout {
    let target: CGRect
    let edge: PopEdge
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let limit = ProposedViewSize(width: nil, height: bounds.height - 30), size = view.sizeThatFits(limit)
        var x = target.minX, y = target.maxY + 7
        switch edge {
        case .bottom: break
        case .end: x = target.maxX - size.width
        case .trailing: x = target.maxX + 8; y = target.minY - 16
        case .leading: x = target.minX - size.width - 8; y = target.minY - 16
        case .beside:
            // Next to the part without covering it, wherever there is room.
            y = target.minY - 16
            if target.maxX + 14 + size.width <= bounds.width - 8 { x = target.maxX + 14 }
            else if target.minX - 14 - size.width >= 8 { x = target.minX - 14 - size.width }
            else if target.maxY + 14 + size.height <= bounds.height - 18 { y = target.maxY + 14 }
            else if target.minY - 14 - size.height >= 8 { y = target.minY - 14 - size.height }
        }
        if y + size.height > bounds.height - 18 {
            y = edge == .trailing || edge == .leading || edge == .beside ? bounds.height - 18 - size.height : target.minY - size.height - 7
        }
        // The control can be scrolled out of sight.
        y = min(y, bounds.height - 18 - size.height)
        x = max(8, min(x, bounds.width - size.width - 8))
        view.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + max(8, y)), proposal: limit)
    }
}

extension MacPop {
    var edge: PopEdge {
        switch self {
        case .folder, .listener: .trailing
        case .star, .link, .filter, .display, .journeyStep: .end
        case .environment, .assign, .templateName: .bottom
        case .fix: .beside
        }
    }
}

struct MacPopContent: View {
    let pop: MacPop
    var body: some View {
        switch pop {
        case .folder: MacFolderPop()
        case .star: MacStarPop()
        case .link: MacLinkPop()
        case .environment: MacEnvironmentPop()
        case .assign: MacAssignPop()
        case .filter: MacFilterPop()
        case .display: MacDisplayPop()
        case .listener: MacSimulatorPop()
        case .journeyStep(let index): MacStepPop(index: index)
        case .templateName(let id): MacTemplateNamePop(id: id)
        case .fix: MacFixPop()
        }
    }
}
#endif
