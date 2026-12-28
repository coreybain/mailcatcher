#if os(macOS)
import SwiftUI

/// The inspector's Ask tab. Fills the pane and scrolls itself, because the
/// questions sit at the bottom.
struct MacAsk: View {
    @Environment(MacState.self) private var state
    @Environment(MacData.self) private var data
    let message: Message
    private let agents = MacAgents.shared

    var body: some View {
        if state.privacy { HiddenContent("Questions and answers") }
        else {
            GeometryReader { pane in
                ScrollViewReader { reader in
                    ScrollView {
                        Group { if agents.askOn { talk } else { AskSetup() } }
                            .padding(.horizontal, 13).padding(.top, 12).padding(.bottom, 20)
                            .frame(maxWidth: .infinity, minHeight: pane.size.height, alignment: .top).id("all")
                    }
                    .onChange(of: agents.talks[message.id]?.lines.count) { reader.scrollTo("all", anchor: .bottom) }
                    .onChange(of: agents.talks[message.id]?.reviewing) { reader.scrollTo("all", anchor: .bottom) }
                }
            }
        }
    }

    private var talk: some View {
        let talk = agents.talks[message.id] ?? AskTalk()
        return VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(talk.lines.enumerated()), id: \.offset) { _, line in bubble(line) }
            if talk.waiting {
                if talk.reviewing, let payload = talk.payload { AskReview(message: message, payload: payload) }
                else {
                    HStack(spacing: 8) { Spinner(); Text("Reading 1 email") }.askBubble()
                }
            } else {
                if !talk.lines.isEmpty { Spacer(minLength: 0) }
                VStack(spacing: 6) {
                    if let (reply, answer) = talk.reportable {
                        Button { agents.talks[message.id]?.lines.append(.report(reply, AskReport.text(reply, answer, message, version))) } label: { Text("Draft a Bug Report").fontWeight(.medium) }
                            .buttonStyle(.mac(fill: true, leading: true))
                    }
                    ForEach(questions.filter { !talk.done.contains($0) }, id: \.self) { question in
                        Button(question.text) { agents.ask(question, message, data) }.buttonStyle(.mac(fill: true, leading: true))
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var template: MailTemplate? { data.template(for: message) }
    private var version: Int? { template?.versions.first { $0.messageId == message.id }?.number }
    private var questions: [AskQuestion] {
        guard data.supports("changes"), let version, let before = template?.history.first(where: { $0.number < version }) else { return [.links] }
        return [.changed(before.number), .phone, .links]
    }

    @ViewBuilder private func bubble(_ line: AskTalk.Line) -> some View {
        switch line {
        case .asked(let text):
            Text(text).type(12.5).lineSpacing(2).foregroundStyle(.white).padding(.vertical, 9).padding(.horizontal, 11)
                .frame(maxWidth: .infinity, alignment: .leading).background(Look.accent, in: .rect(cornerRadius: 12)).padding(.leading, 32)
        case .answered(let answer, _, _):
            Text(styled(answer)).lineSpacing(2).tint(Look.blue).askBubble()
                .environment(\.openURL, OpenURLAction { url in
                    if let index = Int(url.absoluteString.dropFirst("part:".count)), answer.pieces.indices.contains(index) { show(answer.pieces[index]) }
                    return .handled
                })
        case .report(let reply, let text):
            VStack(alignment: .leading, spacing: 8) {
                Text(report(reply, text)).lineSpacing(2)
                Button("Copy Report") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    state.say("Bug report copied")
                }
                .buttonStyle(.mac(small: true))
            }
            .askBubble()
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline, spacing: 6) { Image(systemName: "exclamationmark.triangle").font(.system(size: 11)); Text(reason) }
                .foregroundStyle(Look.warn).askBubble()
        }
    }

    private func styled(_ answer: AskAnswer) -> AttributedString {
        answer.pieces.enumerated().reduce(into: AttributedString()) { out, item in
            var words = AttributedString(item.element.text)
            if item.element.path != nil {
                words.link = URL(string: "part:\(item.offset)")
                words.foregroundColor = Look.blue
                words.underlineStyle = .single
                words.font = .system(size: 12.5, weight: .medium)
            }
            out += words
        }
    }

    private func report(_ reply: AskReply, _ text: String) -> AttributedString {
        var lines = text.components(separatedBy: "\n"), title = AttributedString(lines.removeFirst() + "\n")
        title.font = .system(size: 12.5, weight: .semibold)
        return title + AttributedString(lines.joined(separator: "\n"))
    }

    /// Shows the part an answer means, in the email.
    private func show(_ piece: AskAnswer.Piece) {
        guard let path = piece.path else { return }
        state.format = .preview; state.view.inbox = false; state.finding = nil; state.change = nil
        state.marks = [MailMark(path: path, label: piece.label)]
        state.canvas.reveal(path)
    }
}

enum AskReport {
    static func text(_ reply: AskReply, _ answer: AskAnswer, _ message: Message, _ version: Int?) -> String {
        let run = message.runNumber.map { "run \($0)" } ?? (message.runName?.isEmpty == false ? message.runName : nil)
        let place = [message.template.isEmpty ? "Email" : message.template, version.map { "version \($0)" }, run].compactMap { $0 }.joined(separator: ", ")
        return [reply.title.isEmpty ? "Problem in this email" : reply.title, place, answer.plain, reply.fix.isEmpty ? nil : "Fix: " + reply.fix].compactMap { $0 }.joined(separator: "\n")
    }
}

/// Off until someone chooses where questions go.
private struct AskSetup: View {
    @Bindable private var agents = MacAgents.shared
    @State private var local: String?
    @State private var key = ""
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "sparkles").font(.system(size: 26)).foregroundStyle(Look.blue).frame(height: 30).padding(.top, 16)
            Text("Ask about this email").type(15, .semibold).frame(height: 20).padding(.top, 8).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
            Text("Off until you choose where questions go.").type(13).foregroundStyle(Look.muted).frame(height: 17.5).padding(.bottom, 14)
            RowBox {
                choice(false, "On this Mac", local ?? "Nothing leaves your Mac.")
                choice(true, "Your own provider", "You approve what is sent each time.")
                if agents.askCloud { provider }
            }
            Button("Turn On", action: turnOn).buttonStyle(.mac(primary: true, fill: true)).padding(.top, 12).disabled(!ready)
            if let problem { Text(problem).type(11.5).foregroundStyle(Look.warn).padding(.top, 8) }
        }
        .onAppear { local = AskLocal.problem }
    }

    private var ready: Bool { agents.askCloud ? agents.hasKey(agents.provider) || !key.trimmingCharacters(in: .whitespaces).isEmpty : local == nil }

    private func choice(_ cloud: Bool, _ title: String, _ detail: String) -> some View {
        Toggle(isOn: Binding(get: { agents.askCloud == cloud }, set: { _ in agents.askCloud = cloud; problem = nil })) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).type(13, .bold).frame(height: 17.5)
                Text(detail).type(11.5).frame(minHeight: 15.5).foregroundStyle(!cloud && local != nil ? Look.warn : Look.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
        }
        .toggleStyle(MacCheck(round: true, spacing: 9))
    }

    private var provider: some View {
        VStack(alignment: .leading, spacing: 7) {
            Segments(items: AskProvider.allCases.map { .init(value: $0, title: $0.title) }, selection: $agents.provider, fill: true)
            if agents.hasKey(agents.provider) { Text("Uses the key in your Keychain.").type(11.5).foregroundStyle(Look.muted) }
            else {
                SecureField("\(agents.provider.title) key", text: $key).macField(height: 25).onSubmit(turnOn)
                Text("Kept in your Keychain.").type(11.5).foregroundStyle(Look.muted)
            }
        }
        .onChange(of: agents.provider) { key = "" }
    }

    private func turnOn() {
        guard ready else { return }
        do {
            if agents.askCloud, !key.isEmpty { try agents.setKey(key, agents.provider) }
            key = ""
            agents.askOn = true
        } catch { problem = error.localizedDescription }
    }
}

