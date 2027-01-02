// macq menu bar app: the menu bar item, the panel's window and the command line.
import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

/// A borderless window that still takes the keyboard.
final class PanelWindow: NSPanel {
    var onEscape: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape() }
}

/// Lets the first click on a button count, though the app is not active.
final class FirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class MenuBar: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var item: NSStatusItem!
    private var panel: PanelWindow!
    private let state = PanelState()
    private var latest: Result<Status, FetchError>?
    private var fetching = false
    private var again = false
    /// The end of the newest result handled; nil until the first status, so a quit replays nothing.
    private var announcedThrough: Double?
    private var outsideClicks: Any?
    /// `seen` as it was when the panel opened, so what was new stays listed while it is read.
    private var seenAtOpen: Double = 0

    /// When the panel was last looked at; failures after this mark the icon.
    private var seen: Double {
        get { UserDefaults.standard.double(forKey: "seen") }
        set { UserDefaults.standard.set(newValue, forKey: "seen") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: "seen") == nil { seen = Date().timeIntervalSince1970 }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.font = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)
        item.button?.imagePosition = .imageLeading
        item.button?.image = statusImage(.idle, progress: 0, waiting: 0, running: false)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        makePanel()
        UNUserNotificationCenter.current().delegate = self
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    private func makePanel() {
        panel = PanelWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the view draws its own, which follows it as it grows
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.close() }
        state.moveToFront = { [weak self] in self?.act(.next, $0) }
        state.cancel = { [weak self] in self?.act(.cancel, $0) }
        state.toggleLogin = { [weak self] in self?.toggleLogin() }
        state.quit = { NSApp.terminate(nil) }
        state.installTool = { [weak self] in self?.installTool(replace: $0) }
        state.copyInstructions = { [weak self] in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(agentInstructions, forType: .string)
            self?.state.copied = true
        }
        state.setNotify = { [weak self] in self?.setNotify($0) }
        panel.contentView = FirstClickView(rootView: PanelRoot(state: state))
    }

    // MARK: status

    private func refresh() {
        if fetching { return }
        fetching = true
        DispatchQueue.global().async {
            let result = fetch()
            DispatchQueue.main.async {
                self.fetching = false
                self.latest = result
                if case .success(let status) = result { self.announce(status) }
                self.show()
                if self.again {
                    self.again = false
                    self.refresh()
                }
            }
        }
    }

    /// For after an action: a status already being read may predate it.
    private func refreshAgain() {
        if fetching { again = true } else { refresh() }
    }

    private func show() {
        guard let latest else { return }
        let shown = present(latest, seen: state.isOpen ? seenAtOpen : seen)
        if state.isOpen { seen = max(seen, shown.asOf ?? 0) }
        let icon: Icon = state.isOpen && shown.icon == .failed ? .busy : shown.icon
        item.button?.image = statusImage(icon, progress: shown.progress,
                                         waiting: shown.waiting.count, running: !shown.heroes.isEmpty)
        item.button?.appearsDisabled = shown.icon == .idle && shown.title.isEmpty
        item.button?.title = shown.title.isEmpty ? "" : " " + shown.title
        item.button?.toolTip = state.isOpen ? nil : shown.tooltip
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(still || !state.isOpen ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
            state.shown = shown
        }
    }

    // MARK: panel

    @objc private func toggle() {
        if state.isOpen { close() } else { open() }
    }

    private func open() {
        guard let button = item.button, let window = button.window,
              let screen = window.screen ?? NSScreen.main else { return }
        let anchor = window.frame
        let size = NSSize(width: PanelMetrics.width + 2 * PanelMetrics.margin,
                          height: min(PanelMetrics.maxHeight, anchor.minY - screen.visibleFrame.minY))
        let wanted = anchor.midX - PanelMetrics.width * PanelMetrics.anchorX - PanelMetrics.margin
        let x = min(max(wanted, screen.visibleFrame.minX - PanelMetrics.margin + 8),
                    screen.visibleFrame.maxX - size.width + PanelMetrics.margin - 8)
        panel.setFrame(NSRect(x: x, y: anchor.minY - size.height, width: size.width,
                              height: size.height), display: false)
        seenAtOpen = seen
        state.asking = nil
        state.problem = nil
        state.loginOn = SMAppService.mainApp.status == .enabled
        if case .installed = CommandLineTool.status { state.toolInstalled = true }
        else { state.toolInstalled = false }
        state.askingReplace = false
        state.copied = false
        state.showingSettings = false
        state.notify = AppSettings.notify
        state.isOpen = true
        show()
        panel.makeKeyAndOrderFront(nil)
        button.highlight(true)
        outsideClicks = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.close() }
        refresh()
    }

    private func close() {
        guard state.isOpen else { return }
        state.isOpen = false  // takes the views down, so nothing animates unseen
        panel.orderOut(nil)
        item.button?.highlight(false)
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        show()
    }

    /// Switching apps by keyboard. A click on the item itself is left to `toggle`.
    func windowDidResignKey(_ notification: Notification) {
        if let frame = item.button?.window?.frame, frame.contains(NSEvent.mouseLocation) { return }
        close()
    }

    // MARK: actions

    private func act(_ action: Action, _ jobID: String) {
        state.problem = nil
        DispatchQueue.global().async {
            let problem = performAction(action, jobID)
            DispatchQueue.main.async {
                self.state.problem = problem.map { "macq did not do that: \($0)" }
                self.refreshAgain()
            }
        }
    }

    private func installTool(replace: Bool) {
        state.problem = nil
        state.askingReplace = false
        if !replace, case .taken = CommandLineTool.status {
            state.askingReplace = true
            return
        }
        state.problem = CommandLineTool.install(replace: replace)
        state.toolInstalled = state.problem == nil
    }

    private func toggleLogin() {
        let login = SMAppService.mainApp
        do {
            if login.status == .enabled {
                try login.unregister()
            } else {
                try login.register()
                if login.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            state.problem = "Open at login did not change: \(error.localizedDescription)"
        }
        state.loginOn = login.status == .enabled
    }

    // MARK: notifications

    private func announce(_ status: Status) {
        let found = announcements(status, AppSettings.notify, through: announcedThrough)
        announcedThrough = found.through
        for banner in found.banners {
            let content = UNMutableNotificationContent()
            content.title = banner.title
            content.body = banner.body
            if banner.sound { content.sound = .default }
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: banner.id, content: content, trigger: nil))
        }
    }

    /// Asks macOS for permission the first time; a refusal turns the choice back off.
    private func setNotify(_ choice: Notify) {
        // turned on: only what ends from now, not what ended since the last check
        if AppSettings.notify == .off {
            announcedThrough = announcedThrough.map { max($0, Date().timeIntervalSince1970) }
        }
        AppSettings.notify = choice
        state.notify = choice
        state.problem = nil
        guard choice != .off else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
            [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self, !granted else { return }
                AppSettings.notify = .off
                self.state.notify = .off
                self.state.problem =
                    "macq menu cannot show notifications; allow them for it in System Settings › Notifications."
            }
        }
    }
}

