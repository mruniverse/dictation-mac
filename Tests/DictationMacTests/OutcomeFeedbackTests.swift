import AppKit
import DictationCore
@testable import DictationMac
import XCTest

/// What the user learns about each finished session without opening the menu: a notification for
/// every discard they did not choose, and the transcript on the clipboard. Doubles only: no
/// Notification Center, pasteboard, defaults or sound.
@MainActor
final class OutcomeFeedbackTests: XCTestCase {
    private var notifier: FakeNotifier!
    private var clipboard: FakeClipboard!
    private var preferences: MemoryPreferences!
    private var clock: TimeInterval = 100
    private var beeps = 0
    private var feedback: OutcomeFeedback!

    override func setUp() async throws {
        notifier = FakeNotifier()
        clipboard = FakeClipboard()
        preferences = MemoryPreferences()
        feedback = makeFeedback()
    }

    private func makeFeedback() -> OutcomeFeedback {
        OutcomeFeedback(
            notifier: notifier, clipboard: clipboard, preferences: preferences,
            beep: { [unowned self] in beeps += 1 }, now: { [unowned self] in clock }
        )
    }

    /// One session as the menu sees it: `lastOutcome` is nil from `start()` until the session ends.
    private func session(_ outcome: Outcome) {
        feedback.observe(nil)
        feedback.observe(outcome)
    }

    // MARK: Notifications

    func testEveryDiscardTheUserDidNotChooseIsNotifiedWithItsReasonOnly() {
        let reasons: [DiscardReason] = [
            .suspended, .permissionDenied, .capture(.noInputDevice), .capture(.deviceChanged),
            .capture(.engineFailure), .tooShort, .silent, .transcriptionUnavailable, .transcriptionKeyNotLoaded,
            .transcriptionKeychainUnavailable, .transcriptionNotAuthorized, .transcriptionTimedOut,
            .transcriptionUnauthorized, .transcriptionRateLimited, .transcriptionEmpty, .transcriptionFailed,
        ]
        for reason in reasons {
            session(.discarded(reason, duration: 2.0))
        }

        XCTAssertEqual(notifier.posts.map(\.title), Array(repeating: "Dictation Mac", count: reasons.count))
        XCTAssertEqual(notifier.posts.map(\.body), reasons.map { Outcome.discarded($0, duration: 2.0).message })
        XCTAssertEqual(
            notifier.posts.first { $0.body.hasPrefix("Chave de API") }?.body,
            "Chave de API não carregada nesta execução — áudio descartado (2,0 s)"
        )
    }

    func testCancelAndDeclineAreTheUsersOwnChoiceAndAreNotNotified() {
        session(.discarded(.cancelled, duration: 2.0))
        session(.discarded(.transcriptionDeclined, duration: 2.0))

        XCTAssertTrue(notifier.posts.isEmpty)
        XCTAssertEqual(beeps, 0)
    }

    func testATranscriptIsNeverNotified() {
        session(.transcribed("frase ditada sintética", duration: 2.0))
        clock += 5
        session(.discarded(.transcriptionFailed, duration: 2.0))

        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertFalse(notifier.posts.contains { $0.body.contains("frase ditada") || $0.title.contains("frase ditada") })
    }

    func testTheSameReasonWithinTwoSecondsIsCoalesced() {
        session(.discarded(.silent, duration: 1.0))
        clock += 1.75
        session(.discarded(.silent, duration: 1.2))
        XCTAssertEqual(notifier.posts.count, 1)

        clock += 0.25 // exactly 2 s after the notified one
        session(.discarded(.silent, duration: 1.3))
        XCTAssertEqual(notifier.posts.map(\.body), [
            Outcome.discarded(.silent, duration: 1.0).message,
            Outcome.discarded(.silent, duration: 1.3).message,
        ])
        session(.discarded(.tooShort, duration: 0.2))
        XCTAssertEqual(notifier.posts.count, 3, "another reason is not coalesced")
    }

    func testRenderingTheSameOutcomeAgainIsNotANewOutcome() {
        session(.discarded(.transcriptionFailed, duration: 2.0))
        clock += 10
        feedback.observe(.discarded(.transcriptionFailed, duration: 2.0))
        feedback.menuOpened()
        feedback.observe(.discarded(.transcriptionFailed, duration: 2.0))

        XCTAssertEqual(notifier.posts.count, 1)
    }

    func testDeliveredNotificationNeedsNoFallback() {
        session(.discarded(.silent, duration: 1.0))

        XCTAssertEqual(beeps, 0)
        XCTAssertFalse(feedback.needsAttention)
    }

    func testAProblemOutsideASessionIsNotifiedWithItsTextAndFallsBackLikeADiscard() {
        feedback.notifyProblem("Não foi possível registrar Ctrl+Shift+D — use Iniciar e Parar")

        XCTAssertEqual(notifier.posts.map(\.title), ["Dictation Mac"])
        XCTAssertEqual(notifier.posts.map(\.body), ["Não foi possível registrar Ctrl+Shift+D — use Iniciar e Parar"])
        XCTAssertEqual(clipboard.copies, [])

        notifier.delivers = false
        feedback.notifyProblem("Atalho não ativado: microfone negado")
        XCTAssertEqual(notifier.posts.count, 2, "problems are never coalesced away")
        XCTAssertEqual(beeps, 1)
        XCTAssertTrue(feedback.needsAttention)
    }

