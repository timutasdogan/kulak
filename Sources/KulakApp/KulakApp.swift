import SwiftUI
import AppKit
import KulakCore

extension Notification.Name {
    static let kulakWillTerminate = Notification.Name("com.timu.kulak.willTerminate")
    /// Sent between processes so a second launch raises the first instance's window
    /// instead of starting a second recorder.
    static let kulakShowPanel = Notification.Name("com.timu.kulak.showPanel")
}

@main
struct KulakApp: App {
    @StateObject private var state = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // A real window, not only a menu bar popover.
        //
        // A MenuBarExtra is invisible when the menu bar is full: macOS hides the
        // overflow behind the notch without saying so, and with no Dock icon either,
        // launching the app looked like nothing happened at all. The window is the
        // reliable way in; the menu bar item is a convenience when there is room.
        Window("Kulak", id: "panel") {
            MenuBarView()
                .environmentObject(state)
                .frame(width: 400)
                .fixedSize(horizontal: true, vertical: false)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarView()
                .environmentObject(state)
        } label: {
            // The elapsed time sits next to the icon so you never have to open the
            // panel to know a recording is still running.
            HStack(spacing: 4) {
                Image(systemName: state.menuBarSymbol)
                // Keeps counting through "Stopping…" too, same reasoning as the
                // panel's Header: a frozen clock is what hid the 2026-09-03 runaway.
                if state.isRecording || state.isBusy {
                    Text(state.elapsedText).monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Refuse to become a second instance.
        //
        // Two copies means two process taps and two microphone recorders running at
        // once, each unaware of the other. That is worse than a confusing no-op, and
        // it is exactly what happened when launching the app repeatedly appeared to do
        // nothing.
        let mine = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.timu.kulak")
            .filter { $0.processIdentifier != mine }

        if let existing = others.first {
            DistributedNotificationCenter.default().postNotificationName(
                .kulakShowPanel, object: nil, userInfo: nil, deliverImmediately: true)
            existing.activate(options: [.activateAllWindows])
            NSLog("[kulak] already running as pid \(existing.processIdentifier); raising it and exiting")
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Appear in the Dock. Unusual for a menu bar utility, but the menu bar cannot
        // be relied on here: on a Mac whose menu bar is already full the icon never
        // shows at all, and the Dock icon is then the only way to find the app.
        NSApp.setActivationPolicy(.regular)

        DistributedNotificationCenter.default().addObserver(
            forName: .kulakShowPanel, object: nil, queue: .main) { _ in
            AppDelegate.showPanel()
        }

        // Opening the app should visibly do something.
        DispatchQueue.main.async { AppDelegate.showPanel() }
    }

    /// Bring the panel forward, reopening it if it was closed.
    static func showPanel() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.title == "Kulak" }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Clicking the Dock icon, or launching again, reopens the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppDelegate.showPanel()
        return true
    }

    /// Closing the panel must not quit a recorder that is mid-meeting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        // Free the Whisper context; ggml's Metal teardown asserts if one is still
        // alive when static destructors run.
        NotificationCenter.default.post(name: .kulakWillTerminate, object: nil)
    }
}
