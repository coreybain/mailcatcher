#if os(macOS) && DEBUG
import SwiftUI
import WebKit

extension MacScenes {
    private static let agents = MacAgents.shared
    private static let quote = "Your quote from"
    private static let comment = "The button is too orange. Make it our navy, and a bit taller on phones."

    private static func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    /// Opens an email and waits until its page has been drawn.
    private static func open(_ words: String, _ model: MacModel, _ mailbox: Mailbox) async -> Message? {
        guard let id = find(words, mailbox)?.id else { return nil }
        model.state.sidebar = true
        model.state.open(id)
        for _ in 0..<60 where !model.data.supports("fixes") || model.data.templates.isEmpty { await wait(100); await model.data.refresh() }
        for _ in 0..<60 where model.state.canvas.height < 50 { await wait(50) }
        await wait(300)
        return try? await mailbox.message(id)
    }

    /// Stands in for a signed-in T3 Code and installed tools. Nothing is sent.
    private static func connect(_ on: Bool = true, fixes: [FixRequest] = []) {
        guard on, let origin = try? AgentOrigin(T3Code.local) else { return agents.pretend(grant: nil, projects: [], tools: [.claude: URL(filePath: "/opt/homebrew/bin/claude")], added: []) }
        agents.pretend(grant: AgentGrant(origin: origin, client: "scene", token: "scene", expires: .now, revoke: nil).lasting, projects: [.init(id: "p1", title: "QuoteCloud"), .init(id: "p2", title: "billing-app")],
                       tools: [.claude: URL(filePath: "/opt/homebrew/bin/claude"), .codex: URL(filePath: "/opt/homebrew/bin/codex")], added: [.claude], fixes: fixes)
        agents.defaults.removeObject(forKey: "mac.fix.targets")
    }

    private static func part(_ tag: String, _ words: String, _ message: Message) async -> MailShape.Part? {
        await MailRuler.measure(message.html)?.parts.first { $0.tag == tag && $0.text.localizedCaseInsensitiveContains(words) }
    }