    func testUnauthorizedNotificationsBeepAndFlagTheStatusItemUntilTheMenuOpens() {
        notifier.delivers = false
        var changes = 0
        feedback.onChange = { changes += 1 }

        session(.discarded(.transcriptionKeyNotLoaded, duration: 2.0))

        XCTAssertEqual(beeps, 1)
        XCTAssertTrue(feedback.needsAttention)
        XCTAssertEqual(changes, 1, "the status item is redrawn")
        feedback.observe(.discarded(.transcriptionKeyNotLoaded, duration: 2.0))
        XCTAssertTrue(feedback.needsAttention, "a re-render keeps the flag")
        feedback.menuOpened()
        XCTAssertFalse(feedback.needsAttention)
    }

    func testARedrawFromTheFallbackItselfIsNotANewOutcome() {
        notifier.delivers = false // answers inside `post`, as the notifier does outside a bundle
        feedback.onChange = { [unowned self] in feedback.observe(.discarded(.silent, duration: 1.0)) } // like render()

        session(.discarded(.silent, duration: 1.0))

        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertEqual(beeps, 1)
    }

    func testANewRecordingClearsTheFallbackFlagAndALateFailureDoesNotRaiseItAgain() {
        notifier.delivers = nil // the Notification Center answers later
        session(.discarded(.silent, duration: 1.0))
        feedback.observe(nil) // the next recording started meanwhile

        notifier.answer(false)

        XCTAssertEqual(beeps, 1)
        XCTAssertFalse(feedback.needsAttention, "the flag belongs to the session it reported")
        notifier.delivers = false
        clock += 5
        session(.discarded(.silent, duration: 1.0))
        XCTAssertTrue(feedback.needsAttention)
        feedback.observe(nil)
        XCTAssertFalse(feedback.needsAttention)
    }

    // MARK: Clipboard

    func testATranscriptIsCopiedOnceByDefault() {
        XCTAssertTrue(feedback.copiesAutomatically)

        session(.transcribed("Ditado sintético.", duration: 2.0))
        feedback.observe(.transcribed("Ditado sintético.", duration: 2.0)) // re-render: menu, settings
        feedback.menuOpened()
        feedback.observe(.transcribed("Ditado sintético.", duration: 2.0))

        XCTAssertEqual(clipboard.copies, ["Ditado sintético."])
        XCTAssertTrue(notifier.posts.isEmpty)
    }

    func testTheSameTextFromANewSessionIsCopiedAgain() {
        session(.transcribed("igual", duration: 2.0))
        session(.transcribed("igual", duration: 2.0))

        XCTAssertEqual(clipboard.copies, ["igual", "igual"])
    }

    func testADiscardIsNeverCopied() {
        session(.discarded(.transcriptionFailed, duration: 2.0))
        session(.discarded(.cancelled, duration: 2.0))

        XCTAssertTrue(clipboard.copies.isEmpty)
    }

    func testTurningAutomaticCopyOffFromTheMenuStopsCopyingAndPersistsOnlyTheSwitch() throws {
        let item = feedback.autoCopyItem
        XCTAssertEqual(item.title, "Copiar transcrição automaticamente")
        XCTAssertEqual(item.state, .on)

        let action = try XCTUnwrap(item.action)
        _ = (item.target as? NSObject)?.perform(action, with: item)
        session(.transcribed("não copiar", duration: 2.0))

        XCTAssertEqual(item.state, .off)
        XCTAssertFalse(feedback.copiesAutomatically)
        XCTAssertTrue(clipboard.copies.isEmpty)
        XCTAssertEqual(preferences.values.count, 1)
        XCTAssertEqual(preferences.values[OutcomeFeedback.autoCopyKey] as? Bool, false)
        XCTAssertEqual(makeFeedback().autoCopyItem.state, .off, "the next run reads the switch")

        _ = (item.target as? NSObject)?.perform(action, with: item)
        session(.transcribed("copiar", duration: 2.0))
        XCTAssertEqual(clipboard.copies, ["copiar"])
        XCTAssertEqual(item.state, .on)
    }
}

/// Records posts; answers at once with `delivers`, or later through `answer` when it is nil.
@MainActor
private final class FakeNotifier: UserNotifying {
    private(set) var posts: [(title: String, body: String)] = []
    var delivers: Bool? = true
    private var pending: [@Sendable @MainActor (Bool) -> Void] = []

    func post(title: String, body: String, delivered: @escaping @Sendable @MainActor (Bool) -> Void) {
        posts.append((title, body))
        if let delivers { delivered(delivers) } else { pending.append(delivered) }
    }

    func answer(_ delivered: Bool) {
        let answers = pending
        pending = []
        answers.forEach { $0(delivered) }
    }
}

@MainActor
private final class FakeClipboard: Clipboard {
    private(set) var copies: [String] = []

    func copy(_ text: String) { copies.append(text) }
}

private final class MemoryPreferences: FeedbackPreferences {
    private(set) var values: [String: Any] = [:]

    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Bool, forKey defaultName: String) { values[defaultName] = value }
}
