import Foundation
import AppKit
import OSLog

/// Notices when a Google Meet starts and stops.
///
/// Two signals, deliberately layered so the useful half never depends on the
/// permission-gated half:
///
///   1. **Audio activity** on a known browser process. Needs no extra permission and
///      is what actually drives auto-start.
///   2. **Tab title and URL** via Apple Events. Needs Automation permission and only
///      ever adds a nicer meeting name. If the user declines, detection still works.
public final class MeetDetector: @unchecked Sendable {

    public struct Meeting: Sendable, Equatable {
        public var code: String?          // e.g. "abc-defg-hij"
        public var title: String?         // tab title, minus the browser suffix
        public var url: String?
        public var hostBundleID: String?
        public var detectedAt: Date

        public var displayTitle: String {
            if let title, !title.isEmpty { return title }
            if let code { return "Google Meet \(code)" }
            return "Meeting"
        }
    }

    public enum Signal: Sendable, Equatable {
        case started(Meeting)
        case ended
    }

    private let log = Logger(subsystem: "com.timu.kulak", category: "MeetDetector")
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.timu.kulak.meetdetector")

    /// Audio must be present for this many consecutive polls before we call it a meeting.
    /// Stops a YouTube autoplay or a notification chime from triggering a recording.
    private let startConfirmations: Int
    /// And absent this many polls before we call it over, so a pause is not an ending.
    private let endConfirmations: Int
    private let pollInterval: TimeInterval

    private var audioPresentStreak = 0
    private var audioAbsentStreak = 0
    private var currentMeeting: Meeting?

    /// Set false to skip Apple Events entirely.
    public var allowAppleEvents = true

    public var onSignal: (@Sendable (Signal) -> Void)?
    public private(set) var isMeetingActive = false

    public init(pollInterval: TimeInterval = 2.0,
                startConfirmations: Int = 3,
                endConfirmations: Int = 8) {
        self.pollInterval = pollInterval
        self.startConfirmations = startConfirmations
        self.endConfirmations = endConfirmations
    }

    deinit { stop() }

    public func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: pollInterval, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Polling

    private func poll() {
        let browsersMakingSound = (try? AudioProcesses.matching(
            bundleFragments: ProcessTapRecorder.meetingHostBundleFragments))?
            .filter(\.isRunningOutput) ?? []

        let hasAudio = !browsersMakingSound.isEmpty

        if hasAudio {
            audioAbsentStreak = 0
            audioPresentStreak += 1
        } else {
            audioPresentStreak = 0
            audioAbsentStreak += 1
        }

        if !isMeetingActive, audioPresentStreak >= startConfirmations {
            // Only claim a meeting if a Meet tab is actually open, when we can see tabs.
            var meeting = Meeting(code: nil, title: nil, url: nil,
                                  hostBundleID: browsersMakingSound.first?.bundleID,
                                  detectedAt: Date())
            if allowAppleEvents, let found = Self.findMeetTab() {
                meeting.code = found.code
                meeting.title = found.title
                meeting.url = found.url
            } else if allowAppleEvents && AppleEventsPermission.status == .denied {
                // We cannot see tabs, so audio from a browser is all we have to go on.
                log.info("automation permission denied; falling back to audio-only detection")
            }
            isMeetingActive = true
            currentMeeting = meeting
            onSignal?(.started(meeting))
        } else if isMeetingActive, audioAbsentStreak >= endConfirmations {
            isMeetingActive = false
            currentMeeting = nil
            onSignal?(.ended)
        }
    }

    // MARK: - Tab inspection

    public struct TabInfo: Sendable {
        public let code: String?
        public let title: String?
        public let url: String?
        public let browser: String
    }

    /// Ask each running browser for a Google Meet tab. Returns the first hit.
    /// Every failure path returns nil rather than throwing: this is an enhancement,
    /// never a requirement.
    public static func findMeetTab() -> TabInfo? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

