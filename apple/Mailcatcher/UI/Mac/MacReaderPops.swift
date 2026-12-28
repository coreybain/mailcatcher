#if os(macOS)
import SwiftUI

/// Where localhost links from one project and workstation can be opened.
/// Kept on this Mac, under the key earlier versions used.
enum PreviewAddress {
    static func key(_ message: Message) -> String { "preview." + Data([message.project, message.workstation].joined(separator: "\u{0}").utf8).base64EncodedString() }
    static func saved(_ message: Message) -> String { UserDefaults.standard.string(forKey: key(message)) ?? "" }
    static func save(_ address: String, for message: Message) {
        if address.isEmpty { UserDefaults.standard.removeObject(forKey: key(message)) } else if valid(address) { UserDefaults.standard.set(address, forKey: key(message)) }
    }
    static func valid(_ address: String) -> Bool { LinkTarget.preview("http://localhost", at: address) != nil }
}

/// Shows where a link goes before anything opens. The only way out to a
/// browser from an email.
struct MacLinkPop: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Environment(\.openURL) private var openURL
    @State private var mail = OpenMail()
    @State private var chosen: String?
    @State private var showAll = false
    @State private var address = ""
    @State private var editing = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = mail.message(state.selection, mailbox)?.message {
                if !showAll, let link = chosen ?? Self.main(message) { card(message, link) } else { list(message) }
            }
        }
        .frame(width: 324, alignment: .leading).padding(14)
        .task(id: state.selection) { await mail.load(state.selection, data) }
        .onAppear { if let message = mail.message(state.selection, mailbox)?.message { address = PreviewAddress.saved(message) } }
    }

    /// The link this email is for, or its only one.
    static func main(_ message: Message) -> String? {
        if let link = message.action?.link, !link.isEmpty { return link }
        return message.addresses.count == 1 ? message.addresses[0] : nil
    }

    /// What the link is for. The words on a sign-in button read badly here.
    static func name(_ action: MailAction?) -> String {
        guard let action, let label = action.label, !label.isEmpty else { return "this link" }
        guard action.oneTime == true else { return label }
        let words = label.lowercased()
        if words.contains("password") || words.contains("reset") { return "password reset link" }
        return action.code != nil || words.contains("sign") || words.contains("log") ? "sign-in link" : label
    }

    private func heading(_ text: String) -> some View {
        Text(text).type(14, .bold, tracking: -0.15).frame(minHeight: 19).fixedSize(horizontal: false, vertical: true).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
    }

    // MARK: One link

    @ViewBuilder private func card(_ message: Message, _ link: String) -> some View {
        let web = LinkTarget.webURL(link), local = web.map(LinkTarget.isLoopback) == true, preview = local ? LinkTarget.preview(link, at: address) : nil
        let action = message.action?.link == link ? message.action : nil, station = mailbox.stationTitle(message.workstation)
        heading("Open \(Self.name(action))?")
        if action?.oneTime == true {
            Text("Links like this often work once.").type(11.5).foregroundStyle(Look.muted).padding(.bottom, 9)
        } else if data.environment(of: message).name == "Production", !local {
            HStack(spacing: 6) { Image(systemName: "exclamationmark.triangle").font(.system(size: 12)); Text("This opens the live site.") }.type(11.5).foregroundStyle(Look.warn).padding(.bottom, 9)
        } else { Color.clear.frame(height: 7) }
        RowBox {
            row("In the email", link).contextMenu {
                if let web { Button("Open Original") { open(web) } }
                Button("Copy Original") { copy(link) }
            }
            if local {
                if let preview, !editing {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Preview address for \(station)").foregroundStyle(Look.muted)
                            Spacer()
                            Button("Change") { editing = true; typing = true }.buttonStyle(.macLink(11.5)).accessibilityLabel("Change the preview address")
                        }
                        .type(11.5).frame(height: 15.5)
                        url(preview.absoluteString)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Preview address for \(station)").type(11.5).foregroundStyle(Look.muted)
                        TextField("Preview address", text: $address, prompt: Text("https://preview.example.com").foregroundStyle(Look.hint)).labelsHidden().macField().focused($typing)
                            .autocorrectionDisabled().onSubmit { if PreviewAddress.valid(address) { PreviewAddress.save(address, for: message); editing = false } }
                        Text(address.isEmpty || PreviewAddress.valid(address) ? "This link only works on the computer that sent it. Mailcatcher adds the same path to this address." : "Enter an HTTPS address without a path.")
                            .type(11.5).foregroundStyle(address.isEmpty || PreviewAddress.valid(address) ? Look.muted : Look.warn).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        HStack(spacing: 8) {
            Button("Copy Original") { copy(link) }.buttonStyle(.macLink)
            if message.addresses.count > 1 { Button("All Links") { chosen = nil; showAll = true }.buttonStyle(.macLink) }
            Spacer(minLength: 0)
            Button("Cancel") { state.pop = nil }.buttonStyle(.mac)
            if let target = preview ?? web {
                Button(preview == nil ? "Open" : "Open Preview") { PreviewAddress.save(address, for: message); open(target) }
                    .buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.top, 12)
    }

    private func row(_ title: String, _ link: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).type(11.5).foregroundStyle(Look.muted).frame(height: 15.5)
            url(link)
        }
    }

    /// Privacy Mode keeps the host, which says where a link goes, and covers
    /// the rest, which can hold a token.
    private func url(_ link: String) -> some View {
        let parts = Self.split(link)
        return Group {
            if state.privacy { HStack(spacing: 0) { Text(verbatim: parts.host); if !parts.rest.isEmpty { Masked(parts.rest).lineLimit(1) } } } else { Text(verbatim: link).textSelection(.enabled).lineLimit(4) }
        }
        .font(.system(size: 11.5, design: .monospaced)).frame(minHeight: 15.5, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }

    static func split(_ link: String) -> (host: String, rest: String) {
        guard let url = URLComponents(string: link), let scheme = url.scheme, let host = url.host, !host.isEmpty else { return ("", link) }
        let front = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        return link.lowercased().hasPrefix(front.lowercased()) ? (String(link.prefix(front.count)), String(link.dropFirst(front.count))) : (front, "")
    }

    // MARK: Several links

    @ViewBuilder private func list(_ message: Message) -> some View {
        heading("\(message.addresses.count) links")
        Text("Choose one to see where it goes.").type(11.5).foregroundStyle(Look.muted).padding(.bottom, 9)
        ScrollView {
            RowBox {
                ForEach(message.addresses, id: \.self) { link in
                    Button { chosen = link; showAll = false } label: {
                        HStack(spacing: 8) {
                            url(link).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium)).foregroundStyle(Look.muted)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
        HStack { Spacer(); Button("Cancel") { state.pop = nil }.buttonStyle(.mac) }.padding(.top, 12)
    }

    private func open(_ url: URL) {
        state.pop = nil
        openURL(url) { accepted in state.say(accepted ? "Opened in your browser" : "Couldn’t open this link") }
    }

    private func copy(_ link: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        state.pop = nil
        state.say("Original link copied")
    }
}

/// Preview, Text and Source when the toolbar is too narrow for tabs, and the
/// More menu that has no room of its own there.
struct MacDisplayPop: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var mail = OpenMail()
    @State private var hovered = false
    var body: some View {
        VStack(spacing: 0) {
            ForEach(MessageFormat.allCases) { format in
                PopMenuRow(title: format.rawValue, on: state.format == format) {
                    state.format = format
                    state.marks = []; state.finding = nil; state.change = nil
                    state.pop = nil
                }
            }
            if let open = mail.message(state.selection, mailbox) {
                Look.edge.frame(height: 1).padding(.horizontal, 8).padding(.vertical, 5)
                Menu { ReaderMoreItems(message: open.message, complete: open.complete) } label: {
                    HStack(spacing: 8) {
                        Color.clear.frame(width: 13)
                        Text("More")
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(hovered ? .white : Look.ink).padding(.horizontal, 8).frame(height: 24)
                    .background(hovered ? Look.accent : .clear, in: .rect(cornerRadius: 5)).contentShape(.rect)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).onHover { hovered = $0 }
            }
        }
        .padding(5).frame(width: 130)
        .task(id: state.selection) { await mail.load(state.selection, data) }
    }
}

/// `.menu button`
private struct PopMenuRow: View {
    let title: String
    let on: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10.5, weight: .semibold)).frame(width: 13).opacity(on ? 1 : 0)
                Text(title)
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovered ? .white : Look.ink).padding(.horizontal, 8).frame(height: 24)
            .background(hovered ? Look.accent : .clear, in: .rect(cornerRadius: 5)).contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { hovered = $0 }.accessibilityAddTraits(on ? .isSelected : [])
    }
}
#endif
