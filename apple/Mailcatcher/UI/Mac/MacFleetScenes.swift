#if os(macOS) && DEBUG
import SwiftUI
import WebKit

extension MacScenes {
    static let fleetScenes: [String: Scene] = fleetStates.mapValues { scene in
        { model, mailbox in
            // This Mac's own mail can be here before the rest of the fleet.
            for _ in 0..<80 where mailbox.fleet.lastRefresh == nil { await pause(0.1) }
            await scene(model, mailbox)
            await drawWindow(model.state)
        }
    }

    /// Nothing can capture the screen while the Mac is locked. With
    /// `MAILCATCHER_SCENE_PNG` set, the app draws its own window to that file.
    private static func drawWindow(_ state: MacState) async {
        guard let path = ProcessInfo.processInfo.environment["MAILCATCHER_SCENE_PNG"], let view = window?.contentView?.superview else { return }
        try? await Task.sleep(for: .milliseconds(900))
        view.layoutSubtreeIfNeeded()
        guard let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        let image = NSImage(size: view.bounds.size)
        var pages = [(NSImage, CGRect)]()
        func collect(_ child: NSView) async {
            if let web = child as? WKWebView, let page = try? await web.takeSnapshot(configuration: nil) { pages.append((page, web.convert(web.bounds, to: view))) }
            for next in child.subviews { await collect(next) }
        }
        await collect(view)
        // Pages are drawn on top, so leave out the ones a card or sheet covers.
        if state.pop != nil { pages = [] } else if state.panel != nil { pages = pages.suffix(1) }
        image.lockFocus()
        picture.draw(in: view.bounds)
        for (page, frame) in pages { page.draw(in: view.isFlipped ? CGRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height) : frame) }
        image.unlockFocus()
        guard let data = image.tiffRepresentation, let final = NSBitmapImageRep(data: data) else { return }
        try? final.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
    }

    private static var window: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == "main" || $0.title == "Mailcatcher" } }

    /// Clicks a real control, at a point measured from the window's top left.
    private static func click(_ x: Double, _ y: Double) async {
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        let point = CGPoint(x: x, y: (window.contentView?.superview?.bounds.height ?? 0) - y)
        func send(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            window.sendEvent(event)
        }
        send(.leftMouseDown)
        await pause(0.08)
        send(.leftMouseUp)
        await pause(0.3)
    }
    private static func type(_ text: String) {
        guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0) else { return }
        window.sendEvent(event)
    }
    private static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    /// Lets a script outside act at the right moment.
    private static func signal(_ name: String) { FileManager.default.createFile(atPath: "/tmp/mailcatcher-scene-" + name, contents: nil) }

    private static func trace(_ model: MacModel, _ words: String) async {
        model.state.go(.fleet)
        model.state.panel = .trace(words)
        await pause(0.6)
        await click(837, 116)
    }
    private static func test(_ model: MacModel, _ mailbox: Mailbox) async {
        let id = find("Your quote from", mailbox)?.id
        model.state.open(id)
        if let id { model.state.panel = .test(id) }
        await pause(1.5)
    }

    private static let fleetStates: [String: Scene] = [
        "fleet": { model, _ in model.state.go(.fleet) },
        "fleet-station": { model, mailbox in station(model, mailbox) },
        "fleet-relay": { model, _ in model.state.go(.fleet); model.state.station = "relay" },
        "fleet-diagnose": { model, mailbox in
            station(model, mailbox)
            if let relay = mailbox.relay, let id = model.state.station { await MacFleetWork.shared.diagnose(id, relay) }
        },
        "relay-down": { model, mailbox in station(model, mailbox); signal("up"); await pause(9) },
        "update": { model, _ in model.state.go(.fleet); model.state.panel = .update },
        "updating": { model, mailbox in
            model.state.go(.fleet)
            model.state.panel = .update
            await update(mailbox, for: 9)
        },
        "updated": { model, mailbox in
            model.state.go(.fleet)
            model.state.panel = .update
            await update(mailbox, for: 60)
        },
        "trace": { model, _ in model.state.go(.fleet); model.state.panel = .trace("") },
        "trace-words": { model, _ in model.state.go(.fleet); model.state.panel = .trace("sam@westlake.test") },
        "steps": { model, mailbox in
            // "go:fleet;click:900,20;type:Hello;wait:2;signal:ready"
            for step in (ProcessInfo.processInfo.environment["MAILCATCHER_SCENE_STEPS"] ?? "").split(separator: ";") {
                let parts = step.split(separator: ":", maxSplits: 1).map(String.init), value = parts.count > 1 ? parts[1] : ""
                switch parts[0] {
                case "go": model.state.go(value == "fleet" ? .fleet : value == "templates" ? .templates : value == "journeys" ? .journeys : .mail); await model.data.refresh()
                case "station": station(model, mailbox)
                case "test": await test(model, mailbox)
                case "listener": model.state.open(find("Your quote from", mailbox)?.id); model.state.pop = .listener; await pause(0.6)
                case "trace": await trace(model, value)
                case "template": model.state.template = model.data.templates.first { $0.name == value }?.id; await pause(1)
                case "click": let at = value.split(separator: ",").compactMap { Double($0) }; if at.count == 2 { await click(at[0], at[1]) }
                case "type": for character in value { type(String(character)); await pause(0.03) }
                case "wait": await pause(Double(value) ?? 1)
                case "signal": signal(value)
                default: print("Unknown step", step)
                }
            }
        },
        "templates": { model, _ in await templates(model) },
        "template-name": { model, _ in
            await templates(model)
            if let id = model.data.templates.first(where: { $0.suggested && $0.name.contains("Studio") })?.id { model.state.pop = .templateName(id) }
        },
        "template-history": { model, _ in
            await templates(model)
            let template = model.data.templates.first { $0.name == "quote-ready" }
            model.state.template = template?.id
            model.state.picks = Array((template?.history.map(\.number) ?? []).prefix(3).enumerated().filter { $0.offset != 1 }.map(\.element))
            try? await Task.sleep(for: .seconds(2))
        },
        "journeys": { model, mailbox in await journeys(model, mailbox) },
        "journeys-step": { model, mailbox in await journeys(model, mailbox); model.state.pop = .journeyStep(5) },
        "journeys-new": { model, mailbox in await journeys(model, mailbox); model.state.panel = .newJourney },
        "simulator": { model, mailbox in model.state.open(find("Your quote from", mailbox)?.id); model.state.pop = .listener },
        "test": { model, mailbox in await test(model, mailbox) },
        "fleet-private": { model, mailbox in station(model, mailbox); model.state.privacy = true },
        "templates-private": { model, _ in model.state.privacy = true; await templates(model) },
        "test-private": { model, mailbox in
            model.state.privacy = true
            if let id = find("Your quote from", mailbox)?.id { model.state.panel = .test(id) }
            try? await Task.sleep(for: .seconds(1))
        }
    ]

    private static func station(_ model: MacModel, _ mailbox: Mailbox) {
        model.state.go(.fleet)
        model.state.station = (mailbox.fleetStations.first { $0.name.contains("ubuntu") } ?? mailbox.fleetStations.first)?.id
    }

    private static func templates(_ model: MacModel) async {
        model.state.go(.templates)
        for _ in 0..<30 where model.data.templates.isEmpty { await model.data.refresh(); try? await Task.sleep(for: .milliseconds(200)) }
        try? await Task.sleep(for: .seconds(3))
    }

    private static func journeys(_ model: MacModel, _ mailbox: Mailbox) async {
        model.state.go(.journeys)
        for _ in 0..<20 where model.data.library.items.journeys?.isEmpty != false { await model.data.refresh(); try? await Task.sleep(for: .milliseconds(200)) }
    }

    private static func update(_ mailbox: Mailbox, for seconds: Double) async {
        guard let relay = mailbox.relay else { return }
        let run = MacFleetWork.shared.update
        let service = UpdateRun.Service(send: { try await relay.command($0, kind: "update") }, poll: { try await relay.commandProgress($0) },
                                        pause: { try await Task.sleep(for: .milliseconds(300)) }, changed: { await mailbox.refresh() },
                                        ending: { UpdateRun.finished(UpdateRow.plan(mailbox), target: UpdateRow.target(mailbox) ?? "") })
        let work = Task { await run.start(UpdateRow.plan(mailbox).filter(\.updatable).map { .init(id: $0.id, name: $0.station.name) }, service) }
        for _ in 0..<Int(seconds * 5) where run.progress.isEmpty || run.running { try? await Task.sleep(for: .milliseconds(200)) }
        _ = work
    }
}
#endif