        // (bundle id, AppleScript app name, whether it uses Chrome's tab vocabulary)
        let browsers: [(String, String, Bool)] = [
            ("com.google.Chrome", "Google Chrome", true),
            ("company.thebrowser.Browser", "Arc", true),
            ("com.brave.Browser", "Brave Browser", true),
            ("com.microsoft.edgemac", "Microsoft Edge", true),
            ("com.vivaldi.Vivaldi", "Vivaldi", true),
            ("com.apple.Safari", "Safari", false),
        ]

        for (bundle, appName, chromeStyle) in browsers {
            guard running.contains(bundle) else { continue }
            guard let result = queryTabs(appName: appName, chromeStyle: chromeStyle) else { continue }
            for line in result.split(separator: "\n") {
                let parts = line.components(separatedBy: "\u{1F}")
                guard parts.count >= 2 else { continue }
                let url = parts[0], title = parts[1]
                guard url.contains("meet.google.com") else { continue }
                return TabInfo(code: meetCode(from: url),
                               title: cleanTitle(title),
                               url: url,
                               browser: appName)
            }
        }
        return nil
    }

    /// Extract "abc-defg-hij" from a Meet URL.
    public static func meetCode(from url: String) -> String? {
        guard let comps = URLComponents(string: url), let host = comps.host,
              host.contains("meet.google.com") else { return nil }
        let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return nil }
        let first = path.split(separator: "/").first.map(String.init) ?? path
        // Meet room codes look like xxx-xxxx-xxx. Anything else is a landing page.
        let pattern = #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#
        guard first.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return first
    }

    /// Strip the trailing " - Google Chrome" / " - Meet" noise from a tab title.
    public static func cleanTitle(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - Google Chrome", " - Arc", " - Brave", " - Microsoft Edge", " - Vivaldi", " - Safari"] {
            if t.hasSuffix(suffix) { t.removeLast(suffix.count) }
        }
        // "Meet - abc-defg-hij" carries no information a human wants in a filename.
        if t.hasPrefix("Meet - ") { t.removeFirst("Meet - ".count) }
        if t == "Google Meet" || t.isEmpty { return "" }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func queryTabs(appName: String, chromeStyle: Bool) -> String? {
        let script: String
        if chromeStyle {
            script = """
            tell application "\(appName)"
                set out to ""
                repeat with w in windows
                    repeat with t in tabs of w
                        set out to out & (URL of t) & (ASCII character 31) & (title of t) & linefeed
                    end repeat
                end repeat
                return out
            end tell
            """
        } else {
            script = """
            tell application "\(appName)"
                set out to ""
                repeat with w in windows
                    repeat with t in tabs of w
                        set out to out & (URL of t) & (ASCII character 31) & (name of t) & linefeed
                    end repeat
                end repeat
                return out
            end tell
            """
        }
        var error: NSDictionary?
        guard let apple = NSAppleScript(source: script) else { return nil }
        let descriptor = apple.executeAndReturnError(&error)
        if error != nil { return nil }
        return descriptor.stringValue
    }
}

/// Whether we may talk to other apps via Apple Events. Used only to explain the
/// degraded state to the user, never to block recording.
public enum AppleEventsPermission {
    public enum Status: Sendable { case granted, denied, notDetermined, unknown }

    public static var status: Status {
        // Probe a harmless target. Asking for the status without prompting is not
        // exposed publicly, so we ask System Events for its own name.
        let script = "tell application \"System Events\" to return name of current user"
        var error: NSDictionary?
        guard let apple = NSAppleScript(source: script) else { return .unknown }
        _ = apple.executeAndReturnError(&error)
        guard let error else { return .granted }
        let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
        switch code {
        case -1743: return .denied           // errAEEventNotPermitted
        case -1744: return .notDetermined    // errAEEventWouldRequireUserConsent
        default: return .unknown
        }
    }
}
