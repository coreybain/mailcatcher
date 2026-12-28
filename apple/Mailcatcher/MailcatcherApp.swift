import SwiftUI
import UserNotifications

@main
struct MailcatcherApp: App {
    @State private var mailbox: Mailbox
    @State private var focusSearch = false
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var application
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var settingsPage: SettingsPage = .general
    @State private var model = MacModel()
    #else
    @State private var settings = false
    @UIApplicationDelegateAdaptor(AppLifecycle.self) private var application
    #endif

    init() {
        // Install the delegate before the application finishes launching. A
        // notification response can precede the first SwiftUI view and Keychain.
        let mailbox = Mailbox()
        _mailbox = State(initialValue: mailbox)
        NotificationDelegate.shared.mailbox = mailbox
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
    }

    var body: some Scene {
        #if os(macOS)
        Window("Mailcatcher", id: "main") {
            root.frame(minWidth: 880, minHeight: 540)
                .environment(application.updates)
                #if DEBUG
                .task { await MacScenes.run(model, mailbox) }
                #endif
        }
        // The Scene remains alive when its content view closes. Resolve
        // openWindow here instead of retaining an action from a destroyed view.
        .onChange(of: mailbox.alerts.eventID) {
            revealInbox()
        }
        .watchFleet(mailbox, model, reveal: revealInbox)
        .onChange(of: application.updates.installFailed) {
            if application.updates.installFailed { showSettings(.updates) }
        }
        .defaultSize(width: 1160, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            MacCommands(model: model, mailbox: mailbox)
            CommandGroup(after: .appInfo) {
                Button("What’s New in Mailcatcher…") { showSettings(.updates) }
                    .disabled(application.updates.installed == nil)
                Button("Check for Updates…") {
                    showSettings(.updates)
                    Task { await application.updates.check() }
                }
                .disabled(!application.updates.configured || application.updates.phase == .installing)
            }
        }
        Settings {
            DeviceSettings(page: $settingsPage)
                .environment(mailbox)
                .environment(application.updates)
                .macModel(model)
        }
        MenuBarExtra {
            MacMenuBarInbox(open: revealInbox).environment(mailbox).macModel(model)
        } label: {
            MacMenuBarIcon().environment(mailbox).macModel(model)
        }
        .menuBarExtraStyle(.window)
        #else
        WindowGroup { root }
        #endif
    }

    #if os(macOS)
    private func revealInbox() {
        openWindow(id: "main")
        NSApp.activate()
        NSApp.mainWindow?.deminiaturize(nil)
        NSApp.mainWindow?.makeKeyAndOrderFront(nil)
    }

    private func showSettings(_ page: SettingsPage) {
        settingsPage = page
        openSettings()
    }
    #endif

    private var inbox: some View {
        #if os(macOS)
        MacWindow(showSettings: showSettings).macModel(model)
        #else
        InboxView(showSettings: { _ in settings = true }, focusSearch: $focusSearch)
            .sheet(isPresented: $settings) { DeviceSettings() }
        #endif
    }

    private var root: some View {
        inbox
            // Rebuild only on a user tap. This also closes nested inspector,
            // tag, and attachment sheets when a different alert is opened.
            .id(mailbox.alerts.eventID)
            .onChange(of: mailbox.alerts.eventID) {
                #if os(iOS)
                settings = false
                #endif
                focusSearch = false
            }
            .environment(mailbox)
            #if os(iOS)
            .task { await mailbox.begin() }
            .task(id: phase) {
                guard phase == .active else { return }
                mailbox.alerts.resume()
                while !Task.isCancelled {
                    if mailbox.started { await mailbox.refresh() }
                    do { try await Task.sleep(for: .seconds(4)) }
                    catch { return }
                }
            }
            #endif
    }
}

#if os(macOS)
@MainActor
private final class AppLifecycle: NSObject, NSApplicationDelegate {
    let updates = MacUpdates()
    private var updateChecks: Task<Void, Never>?
    private var polling: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateChecks = Task { await updates.monitor() }
        guard let mailbox = NotificationDelegate.shared.mailbox else { return }
        polling = Task {
            await mailbox.begin()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                await mailbox.refresh(scheduled: true)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        updateChecks?.cancel()
        polling?.cancel()
        NotificationDelegate.shared.mailbox?.alerts.stopLive()
        NotificationDelegate.shared.mailbox?.stopListener()
    }
}
#else
@MainActor
private final class AppLifecycle: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        NotificationDelegate.shared.mailbox?.alerts.registered(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationDelegate.shared.mailbox?.alerts.registrationFailed()
    }
}
#endif

@MainActor
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()
    weak var mailbox: Mailbox?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        #if os(macOS)
        if let tap = StationTap(userInfo: request.content.userInfo) { await FleetWatch.shared.open(tap); return }
        #endif
        guard let target = AlertTarget(userInfo: request.content.userInfo, isPush: request.trigger is UNPushNotificationTrigger) else { return }
        await MainActor.run { mailbox?.alerts.open(target) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let request = notification.request
        let push = request.trigger is UNPushNotificationTrigger
        #if os(macOS)
        if StationTap(userInfo: request.content.userInfo) != nil { return [.banner, .sound] }
        #endif
        guard let target = AlertTarget(userInfo: request.content.userInfo, isPush: push) else { return [] }
        let show = await present(target, isPush: push)
        return show ? [.banner, .sound] : []
    }

    private func present(_ target: AlertTarget, isPush: Bool) async -> Bool {
        guard let mailbox else { return false }
        if isPush {
            let summary = mailbox.messages.first { $0.id == target.messageID }
            return await mailbox.alerts.presentPush(target, summary: summary)
        }
        return mailbox.alerts.shouldPresent(target, isPush: false)
    }
}
