#if os(macOS) && DEBUG
import SwiftUI

extension MacScenes {
    static let inboxScenes: [String: Scene] = [
        "inbox": { model, mailbox in await start(model, mailbox) },
        "unstacked": { model, mailbox in model.state.stacking = false; await start(model, mailbox, "sign-in link") },
        "stack-open": { model, mailbox in
            await start(model, mailbox, "sign-in link")
            let stack = Stacks.group(mailbox.messages)[0]
            model.state.expanded = [stack.id]
            model.state.open(stack.messages[2].id)
        },
        "stack-copies": { model, mailbox in
            await start(model, mailbox, "was accepted")
            if let id = model.state.selection, let message = mailbox.messages.first(where: { $0.id == id }) { model.state.expanded = [Stacks.key(message)] }
        },
        "keys": { model, mailbox in await start(model, mailbox); await tryKeys(model, mailbox) },
        "arrival": { model, mailbox in
            // Send one more email while this waits, then compare. With
            // MAILCATCHER_SCENE_SCROLL the list is part of the way down.
            await start(model, mailbox, ProcessInfo.processInfo.environment["MAILCATCHER_SCENE_SCROLL"] == nil ? "Reset your password" : "weekly team digest")
            let before = (model.state.selection, model.state.selected, mailbox.messages.count)
            print("SCENE waiting"); fflush(stdout)
            for _ in 0..<150 where mailbox.messages.count == before.2 { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .milliseconds(900))
            print("SCENE arrived", mailbox.messages.count - before.2, "same email open", model.state.selection == before.0, "same selection", model.state.selected == before.1)
        },
        "filter-menu": { model, mailbox in await start(model, mailbox); openFilter() },
        "filtered": { model, mailbox in await start(model, mailbox); model.state.unreadOnly = true; model.state.inbox.filters.station = "M1 Macbook" },
        "search-list": { model, mailbox in await start(model, mailbox); model.state.search = "quote" },
        "search-empty": { model, mailbox in await start(model, mailbox); model.state.search = "receipt" },
        "folder": { model, mailbox in await start(model, mailbox); model.state.pop = .folder },
        "folder-filled": { model, mailbox in
            await start(model, mailbox)
            InboxActions(model, mailbox).newFolder(SmartFolder(name: "Production warnings", rules: ["Environment": "Staging", "Checks": "Has warnings"]))
        },
        "folder-open": { model, mailbox in
            await start(model, mailbox)
            model.personal.folders.append(SmartFolder(id: "shot", name: "Billing warnings", rules: ["Project": "Billing", "Checks": "Has warnings"]))
            model.state.show(.folder("shot"))
            InboxActions(model, mailbox).selectFirst()
        },
        "starred": { model, mailbox in await start(model, mailbox); star(model); model.state.show(.starred) },
        "starred-empty": { model, mailbox in await start(model, mailbox); model.state.show(.starred) },
        "star-card": { model, mailbox in await start(model, mailbox); star(model); model.state.pop = .star },
        "search": { model, mailbox in await start(model, mailbox); model.state.panel = .search(commands: false) },
        "search-offer": { model, mailbox in await start(model, mailbox); model.state.inbox.query.text = "bb st"; model.state.panel = .search(commands: false) },
        "search-tokens": { model, mailbox in
            await start(model, mailbox)
            model.state.inbox.query.tokens = [.station("BB Studio"), .pdf]
            model.state.panel = .search(commands: false)
        },
        "commands": { model, mailbox in await start(model, mailbox); model.state.panel = .search(commands: true) },
        "commands-phone": { model, mailbox in await start(model, mailbox); model.state.inbox.query.text = "phone"; model.state.panel = .search(commands: true) },
        "unsorted": { model, mailbox in await start(model, mailbox, "Priya viewed"); model.state.show(.project("Unsorted")) },
        "assign": { model, mailbox in
            await start(model, mailbox, "Priya viewed")
            model.state.show(.project("Unsorted"))
            try? await Task.sleep(for: .milliseconds(400))
            model.state.pop = .assign
        },
        "assign-for-real": { model, mailbox in await start(model, mailbox, "Priya viewed"); model.state.show(.project("Unsorted")); await assign(model, mailbox) },
        "environment": { model, mailbox in
            await start(model, mailbox, "take your payment")
            guard let message = InboxActions(model, mailbox).open else { return }
            do { try await model.data.correct(message, to: "Production") } catch { print("SCENE", error.localizedDescription) }
            model.state.pop = .environment
        },
        "list-privacy": { model, mailbox in await start(model, mailbox, "new API key"); model.state.privacy = true },
        "privacy-search": { model, mailbox in await start(model, mailbox); model.state.privacy = true; model.state.inbox.query.text = "quote"; model.state.panel = .search(commands: false) },
        "privacy-unsorted": { model, mailbox in await start(model, mailbox, "Priya viewed"); model.state.privacy = true; model.state.show(.project("Unsorted")) },
        "notices": { model, mailbox in await start(model, mailbox); await sidebar(model, mailbox) },
        "menubar": { model, mailbox in await start(model, mailbox); await menuBar(model, mailbox) },
        "menubar-privacy": { model, mailbox in await start(model, mailbox); model.state.privacy = true; await menuBar(model, mailbox) },
        "narrow": { model, mailbox in
            await start(model, mailbox)
            model.state.sidebar = false
            try? await Task.sleep(for: .milliseconds(900))
        },
        "menus": { model, mailbox in
            await start(model, mailbox, "sign-in link")
            print("SCENE active", NSApp.isActive, "main", NSApp.mainWindow != nil, "key", NSApp.keyWindow != nil)
            printMenus(["Message", "View", "File", "Help"])
            // Delete belongs to a field while someone types in it.
            model.state.inbox.finding = true
            try? await Task.sleep(for: .milliseconds(500))
            printMenus(["Message"])
        }
    ]