    /// A point in the page as a real mouse event on the web view.
    private static func mouse(_ kind: NSEvent.EventType, _ x: Double, _ y: Double, _ model: MacModel, clicks: Int = 1) async {
        guard let view = model.state.canvas.webView, let window = view.window, let spot = await model.state.canvas.place(.init(x: x, y: y, width: 0, height: 0)) else { return }
        let point = view.convert(NSPoint(x: spot.minX, y: view.isFlipped ? spot.minY : view.bounds.height - spot.minY), to: nil)
        guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: clicks, pressure: kind == .leftMouseDown ? 1 : 0) else { return }
        switch kind {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: view.mouseMoved(with: event)
        }
        await wait(40)
    }

    private static func click(_ path: String, _ model: MacModel, x: Double = 0.5, y: Double = 0.5) async {
        guard let r = await model.state.canvas.rect(path) else { return }
        let px = r.x + r.width * x, py = r.y + r.height * y
        await mouse(.mouseMoved, px, py, model); await mouse(.leftMouseDown, px, py, model); await mouse(.leftMouseUp, px, py, model)
        await card(model)
    }

    private static func card(_ model: MacModel) async { for _ in 0..<60 where model.state.pop != .fix { await wait(50) }; await wait(250) }

    private static func drag(_ from: (Double, Double), _ to: (Double, Double), _ model: MacModel, clicks: Int = 1) async {
        if clicks == 2 { await mouse(.leftMouseDown, from.0, from.1, model); await mouse(.leftMouseUp, from.0, from.1, model) }
        await mouse(.leftMouseDown, from.0, from.1, model, clicks: clicks)
        for step in 1...6 { let t = Double(step) / 6; await mouse(.leftMouseDragged, from.0 + (to.0 - from.0) * t, from.1 + (to.1 - from.1) * t, model, clicks: clicks) }
        await mouse(.leftMouseUp, to.0, to.1, model, clicks: clicks)
        await card(model)
    }

    /// Picks the button in the quote with a real click.
    private static func button(_ model: MacModel, _ mailbox: Mailbox, view: ViewAs = ViewAs(), connected: Bool = true, words: String = comment) async {
        connect(connected)
        guard let message = await open(quote, model, mailbox) else { return }
        model.state.view = view
        await wait(500)
        agents.begin(message, model.state)
        await wait(200)
        if let link = await part("a", "Review quote", message) { model.state.canvas.reveal(link.path); await wait(500); await click(link.path, model) }
        agents.comment = words
        await wait(200)
    }

    private static func ask(_ model: MacModel, _ mailbox: Mailbox, cloud: Bool = true) async -> Message? {
        agents.askOn = true; agents.askCloud = cloud
        // The mock-up's answers, from a stand-in model.
        agents.answerer = { prompt in
            await wait(250)
            if prompt.hasPrefix("Why") { return AskReply(answer: "The [[price table|table 1]] is set to at least 400 px wide. With the margins it needs 452 px, so a 390 px phone cuts off the prices.", title: "Quote email is cut off on phones", fix: "Remove the 400 px minimum width.") }
            return AskReply(answer: "One. The [[Review quote button|Review quote]] opens staging.quote.cloud, which looks like a staging address.", title: "Quote email links to staging", fix: "Point the button at the live address.")
        }
        model.state.inspector = .ask
        return await open(quote, model, mailbox)
    }
    private static func settled(_ message: Message, review: Bool) async {
        for _ in 0..<200 where review ? agents.talks[message.id]?.reviewing != true : agents.talks[message.id]?.waiting != false { await wait(50) }
        await wait(300)
    }
    private static func answered(_ model: MacModel, _ mailbox: Mailbox, _ question: AskQuestion = .phone, without: Set<AskPayload.Key> = []) async -> Message? {
        guard let message = await ask(model, mailbox) else { return nil }
        agents.ask(question, message, model.data)
        await settled(message, review: true)
        agents.talks[message.id]?.payload?.without = without
        agents.approve(message)
        await settled(message, review: false)
        return message
    }

    /// Saves real requests at the test service, then answers as an agent would.
    private static func requests(_ model: MacModel, _ mailbox: Mailbox) async -> Message? {
        connect()
        guard let message = await open(quote, model, mailbox), let client = model.data.client, let shape = await MailRuler.measure(message.html) else { return nil }
        for old in (try? await client.fixes()) ?? [] { try? await client.deleteFix(old.id) }
        func path(_ tag: String, _ words: String) -> MailShape.Part? { shape.parts.last { $0.tag == tag && $0.text.localizedCaseInsensitiveContains(words) } }
        let list = [("table", "Switchboard", "The prices are cut off on a phone. Let the table shrink.", "t3", "fixed", "Removed the 400 px minimum width from QuoteItems."),
                    ("a", "Review quote", comment, "claude", "working", ""), ("p", "14 Wharf Road", "Too pale to read. Use our normal grey.", "", "open", "")]
        for (tag, words, said, sent, status, reply) in list {
            guard let part = path(tag, words) else { continue }
            var fix = FixRequest(comment: said, sent: sent.isEmpty ? nil : sent, email: .init(messageId: message.id, environment: "Staging", template: "quote-ready", version: 2), view: .init(width: 390, look: "light", images: true, zoom: 100),
                                 selection: .init(kind: "element", path: part.path, selector: "body > \(tag)", text: part.text, styles: [:], width: part.width, height: 43))
            fix.email.capturedAt = nil
            guard let saved = try? await client.addFix(fix).fix else { continue }
            struct Edit: Encodable { let status: String; let reply: String? }
            if status != "open" { let _: FixRequest? = try? await client.request(["fixes", saved.id], "PATCH", body: JSONEncoder().encode(Edit(status: status, reply: reply.isEmpty ? nil : reply))) }
            await wait(30)
        }
        await agents.refresh(model.data)
        return message
    }

    static let agentScenes: [String: Scene] = [
        "fix-choose": { model, mailbox in
            connect()
            guard let message = await open(quote, model, mailbox) else { return }
            agents.begin(message, model.state)
            await wait(300)
            // WebKit ignores a moving pointer while the app is in the background.
            _ = try? await model.state.canvas.webView?.callAsyncJavaScript("document.querySelector('img[alt^=Workshop]').dispatchEvent(new MouseEvent('mousemove', {clientX: 300, clientY: 120, bubbles: true}))", arguments: [:], in: nil, contentWorld: .defaultClient)
            await wait(200)
        },
        "fix-card": { model, mailbox in await button(model, mailbox) },
        "fix-list": { model, mailbox in await button(model, mailbox); agents.detailed = true; await wait(400) },
        "fix-connect": { model, mailbox in await button(model, mailbox, connected: false) },
        "fix-empty": { model, mailbox in await button(model, mailbox, words: "") },
        "fix-problem": { model, mailbox in await button(model, mailbox); agents.problem = "T3 Code isn’t answering at http://127.0.0.1:3773." },
        "fix-phone": { model, mailbox in
            await button(model, mailbox, view: ViewAs(on: true, device: .phone, look: .dark), words: "This table is cut off. Let it shrink.")
        },
        "fix-zoom": { model, mailbox in await button(model, mailbox, view: ViewAs(on: true, device: .phone, zoom: 150)) },
        "fix-images-off": { model, mailbox in await button(model, mailbox, view: ViewAs(on: true, device: .tablet, images: false)) },
        "fix-wider": { model, mailbox in
            await button(model, mailbox)
            model.state.canvas.step("up"); await wait(700)
        },
        "fix-area": { model, mailbox in
            connect()
            guard let message = await open(quote, model, mailbox) else { return }
            agents.begin(message, model.state)
            await wait(200)
            if let heading = await part("h1", "Your quote is ready", message), let r = await model.state.canvas.rect(heading.path) {
                model.state.canvas.reveal(heading.path); await wait(500)
                await drag((r.x - 4, r.y - 6), (r.x + r.width + 4, r.y + r.height + 62), model)
            }
            agents.comment = "Too much space between these two."
        },
        "fix-text": { model, mailbox in
            connect()
            guard let message = await open(quote, model, mailbox) else { return }
            agents.begin(message, model.state)
            await wait(200)
            if let words = await part("p", "Thanks for showing", message), let r = await model.state.canvas.rect(words.path) {
                model.state.canvas.reveal(words.path); await wait(500)
                await drag((r.x + 4, r.y + 10), (r.x + 150, r.y + 10), model, clicks: 2)
            }
            agents.comment = "Say “Thanks for having us” instead."
        },
        "fix-checks": { model, mailbox in
            model.state.inspector = .checks
            guard let message = await requests(model, mailbox) else { return }
            agents.showing = agents.fixes(for: message.id).first?.id
            await wait(500)
        },
        "fix-newer": { model, mailbox in
            // Sends the same email again, after the fix, through the test listener.
            model.state.inspector = .checks
            guard let message = await requests(model, mailbox), let root = ProcessInfo.processInfo.environment["MAILCATCHER_SCENE_DATA"], let info = try? Data(contentsOf: URL(filePath: root + "/info.json")),
                  let port = (try? JSONDecoder().decode(JSONValue.self, from: info))?["smtp"]?["bb"], case .number(let number) = port else { return }
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString), curl = Process()
            try? (message.sourceBytes ?? Data(message.source.utf8)).write(to: file)
            curl.executableURL = URL(filePath: "/usr/bin/curl")
            curl.arguments = ["-s", "--noproxy", "*", "--url", "smtp://127.0.0.1:\(Int(number))", "--mail-from", "quotes@quote.cloud", "--mail-rcpt", "priya@northside.test", "--upload-file", file.path]
            try? curl.run(); curl.waitUntilExit()
            try? FileManager.default.removeItem(at: file)
            for _ in 0..<30 where agents.newer(than: agents.fixes(for: message.id)[0], mailbox, model.data) == nil { await wait(300); await mailbox.refresh(); await model.data.refresh() }
            model.state.open(message.id); await wait(700)
        },
        "fix-requests": { model, mailbox in _ = await requests(model, mailbox); model.state.panel = .fixes; await wait(500) },
        "fix-requests-empty": { model, mailbox in
            _ = await open(quote, model, mailbox)
            for old in (try? await model.data.client?.fixes()) ?? [] { try? await model.data.client?.deleteFix(old.id) }
            await agents.refresh(model.data)
            model.state.panel = .fixes; await wait(400)
        },
        "fix-privacy": { model, mailbox in
            model.state.inspector = .checks
            _ = await requests(model, mailbox)
            model.state.privacy = true
            await wait(500)
        },
        "fix-refused": { model, mailbox in
            guard let message = await open(quote, model, mailbox) else { return }
            model.state.privacy = true; await wait(300)
            agents.begin(message, model.state)
            await wait(200)
        },
        "agent-settings": { model, mailbox in await button(model, mailbox); agents.wantsSettings = true; await wait(1200) },
        "agent-settings-off": { model, mailbox in await button(model, mailbox, connected: false); agents.askCloud = true; agents.wantsSettings = true; await wait(1200) },
        "ask-off": { model, mailbox in agents.askOn = false; agents.askCloud = false; model.state.inspector = .ask; _ = await open(quote, model, mailbox) },
        "ask-provider": { model, mailbox in agents.askOn = false; agents.askCloud = true; model.state.inspector = .ask; _ = await open(quote, model, mailbox) },
        "ask-unavailable": { model, mailbox in
            AskLocal.missing = "Turn on Apple Intelligence in System Settings to use this."
            agents.askOn = false; agents.askCloud = false; model.state.inspector = .ask; _ = await open(quote, model, mailbox)
        },
        "ask-start": { model, mailbox in _ = await ask(model, mailbox) },
        "ask-review": { model, mailbox in
            guard let message = await ask(model, mailbox) else { return }
            agents.ask(.phone, message, model.data); await settled(message, review: true)
        },
        "ask-unticked": { model, mailbox in
            guard let message = await ask(model, mailbox) else { return }
            agents.ask(.phone, message, model.data); await settled(message, review: true)
            agents.talks[message.id]?.payload?.without = [.links]; await wait(200)
        },
        "ask-thinking": { model, mailbox in
            guard let message = await ask(model, mailbox) else { return }
            agents.answerer = { _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() }
            agents.ask(.phone, message, model.data); await settled(message, review: true)
            agents.approve(message); await wait(200)
        },
        "ask-answer": { model, mailbox in _ = await answered(model, mailbox) },
        "ask-cite": { model, mailbox in
            guard let message = await answered(model, mailbox), case .answered(let answer, _, _) = agents.talks[message.id]?.lines.last, let piece = answer.pieces.first(where: { $0.path != nil }) else { return }
            model.state.marks = [MailMark(path: piece.path!, label: piece.label)]
            model.state.canvas.reveal(piece.path!); await wait(600)
        },
        "ask-bug": { model, mailbox in
            guard let message = await answered(model, mailbox), let (reply, answer) = agents.talks[message.id]?.reportable else { return }
            agents.talks[message.id]?.lines.append(.report(reply, AskReport.text(reply, answer, message, 2))); await wait(300)
        },
        "ask-missing": { model, mailbox in _ = await answered(model, mailbox, without: [.layout]) },
        "ask-mac": { model, mailbox in
            // The Mac's own model, when it has one. Nothing leaves this Mac.
            guard let message = await ask(model, mailbox, cloud: false) else { return }
            agents.answerer = nil
            agents.ask(.phone, message, model.data)
            for _ in 0..<600 where agents.talks[message.id]?.waiting != false { await wait(100) }
            agents.ask(.links, message, model.data)
            for _ in 0..<600 where agents.talks[message.id]?.waiting != false { await wait(100) }
            if let version = model.data.template(for: message)?.history.last?.number { agents.ask(.changed(version), message, model.data) }
            for _ in 0..<600 where agents.talks[message.id]?.waiting != false { await wait(100) }
        },
        "ask-privacy": { model, mailbox in _ = await answered(model, mailbox); model.state.privacy = true; await wait(300) }
    ]
}

private extension AgentGrant {
    /// Never expires, so a capture can take its time.
    var lasting: AgentGrant { AgentGrant(origin: origin, client: client, token: token, expires: nil, revoke: nil) }
}
#endif