extension MenuBar: UNUserNotificationCenterDelegate {
    /// So a banner shows even while the app counts as in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// Clicking a banner opens the panel.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            DispatchQueue.main.async { if !self.state.isOpen { self.open() } }
        }
        completionHandler()
    }
}

// MARK: - entry

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--render" {
    func value(_ flag: String) -> Double? {
        arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil }
    }
    print(render(present(fetch(), seen: value("--seen") ?? 0), now: value("--now")))
    exit(0)
}
if arguments.first == "--announce", arguments.count >= 2, let notify = Notify(rawValue: arguments[1]) {
    guard case .success(let status) = fetch() else { exit(1) }
    let found = announcements(status, notify,
                              through: arguments.count > 2 ? Double(arguments[2]) : nil)
    print("through: \(Int(found.through))")
    for banner in found.banners {
        print("\(banner.title) | \(banner.body) | \(banner.sound ? "sound" : "silent")")
    }
    exit(0)
}
if arguments.first == "--act", arguments.count == 3, let action = Action(rawValue: arguments[1]) {
    if let problem = performAction(action, arguments[2]) {
        print(problem)
        exit(1)
    }
    exit(0)
}

if arguments.first == "--install-cli" {
    let replace = arguments.contains("--replace")
    let taken: Bool
    if case .taken = CommandLineTool.status { taken = true } else { taken = false }
    if let problem = CommandLineTool.install(replace: replace) {
        print(problem)
        exit(taken && !replace ? 3 : 1)
    }
    exit(0)
}
if arguments.first == "--agent-instructions" {
    print(agentInstructions)
    exit(0)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = MenuBar()
application.delegate = delegate
application.run()
