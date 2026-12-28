#if os(macOS) && DEBUG
import SwiftUI

extension MacScenes {
    private static func settle(_ milliseconds: Int = 900) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    /// Opens an email and waits for its preview, templates and changes.
    @discardableResult
    private static func open(_ words: String, _ model: MacModel, _ mailbox: Mailbox) async -> Message? {
        let message = find(words, mailbox)
        model.state.open(message?.id)
        await model.data.refresh()
        await settle()
        return message
    }
    private static let quote = "Your quote from", code = "sign-in link", accepted = "was accepted", key = "Your new API key"

    private static func quote(_ change: @escaping @MainActor (MacModel, Mailbox, Message) async -> Void) -> Scene {
        { model, mailbox in if let message = await open(quote, model, mailbox) { await change(model, mailbox, message); await settle(500) } }
    }

    private static func pick(_ rule: String, _ model: MacModel, _ message: Message) {
        guard let finding = message.findings?.first(where: { $0.rule == rule && $0.severity != "passed" }) else { return print("SCENE no finding", rule) }
        model.state.finding = finding.key
        model.state.marks = finding.marks
        if let path = finding.places.first { model.state.canvas.reveal(path) }
    }

    private static func change(_ words: String, _ model: MacModel, _ message: Message) async {
        guard let since = model.data.baselines(for: message).first, let list = try? await model.data.changes(message.id, since: since.source) else { return print("SCENE no changes") }
        guard let change = list.changes.first(where: { $0.title.localizedStandardContains(words) }) else { return print("SCENE changes are", list.changes.map(\.title)) }
        model.state.change = change.id
        model.state.marks = MailChange.marks([change])
        if let path = change.path { model.state.canvas.reveal(path) }
    }

    private static func compare(_ mode: CompareRequest.Mode, _ focus: String? = nil) -> Scene {
        quote { model, _, message in
            guard let template = model.data.template(for: message), let since = model.data.baselines(for: message).first else { return print("SCENE no baseline") }
            model.state.compare = CompareRequest(before: since.source, after: message.id, title: template.name, template: template.id, mode: mode)
            await settle(1200)
            if let focus, let change = try? await model.data.changes(message.id, since: since.source).changes.first(where: { $0.title.localizedStandardContains(focus) }) { model.state.compare?.focus = change.id }
        }
    }

    private static func view(_ edit: @escaping (inout ViewAs) -> Void) -> Scene {
        quote { model, _, _ in model.state.view.on = true; edit(&model.state.view); await settle(700) }
    }

