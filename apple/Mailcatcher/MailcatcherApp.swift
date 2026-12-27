import SwiftUI
import UserNotifications

@main
struct MailcatcherApp: App {
    @State private var mailbox: Mailbox
    @State private var settings = false
    @State private var focusSearch = false
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var application
    @Environment(\.openWindow) private var openWindow
    @State private var settingsPage: SettingsPage = .devices
    #else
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
        }
        // The Scene remains alive when its content view closes. Resolve
        // openWindow here instead of retaining an action from a destroyed view.
        .onChange(of: mailbox.alerts.eventID) {
            revealInbox()
        }
        .onChange(of: application.updates.installFailed) {
            if application.updates.installFailed { showSettings(.updates) }
        }
        .defaultSize(width: 1160, height: 780)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                Button("What’s New in Mailcatcher…") { showSettings(.updates) }
                    .disabled(application.updates.installed == nil)
                Button("Check for Updates…") {
                    showSettings(.updates)
                    Task { await application.updates.check() }
                }
                .disabled(!application.updates.configured || application.updates.phase == .installing)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { showSettings(.devices) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("Inbox") {
                Button("Refresh") { Task { await mailbox.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Find Messages") { focusSearch = true }
                    .keyboardShortcut("f", modifiers: .command)
            }
        }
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
        revealInbox()
        settingsPage = page
        settings = true
    }
    #endif

    private var root: some View {
        InboxView(settings: $settings, focusSearch: $focusSearch)
            // Rebuild only on a user tap. This also closes nested inspector,
            // tag, and attachment sheets when a different alert is opened.
            .id(mailbox.alerts.eventID)
            #if os(macOS)
            .sheet(isPresented: $settings, onDismiss: { settingsPage = .devices }) {
                DeviceSettings(page: $settingsPage)
            }
            #else
            .sheet(isPresented: $settings) { DeviceSettings() }
            #endif
            .onChange(of: mailbox.alerts.eventID) {
                settings = false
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
        guard let target = AlertTarget(userInfo: request.content.userInfo, isPush: request.trigger is UNPushNotificationTrigger) else { return }
        await MainActor.run { mailbox?.alerts.open(target) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let request = notification.request
        let push = request.trigger is UNPushNotificationTrigger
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
