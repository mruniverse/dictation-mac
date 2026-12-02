import AppKit
import DictationCore
@preconcurrency import UserNotifications

/// Shows the user a notification. Gets only a title and the reason's text — never a transcript,
/// audio, key or window name.
@MainActor
protocol UserNotifying: AnyObject {
    /// `delivered` answers false when notifications are not authorized or the post failed.
    func post(title: String, body: String, delivered: @escaping @Sendable @MainActor (Bool) -> Void)
}

@MainActor
protocol Clipboard: AnyObject {
    /// Replaces the clipboard with plain text.
    func copy(_ text: String)
}

/// Non-secret switches: `UserDefaults` in the app, memory in tests.
protocol FeedbackPreferences: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Bool, forKey defaultName: String)
}

extension UserDefaults: FeedbackPreferences {}

/// What the user learns about each finished session without opening the menu: a notification for
/// every discard they did not choose themselves (cancel, declining the first send), and — unless
/// switched off — the transcript copied to the clipboard. Feed it the controller's `lastOutcome` on
/// every change; it acts once per new outcome (the outcome is nil while a session runs).
@MainActor
final class OutcomeFeedback: NSObject {
    static let title = "Dictation Mac"
    /// Only this boolean is stored.
    static let autoCopyKey = "autoCopyTranscript"
    /// The same reason again within this interval is not notified again.
    static let coalescingInterval: TimeInterval = 2

    /// A notification could not be shown: the status item shows an alert until the menu opens or
    /// the next recording starts.
    private(set) var needsAttention = false
    /// Called when `needsAttention` turns on after a failed post.
    var onChange: (() -> Void)?
    private(set) lazy var autoCopyItem: NSMenuItem = {
        let item = NSMenuItem(title: "Copiar transcrição automaticamente", action: #selector(toggleAutoCopy), keyEquivalent: "")
        item.target = self
        item.state = copiesAutomatically ? .on : .off
        return item
    }()

    private let notifier: UserNotifying
    private let clipboard: Clipboard
    private let preferences: FeedbackPreferences
    private let beep: @MainActor () -> Void
    private let now: @MainActor () -> TimeInterval
    private var observed: Outcome?
    private var lastNotified: (reason: DiscardReason, at: TimeInterval)?
    /// Changes whenever the flag is cleared, so a post that fails later does not raise it again.
    private var attentionEpoch = 0

    init(
        notifier: UserNotifying,
        clipboard: Clipboard,
        preferences: FeedbackPreferences = UserDefaults.standard,
        beep: @escaping @MainActor () -> Void = { NSSound.beep() },
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.notifier = notifier
        self.clipboard = clipboard
        self.preferences = preferences
        self.beep = beep
        self.now = now
    }

    /// On by default.
    var copiesAutomatically: Bool {
        get { preferences.object(forKey: Self.autoCopyKey) as? Bool ?? true }
        set {
            preferences.set(newValue, forKey: Self.autoCopyKey)
            autoCopyItem.state = newValue ? .on : .off
        }
    }

    func observe(_ outcome: Outcome?) {
        let previous = observed
        observed = outcome // first: acting may redraw, and the redraw observes this outcome again
        guard let outcome else { return clearAttention() } // a new recording started
        guard outcome != previous else { return } // the same outcome, drawn again
        switch outcome {
        case let .transcribed(text, _):
            if copiesAutomatically { clipboard.copy(text) }
        case let .discarded(reason, _):
            notify(reason, outcome.message)
        }
    }

    func menuOpened() {
        clearAttention()
    }

    /// A problem outside a session's outcome — for example, the shortcut could not be turned on.
    /// `text` is a reason only, never a transcript, key or window name.
    func notifyProblem(_ text: String) {
        post(text)
    }

    private func notify(_ reason: DiscardReason, _ body: String) {
        guard reason != .cancelled, reason != .transcriptionDeclined else { return }
        let time = now()
        if let last = lastNotified, last.reason == reason, time - last.at < Self.coalescingInterval { return }
        lastNotified = (reason, time)
        post(body)
    }

    private func post(_ body: String) {
        let epoch = attentionEpoch
        notifier.post(title: Self.title, body: body) { [weak self] delivered in
            guard let self, !delivered else { return }
            self.beep()
            guard epoch == self.attentionEpoch else { return }
            self.needsAttention = true
            self.onChange?()
        }
    }

    private func clearAttention() {
        attentionEpoch += 1
        needsAttention = false
    }

    @objc private func toggleAutoCopy() {
        copiesAutomatically.toggle()
    }
}

/// Banners through the Notification Center, asking for permission (alert, sound) at launch. It
/// exists only inside the app bundle; anywhere else (for example under `swift test`) nothing
/// touches the center and every post reports not delivered.
@MainActor
final class SystemNotifier: NSObject, UserNotifying, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?

    override init() {
        center = Bundle.main.bundleURL.pathExtension == "app" ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(title: String, body: String, delivered: @escaping @Sendable @MainActor (Bool) -> Void) {
        guard let center else { return delivered(false) }
        Task { @MainActor in
            let settings = await center.notificationSettings()
            guard [.authorized, .provisional].contains(settings.authorizationStatus),
                  settings.alertSetting == .enabled else { return delivered(false) }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            do {
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                delivered(true)
            } catch {
                delivered(false)
            }
        }
    }

    /// A menu-bar app may count as frontmost; show the banner anyway.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// The general pasteboard, plain text only.
@MainActor
final class GeneralPasteboard: Clipboard {
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