    // Real events through the app's own queue, to check keys and drags.
    private static var window: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == "main" || $0.title == "Mailcatcher" } }
    private static func key(_ code: UInt16, _ characters: String) async {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let window, let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                           context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        await settle(250)
    }
    private static weak var under: NSView?
    /// Points from the top left of the window.
    private static func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) async {
        guard let window, let height = window.contentView?.bounds.height,
              let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        // Straight to the view under the pointer. A window in the background
        // drops the first click, and a check shouldn't take over someone's Mac.
        if type == .leftMouseDown { under = window.contentView?.superview?.hitTest(event.locationInWindow) }
        switch type {
        case .leftMouseDown: under?.mouseDown(with: event)
        default: under?.mouseUp(with: event)
        }
        await settle(60)
    }
    /// Drags the width handle by its strip, well below the bar itself. Without a
    /// distance nothing touches it.
    private static func grip(_ words: String, by distance: CGFloat? = nil, then more: @escaping @MainActor () async -> Void = {}) -> Scene {
        { model, mailbox in
            await open(words, model, mailbox)
            model.state.view.on = true
            await settle(700)
            guard let window, let height = window.contentView?.bounds.height else { return }
            let main = model.state.mainWidth, x = (window.contentView?.bounds.width ?? 0) - main / 2 + min(620, main - 40) / 2 + 8
            if let distance {
                window.makeKeyAndOrderFront(nil)
                for (type, move) in [(NSEvent.EventType.leftMouseDown, 0), (.leftMouseDragged, distance / 2), (.leftMouseDragged, distance), (.leftMouseUp, distance)] {
                    guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x + move, y: 150), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
                    window.sendEvent(event)
                    await settle(80)
                }
            }
            await more()
            print("SCENE width", model.state.view.width.map { String(Int($0)) } ?? "none", "of", Int(height), "key", window.isKeyWindow)
            await settle(400)
        }
    }
    static let readerScenes: [String: Scene] = [
        "try-keys": quote { model, _, _ in
            var seen = [String]()
            @MainActor func note() { if case .quickLook(let file, let page) = model.state.panel { seen.append("\(file).\(page)") } else { seen.append("closed") } }
            model.state.panel = .quickLook(file: 0, page: 0); await settle(600); note()
            await key(125, "\u{F701}"); note(); await key(125, "\u{F701}"); note(); await key(125, "\u{F701}"); note(); await key(126, "\u{F700}"); note()
            await key(124, "\u{F703}"); note(); await key(124, "\u{F703}"); note(); await key(124, "\u{F703}"); note(); await key(123, "\u{F702}"); note()
            await key(53, "\u{1B}"); note()
            model.state.panel = .quickLook(file: 0, page: 0); await settle(400); await key(49, " "); note()
            print("SCENE keys", seen.joined(separator: " "))
        },
        "try-peek": quote { model, _, _ in
            model.state.privacy = true; await settle(900)
            await mouse(.leftMouseDown, 658, 340); await settle(200)
            let count = "return String(document.querySelectorAll('mc-w[data-peek]').length)"
            let held = try? await model.state.canvas.webView?.callAsyncJavaScript(count, arguments: [:], in: nil, contentWorld: .defaultClient) as? String
            await mouse(.leftMouseUp, 658, 340); await settle(200)
            let after = try? await model.state.canvas.webView?.callAsyncJavaScript(count, arguments: [:], in: nil, contentWorld: .defaultClient) as? String
            print("SCENE peek", (held ?? nil) ?? "none", (after ?? nil) ?? "none")
        },
        "reader": quote { _, _, _ in },
        "text": quote { model, _, _ in model.state.format = .text },
        "source": quote { model, _, _ in model.state.format = .source },
        "display": quote { model, _, _ in model.state.inspector = .checks; model.state.pop = .display },

        "actions": { model, mailbox in await open(code, model, mailbox) },
        "actions-copied": { model, mailbox in if let message = await open(code, model, mailbox) { model.state.copied = message.id } },
        "actions-newer": { model, mailbox in
            await model.data.refresh()
            let codes = mailbox.messages.filter { $0.subject.contains(code) }
            model.state.open(codes.dropFirst().first?.id)
            await settle()
        },
        "actions-narrow": { model, mailbox in await open(code, model, mailbox); model.state.inspector = .checks; await settle() },
        "link": { model, mailbox in
            if let message = await open(code, model, mailbox) {
                // Registered, not saved. This never reaches anyone's preferences.
                UserDefaults.standard.register(defaults: [PreviewAddress.key(message): "https://bb-studio.preview.test"])
                model.state.pop = .link
            }
        },
        "link-new": { model, mailbox in
            await open(code, model, mailbox); model.state.pop = .link
        },
        "link-live": { model, mailbox in await open("take your payment", model, mailbox); model.state.pop = .link },

        "vas": view { _ in },
        "vas-phone": view { $0.device = .phone },
        "vas-phone-end": quote { model, _, message in
            model.state.view.on = true; model.state.view.device = .phone
            await settle(900)
            if let path = message.findings?.first(where: { $0.rule == "a11y.small_text" })?.path { model.state.canvas.reveal(path) }
        },
        "vas-desktop": view { $0.device = .desktop },
        "vas-dark": view { $0.look = .dark },
        "vas-both": view { $0.look = .both },
        "vas-grip": grip(quote),
        "vas-grip-click": grip(quote, by: 0),
        "vas-grip-drag": grip(quote, by: -60),
        "vas-grip-keys": grip(quote, by: 0) { await key(123, "\u{F702}"); await key(123, "\u{F702}") },
        "vas-grip-short": grip(code),
        "vas-images": view { $0.look = .both; $0.images = false },
        "vas-zoom": view { $0.look = .both; $0.images = false; $0.zoom = 150 },
        "vas-inbox": view { $0.inbox = true },
        "vas-inbox-try": quote { model, _, message in
            model.state.view.on = true; model.state.view.inbox = true
            model.state.trials[message.id] = "$4,620 for the workshop. Valid until 11 January."
        },

        "compare": compare(.slider),
        "compare-side": compare(.side),
        "compare-marks": compare(.marks),
        "compare-total": compare(.marks, "Total"),

        // These need mail the demo fleet doesn't send by itself.
        "compare-ab": { model, mailbox in
            guard let message = await open("Variant pair", model, mailbox), let pair = try? await mailbox.comparison(for: message) else { return print("SCENE no variants") }
            model.state.compare = CompareRequest(before: pair.a.id, after: pair.b.id, title: message.experiment, mode: .side)
            await settle(1200)
        },
        "compare-example": { model, mailbox in
            guard let message = await open(quote, model, mailbox), let example = mailbox.messages.last(where: { $0.subject.contains(quote) }), example.id != message.id else { return print("SCENE no example") }
            do { try await mailbox.projectAction(.save, name: message.project, ids: [example.id]) } catch { print("SCENE", error.localizedDescription) }
            print("SCENE baselines", model.data.baselines(for: message).map(\.label))
            model.state.compare = CompareRequest(before: example.id, after: message.id, title: "quote-ready", template: model.data.template(for: message)?.id)
            await settle(1200)
        },
        "images": { model, mailbox in await open("Remote pictures", model, mailbox) },

        "files": quote { model, _, _ in model.state.panel = .quickLook(file: 0, page: 0); await settle() },
        "files-page": quote { model, _, _ in model.state.panel = .quickLook(file: 0, page: 1); await settle() },
        "files-picture": quote { model, _, _ in model.state.panel = .quickLook(file: 1, page: 0); await settle() },

        "checks": quote { model, _, _ in model.state.inspector = .checks },
        "access": quote { model, _, message in model.state.inspector = .checks; await settle(600); pick("a11y.contrast", model, message) },
        "access-fix": quote { model, _, message in
            model.state.inspector = .checks; await settle(600); pick("a11y.contrast", model, message); model.state.previewFix = true
        },
        "access-dark": quote { model, _, message in
            model.state.inspector = .checks; model.state.view.on = true; model.state.view.look = .dark
            await settle(700); pick("a11y.contrast", model, message)
        },
        "changes": quote { model, _, _ in model.state.inspector = .changes },
        "change-total": quote { model, _, message in model.state.inspector = .changes; await settle(600); await change("Total", model, message) },
        "change-button": quote { model, _, message in model.state.inspector = .changes; await settle(600); await change("opens", model, message) },
        "details": quote { model, _, _ in model.state.inspector = .details },

        "dupes": { model, mailbox in await open(accepted, model, mailbox); model.state.inspector = .checks; await settle() },
        "dupes-compare": { model, mailbox in
            guard let message = await open(accepted, model, mailbox), let burst = Stacks.burst(around: message, in: mailbox.messages) else { return print("SCENE no burst") }
            model.state.compare = CompareRequest(before: burst.messages[0].id, after: burst.messages[1].id, title: message.title, duplicate: true, mode: .side)
            await settle(1200)
        },
        "secret": { model, mailbox in
            if let message = await open(key, model, mailbox) { model.state.inspector = .checks; await settle(500); pick("privacy.api_key", model, message) }
        },
        "privacy": { model, mailbox in
            if let message = await open(key, model, mailbox) { model.state.inspector = .checks; await settle(500); pick("privacy.api_key", model, message); model.state.privacy = true; await settle() }
        },
        "privacy-quote": quote { model, _, _ in model.state.privacy = true; await settle() },
        "privacy-code": { model, mailbox in await open(code, model, mailbox); model.state.privacy = true; await settle() }
    ]
}
#endif