/// Shows exactly what goes. The list, the ticks and the request share one value.
private struct AskReview: View {
    let message: Message
    let payload: AskPayload
    private let agents = MacAgents.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Send this to your provider?").fontWeight(.bold).frame(height: 16)
            Text("This is everything that will be sent, with your question.").lineSpacing(1.5).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 3).padding(.bottom, 7)
            ForEach(payload.parts) { part in
                Toggle(isOn: Binding(get: { !payload.without.contains(part.key) }, set: { on in
                    if on { agents.talks[message.id]?.payload?.without.remove(part.key) } else { agents.talks[message.id]?.payload?.without.insert(part.key) }
                })) { Text(part.title).frame(height: 16) }
                .toggleStyle(MacCheck()).padding(.bottom, 5)
            }
            ScrollView {
                Text(shown).font(.system(size: 11, design: .monospaced)).lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9).padding(.horizontal, 11)
            }
            // Room for the border, which the scroll view would draw over.
            .padding(.vertical, 1).frame(maxHeight: 170).fixedSize(horizontal: false, vertical: true)
            .background(Look.base, in: .rect(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .padding(.top, 2).padding(.bottom, 6).accessibilityLabel("What will be sent")
            Text((message.files.isEmpty ? "" : "Attachments are never sent. ") + "Check for private details that weren’t replaced.")
                .type(11.5).lineSpacing(1.5).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true).padding(.bottom, 7)
            HStack(spacing: 7) {
                Spacer(minLength: 0)
                Button("Cancel") { agents.cancel(message) }.buttonStyle(.mac(small: true))
                Button("Send") { agents.approve(message) }.buttonStyle(.mac(primary: true, small: true))
            }
        }
        .type(12).padding(.vertical, 9).padding(.horizontal, 11).frame(maxWidth: .infinity, alignment: .leading)
        .background(Look.base, in: .rect(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
    }

    private var shown: AttributedString {
        guard !payload.sent.isEmpty else { var none = AttributedString("Only your question"); none.foregroundColor = Look.muted; return none }
        var text = AttributedString(payload.sent)
        for match in payload.sent.matches(of: /\[[a-z]+\]/) {
            if let range = Range(match.range, in: text) { text[range].font = .system(size: 11, weight: .bold, design: .monospaced) }
        }
        return text
    }
}

private extension View {
    /// `.bub.ai`
    func askBubble() -> some View {
        type(12.5).padding(.vertical, 9).padding(.horizontal, 11).frame(maxWidth: .infinity, alignment: .leading)
            .background(Look.base, in: .rect(cornerRadius: 12)).overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
            .padding(.trailing, 8).transition(.offset(y: 10).combined(with: .opacity))
    }
}
#endif
