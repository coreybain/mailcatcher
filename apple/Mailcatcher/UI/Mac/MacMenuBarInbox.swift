#if os(macOS)
import SwiftUI

struct MacMenuBarIcon: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    var body: some View {
        let fresh = mailbox.messages.first.map { $0.capturedAt > state.inbox.seen && !mailbox.projectLibrary.readIDs.contains($0.id) } ?? false
        Image(systemName: fresh ? "envelope.badge" : "envelope").accessibilityLabel(fresh ? "Mailcatcher, new mail" : "Mailcatcher")
    }
}

struct MacMenuBarInbox: View {
    @Inbox private var inbox
    /// Brings the main window forward.
    let open: () -> Void

    var body: some View {
        @Bindable var state = inbox.state
        let stacks = Stacks.group(inbox.all, stacking: state.stacking).prefix(5)
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text("Latest mail").type(14, .bold)
                Spacer(minLength: 0)
                Button("Open Mailcatcher") { leave() }.buttonStyle(.macLink(11.5))
            }
            .padding(.horizontal, 7).padding(.top, 4).padding(.bottom, 7)
            ForEach(stacks) { MenuBarRow(stack: $0, open: show) }
            if stacks.isEmpty {
                Text(inbox.mailbox.started ? "No mail yet." : "Loading…").foregroundStyle(Look.muted).frame(height: 45)
            }
            HStack(spacing: 8) {
                ListenerDot()
                ListenerText().foregroundStyle(Look.muted)
                Spacer(minLength: 0)
                Toggle("Privacy Mode", isOn: $state.privacy).toggleStyle(InboxSwitch())
            }
            .type(11.5).padding(.horizontal, 7).padding(.top, 8).padding(.bottom, 3).topEdge().padding(.top, 5)
        }
        .padding(8).frame(width: 400).background(Look.pop).environment(\.font, .system(size: 13)).foregroundStyle(Look.ink)
        .onAppear { state.inbox.seen = .now }.onDisappear { state.inbox.seen = .now }
    }

    private func leave() {
        NSApp.keyWindow?.close()
        open()
    }

    private func show(_ message: Message, link: Bool) {
        leave()
        inbox.reveal(message.id)
        if link { inbox.state.pop = .link }
    }
}

private struct MenuBarRow: View {
    @Inbox private var inbox
    let stack: MailStack
    let open: (Message, Bool) -> Void

    var body: some View {
        let message = stack.newest, state = inbox.state, action = message.action
        HStack(spacing: 9) {
            Button { open(message, false) } label: {
                HStack(spacing: 9) {
                    InboxProjectIcon(project: message.project, size: 20)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(inbox.subject(message)).type(12.5, .semibold).lineLimit(1).frame(height: 17)
                        HStack(spacing: 0) {
                            if stack.many { Text("\(stack.messages.count) emails · ").fixedSize() }
                            if action?.code != nil { Masked(Self.address(message), holds: false).lineLimit(1) } else { Text(inbox.mailbox.stationTitle(message.workstation)).lineLimit(1) }
                            Text(" · \(InboxActions.when(message.capturedAt))").fixedSize()
                        }
                        .type(11.5).foregroundStyle(Look.muted).frame(height: 15.5)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityHint("Opens this email in Mailcatcher")
            if let code = action?.code {
                Button { state.copyCode(code, from: message.id) } label: {
                    if state.copied == message.id { Text("Copied") } else { HStack(spacing: 4) { Text("Copy"); Masked(Stacks.spaced(code), holds: false) } }
                }
                .buttonStyle(.mac(small: true)).accessibilityLabel(state.copied == message.id ? "Copied" : "Copy Code")
            } else if action?.link != nil {
                Button("Open Link…") { open(message, true) }.buttonStyle(.mac(small: true))
            }
        }
        .padding(.horizontal, 8).frame(height: 45).hoverWash(7)
    }

    private static func address(_ message: Message) -> String {
        guard let open = message.to.lastIndex(of: "<") else { return message.to }
        return message.to[open...].trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
    }
}
#endif