    /// The same start as the mock-up's: its default filters, the same emails
    /// read, and one open.
    private static func start(_ model: MacModel, _ mailbox: Mailbox, _ words: String = "Your quote from") async {
        // This Mac's own mail arrives first. Wait for the relay's.
        for _ in 0..<80 where mailbox.fleet.lastRefresh == nil { try? await Task.sleep(for: .milliseconds(50)) }
        let state = model.state, name = ProcessInfo.processInfo.environment["MAILCATCHER_SCENE"]
        if name != "unstacked" { state.stacking = true }
        if name != "narrow" { state.sidebar = true }
        model.personal.folders = MacPersonal.starterFolders
        model.personal.stars = [:]
        model.personal.hiddenSuggestions = []
        state.show(.inbox)
        let unread = ["was accepted", "new API key", "take your payment", "Two quotes expire", "Your weekly quote", "Your quote from"]
        let first = find("sign-in link", mailbox)?.id
        for message in mailbox.messages {
            let read = message.id != first && !unread.contains { message.subject.contains($0) }
            mailbox.projectLibrary.mark([message.id], read: read)
        }
        let id = find(words, mailbox)?.id
        state.open(id)
        // It may have been open already, which marks nothing.
        mailbox.projectLibrary.mark(id.map { [$0] } ?? [], read: true)
        // Popovers and menus hang from controls, so let the window settle.
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// Sends real key events through the window and checks what each one did.
    private static func tryKeys(_ model: MacModel, _ mailbox: Mailbox) async {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) else { return }
        let state = model.state, inbox = InboxActions(model, mailbox)
        window.makeKeyAndOrderFront(nil)
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) { window.sendEvent(event) }
            }
            try? await Task.sleep(for: .milliseconds(350))
        }
        func check(_ name: String, _ passed: Bool) { print("SCENE", passed ? "ok  " : "FAIL", name) }
        let down = "\u{F701}", up = "\u{F700}", right = "\u{F703}", left = "\u{F702}"
        let list = Stacks.group(inbox.visible)
        state.open(list[0].newest.id); try? await Task.sleep(for: .milliseconds(300))
        await key(125, down, .function); check("Down opens the next row", state.selection == list[1].newest.id)
        await key(126, up, .function); check("Up goes back", state.selection == list[0].newest.id)
        await key(124, right, .function); check("Right opens the stack", state.expanded.contains(list[0].id))
        await key(125, down, .function); check("Down steps into it", state.selection == list[0].messages[1].id)
        await key(123, left, .function); check("Left closes it", !state.expanded.contains(list[0].id))
        await key(125, down, .function); check("Down leaves a closed stack", state.selection == list[1].newest.id)
        await key(125, down, [.function, .shift]); check("Shift-Down selects two", state.selected.count == 2)
        await key(53, "\u{1B}"); check("Escape keeps one", state.selected.count == 1)
        state.open(list[1].newest.id); try? await Task.sleep(for: .milliseconds(300))
        await key(49, " "); check("Space opens files", state.panel == .quickLook(file: 0, page: 0))
        state.panel = nil; try? await Task.sleep(for: .milliseconds(300))
        // Typing has to stay typing.
        let open = state.selection, count = inbox.all.count
        state.inbox.finding = true; try? await Task.sleep(for: .milliseconds(400))
        for (code, text) in [(12, "q"), (32, "u"), (49, " "), (31, "o")] as [(UInt16, String)] { await key(code, text) }
        await key(51, "\u{7F}")
        check("The search field takes letters, space and Delete", state.search == "qu ")
        check("Typing changed nothing else", state.selection == open && inbox.all.count == count && state.panel == nil)
        await key(53, "\u{1B}"); check("Escape clears the search", state.search.isEmpty)
        await key(53, "\u{1B}"); state.open(list[0].newest.id); try? await Task.sleep(for: .milliseconds(300))
        await key(125, down, .function); check("Escape again gives the list the keyboard", state.selection == list[1].newest.id)
        state.panel = .search(commands: false); try? await Task.sleep(for: .milliseconds(500))
        for (code, text) in [(11, "b"), (11, "b")] as [(UInt16, String)] { await key(code, text) }
        await key(48, "\t"); check("Tab adds the filter", state.inbox.query.tokens == [.station("BB Studio")] && state.inbox.query.text.isEmpty)
        await key(125, down, .function); check("Down moves in the panel", state.inbox.query.index == 1)
        await key(51, "\u{7F}"); check("Delete takes the filter off", state.inbox.query.tokens.isEmpty)
        await key(53, "\u{1B}"); check("Escape closes the panel", state.panel == nil)

        await key(126, up, .function); check("and the list has the keyboard", state.selection == list[0].newest.id)

        // Escape closes whichever card is open.
        for pop in [MacPop.folder, .star, .environment] {
            if pop == .star { model.personal.stars[state.selection ?? ""] = Star() }
            state.pop = pop; try? await Task.sleep(for: .milliseconds(400))
            await key(53, "\u{1B}"); check("Escape closes the \(pop) card", state.pop == nil)
            state.pop = nil
        }
        model.personal.stars = [:]

        // Shortcuts, the way the app hands them to its menus.
        func menu(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = .command) async -> Bool {
            // From the keyboard layout, so Shift looks as it does in real use.
            let source = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
            source?.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            guard let source, let event = NSEvent(cgEvent: source) else { return false }
            // An active app does this as it changes. This one is in the background.
            for item in NSApp.mainMenu?.items ?? [] { if let menu = item.submenu { menu.delegate?.menuNeedsUpdate?(menu) } }
            let took = NSApp.mainMenu?.performKeyEquivalent(with: event) == true
            try? await Task.sleep(for: .milliseconds(350))
            return took
        }
        state.show(.inbox); state.open(list[0].newest.id); try? await Task.sleep(for: .milliseconds(300))
        _ = await menu(37, "l"); check("Command-L stars", state.pop == .star && model.personal.stars[list[0].newest.id] != nil)
        state.pop = nil
        _ = await menu(4, "H", [.command, .shift]); check("Shift-Command-H hides", state.privacy)
        _ = await menu(4, "H", [.command, .shift]); check("and shows again", !state.privacy)
        _ = await menu(40, "K", [.command, .shift]); check("Shift-Command-K runs commands", state.panel == .search(commands: true))
        let place = state.place
        _ = await menu(21, "4"); check("Other shortcuts wait behind the panel", state.place == place && state.panel != nil)
        _ = await menu(40, "k"); check("Command-K searches instead", state.panel == .search(commands: false))
        state.panel = nil
        _ = await menu(21, "4"); check("Command-4 goes to Fleet", state.place == .fleet)
        _ = await menu(3, "f"); check("Command-F comes back to the list", state.place == .mail)
        _ = await menu(8, "C", [.command, .shift]); check("Shift-Command-C copies the code", state.copied == list[0].newest.id)
        _ = await menu(32, "U", [.command, .shift]); check("Shift-Command-U marks unread", !mailbox.projectLibrary.readIDs.contains(list[0].newest.id))

        // Delete, then Undo, on the demo relay.
        await click(window, 300, 105); check("A click opens the first row", state.selection == list[0].newest.id)
        let gone = list[0].newest.id, total = mailbox.messages.count
        await key(51, "\u{7F}"); try? await Task.sleep(for: .seconds(1))
        check("Delete moves one email to Trash", mailbox.trashedIDs.contains(gone) && mailbox.messages.count == total - 1 && state.toast?.text == "Moved to Trash")
        check("and opens the next in the list", state.selection == list[0].messages[1].id)
        state.toast?.undo?(); try? await Task.sleep(for: .seconds(1))
        check("Undo brings it back", !mailbox.trashedIDs.contains(gone) && mailbox.messages.count == total)
    }

    /// A real click, in the mock-up's coordinates.
    private static func click(_ window: NSWindow, _ x: CGFloat, _ y: CGFloat) async {
        let point = NSPoint(x: x, y: (window.contentView?.bounds.height ?? 0) - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) { window.sendEvent(event) }
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(400))
    }

    private static func star(_ model: MacModel) {
        if let id = model.state.selection { model.personal.stars[id] = Star(note: "Show this one to Priya on Thursday", collections: ["Client demo"]) }
    }

    /// The sidebar with an update waiting, which a development build never has.
    private static func sidebar(_ model: MacModel, _ mailbox: Mailbox) async {
        let updates = MacUpdates(preferences: UserDefaults(suiteName: "mailcatcher.scene") ?? .standard, perform: { _ in
            UpdateReport(current: "0.2.2", configured: true, ready: "0.3.0")
        }, quit: {})
        await updates.start()
        let view = NSHostingView(rootView: MacSidebar(showSettings: { _ in }).frame(width: 200, height: 598).background(Look.bar)
            .environment(\.font, .system(size: 13)).foregroundStyle(Look.ink).environment(mailbox).environment(updates).macModel(model))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 598), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// The panel's own view in a plain window. The system won't open the real
    /// panel while the Mac is locked, which is when most captures run.
    private static func menuBar(_ model: MacModel, _ mailbox: Mailbox) async {
        let view = NSHostingView(rootView: MacMenuBarInbox(open: {}).environment(mailbox).macModel(model).clipShape(.rect(cornerRadius: 12)))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: view.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = view
        panel.isReleasedWhenClosed = false
        panel.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// Opens the filter menu. An open menu keeps the main thread, so this can't wait.
    private static func openFilter() {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 445, y: (window.contentView?.bounds.height ?? 0) - 26), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { window.sendEvent(event) }
            }
        }
    }

    /// Assigns the suggestion for real, then undoes it.
    private static func assign(_ model: MacModel, _ mailbox: Mailbox) async {
        let state = model.state, inbox = InboxActions(model, mailbox)
        func check(_ name: String, _ passed: Bool) { print("SCENE", passed ? "ok  " : "FAIL", name) }
        func unsorted() -> Int { mailbox.messages.count { $0.project == "Unsorted" } }
        guard let suggestion = ProjectSuggestion.next(in: inbox.all, rules: mailbox.projectRules ?? [:], options: mailbox.projectOptions ?? [:], hidden: []) else { return print("SCENE FAIL no suggestion") }
        let before = unsorted()
        do {
            for future in [false, true] {
                let draft = try await mailbox.previewAssignment(name: suggestion.project, ids: suggestion.ids)
                guard let choice = draft.preview.choices?.first(where: { $0.scope == (future ? .sender : .selected) }) else { return print("SCENE FAIL no choice") }
                model.commands.confirm(draft, choice: choice, future: future, mailbox: mailbox)
                for _ in 0..<40 where state.toast == nil { try await Task.sleep(for: .milliseconds(100)) }
                print("SCENE toast:", state.toast?.text ?? "none")
                check("moved every suggested email", unsorted() == before - suggestion.ids.count)
                check("a rule only when asked", (mailbox.projectRules?[suggestion.project]?.contains(suggestion.sender) == true) == future)
                state.toast?.undo?(); state.toast = nil
                for _ in 0..<40 where unsorted() != before { try await Task.sleep(for: .milliseconds(100)) }
                try await Task.sleep(for: .milliseconds(500))
                check("Undo puts them back", unsorted() == before && mailbox.projectRules?[suggestion.project]?.contains(suggestion.sender) == false)
                state.toast = nil
            }
        } catch { print("SCENE FAIL", error.localizedDescription) }
    }

    static func printMenus(_ names: Set<String>) {
        for top in NSApp.mainMenu?.items ?? [] where names.contains(top.title) {
            print("MENU", top.title)
            // What opening the menu does.
            if let menu = top.submenu { menu.delegate?.menuNeedsUpdate?(menu); menu.delegate?.menuWillOpen?(menu); menu.update() }
            for item in top.submenu?.items ?? [] where !item.isHidden {
                let flags = item.keyEquivalentModifierMask
                let keys = item.keyEquivalent.isEmpty ? "" : (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + (item.keyEquivalent == "\u{8}" ? "⌫" : item.keyEquivalent.uppercased())
                print("  ", item.isSeparatorItem ? "-" : (item.state == .on ? "✓ " : "") + item.title, keys, item.isEnabled || item.isSeparatorItem ? "" : "(off)")
            }
        }
    }
}
#endif
