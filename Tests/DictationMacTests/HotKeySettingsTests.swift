import Carbon
import DictationCore
@testable import DictationMac
import XCTest

/// The menu's push-to-talk binding over the real controller and gesture core. The Carbon calls are
/// replaced by a recording backend: no shortcut is registered, no key event is posted and no key
/// state is read. The microphone status and its request, the saved choice, Secure Input and the
/// first-send question are injected.
@MainActor
final class HotKeySettingsTests: XCTestCase {
    private var permission: MacFakePermission!
    private var capture: MacFakeCapture!
    private var scheduler: MacFakeScheduler!
    private var transcriber: MacFakeTranscriber!
    private var backend: RecordingHotKeyBackend!
    private var preferences: MemoryHotKeyPreferences!
    private var controller: CaptureController!
    private var settings: HotKeySettings!
    private var microphone = MicrophoneAccess.authorized
    private var microphoneReads = 0
    private var microphoneRequests: [@Sendable @MainActor (Bool) -> Void] = []
    private var letterDown = false
    private var keyReads: [CGKeyCode] = []
    private var keyReadsWhileRegistered: [Bool] = []
    private var secureInput = false
    private var firstSendOpen = false
    private var renders = 0
    private var problems: [String] = []

    override func setUp() async throws {
        reset()
    }

    /// Fresh doubles and an empty saved choice, then a launch.
    private func reset() {
        permission = MacFakePermission()
        capture = MacFakeCapture()
        scheduler = MacFakeScheduler()
        transcriber = MacFakeTranscriber()
        preferences = MemoryHotKeyPreferences()
        controller = CaptureController(permission: permission, capture: capture, scheduler: scheduler, transcriber: transcriber)
        microphone = .authorized
        microphoneReads = 0
        microphoneRequests = []
        letterDown = false
        keyReads = []
        keyReadsWhileRegistered = []
        secureInput = false
        firstSendOpen = false
        renders = 0
        problems = []
        launch()
    }

    /// A new app run over the same saved choice: new settings and a new Carbon backend.
    private func launch() {
        backend = RecordingHotKeyBackend()
        settings = HotKeySettings(
            capture: controller, scheduler: scheduler, preferences: preferences, backend: backend,
            microphone: { [unowned self] in microphoneReads += 1; return microphone },
            requestMicrophone: { [unowned self] in microphoneRequests.append($0) },
            keyIsDown: { [unowned self] in
                keyReads.append($0)
                keyReadsWhileRegistered.append(backend.isRegistered)
                return letterDown
            },
            secureInput: { [unowned self] in secureInput },
            firstSendOpen: { [unowned self] in firstSendOpen }
        )
        controller.onChange = { [unowned self] in settings.captureChanged() }
        settings.onChange = { [unowned self] in renders += 1 }
        settings.onProblem = { [unowned self] in problems.append($0) }
    }

    private func press() { backend.deliver(UInt32(kEventHotKeyPressed)) }
    private func release() { backend.deliver(UInt32(kEventHotKeyReleased)) }

    /// Answers one microphone request, the oldest by default.
    private func answerMicrophone(_ granted: Bool, request index: Int = 0, line: UInt = #line) {
        guard microphoneRequests.indices.contains(index) else {
            return XCTFail("no microphone request #\(index)", line: line)
        }
        microphoneRequests[index](granted)
    }

    private var savedEnabled: Bool? { preferences.values["pushToTalk.enabled"] as? Bool }
    private var savedLetter: String? { preferences.values["pushToTalk.shortcut"] as? String }

    /// Enabled with the letter up, then held and recording.
    private func holdAndRecord() {
        settings.enable()
        press()
        permission.answer(true)
        capture.feed(seconds: 2.0)
        XCTAssertEqual(controller.origin, .pushToTalk)
        XCTAssertEqual(controller.phase, .recording)
    }

    // MARK: Opt-in

    func testOffAtFirstLaunchAndConstructionTouchesNoKeyMicrophoneOrSavedChoice() {
        XCTAssertEqual(settings.status, .off(nil))
        XCTAssertEqual(settings.shortcut, .d)
        XCTAssertEqual(backend.operations, [])
        XCTAssertEqual(microphoneReads, 0)
        XCTAssertTrue(microphoneRequests.isEmpty)
        XCTAssertTrue(keyReads.isEmpty)
        XCTAssertEqual(permission.requests, 0)
        XCTAssertTrue(preferences.values.isEmpty)
        XCTAssertEqual(settings.menuStatus, "Atalho de gravação: desativado")
    }

    func testEnablingOrChangingTheChordDuringManualCaptureDoesNothing() {
        controller.start()

        settings.enable()
        settings.select(.g)

        XCTAssertEqual(settings.status, .off(nil))
        XCTAssertEqual(settings.shortcut, .d)
        XCTAssertEqual(backend.operations, [])
        XCTAssertTrue(microphoneRequests.isEmpty)
        XCTAssertTrue(preferences.values.isEmpty)
        XCTAssertEqual(permission.requests, 1, "the existing manual permission request is unchanged")
    }

    func testShortcutsAreAFixedListOfCtrlShiftLetters() {
        XCTAssertEqual(PushToTalkShortcut.allCases.map(\.title), ["Ctrl+Shift+D", "Ctrl+Shift+G", "Ctrl+Shift+J", "Ctrl+Shift+K"])
        XCTAssertEqual(
            PushToTalkShortcut.allCases.map(\.chord.keyCode),
            [kVK_ANSI_D, kVK_ANSI_G, kVK_ANSI_J, kVK_ANSI_K].map(UInt32.init)
        )
        for shortcut in PushToTalkShortcut.allCases {
            XCTAssertEqual(shortcut.chord.modifiers, UInt32(controlKey | shiftKey), shortcut.title)
            XCTAssertTrue(shortcut.chord.isValid, shortcut.title)
        }
    }

    // MARK: Microphone asked by Ativar

    func testEnablingWithAnUndeterminedMicrophoneAsksForItAndActivatesOnceGranted() {
        microphone = .notDetermined

        settings.enable()

        XCTAssertEqual(microphoneRequests.count, 1, "the click on Ativar asks for the microphone")
        XCTAssertEqual(settings.status, .awaitingMicrophone)
        XCTAssertEqual(settings.menuStatus, "Aguardando permissão do microfone…")
        XCTAssertEqual(backend.operations, [], "nothing is registered before the answer")
        XCTAssertEqual(permission.requests, 0, "no capture starts")
        XCTAssertEqual(controller.phase, .idle)

        microphone = .authorized
        answerMicrophone(true)

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(backend.operations, ["install", "register"])
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D pronto: segure para gravar e solte para encerrar")
        XCTAssertEqual(problems, [])
        XCTAssertEqual(controller.phase, .idle, "activating never records")
        XCTAssertEqual(permission.requests, 0)
    }

    func testRefusingTheMicrophoneLeavesItOffAndReportsWhy() {
        microphone = .notDetermined
        settings.enable()

        microphone = .denied
        answerMicrophone(false)

        XCTAssertEqual(settings.status, .off(.microphoneDenied))
        XCTAssertEqual(backend.operations, [])
        XCTAssertTrue(settings.menuStatus.contains("Ajustes do Sistema"), settings.menuStatus)
        XCTAssertEqual(problems, [settings.menuStatus])
        XCTAssertNil(savedEnabled, "a refused activation is not remembered as on")
    }

    func testAnAlreadyDeniedMicrophoneIsNotAskedAgainAndEachClickIsReported() {
        microphone = .denied

        settings.enable()
        settings.enable()

        XCTAssertTrue(microphoneRequests.isEmpty)
        XCTAssertEqual(settings.status, .off(.microphoneDenied))
        XCTAssertEqual(backend.operations, [])
        XCTAssertEqual(problems, [settings.menuStatus, settings.menuStatus])
    }

    func testRepeatedClicksWhileWaitingAskOnceAndRegisterOnce() {
        microphone = .notDetermined
        settings.enable()
        settings.enable()
        settings.enable()
        XCTAssertEqual(microphoneRequests.count, 1)

        microphone = .authorized
        microphoneRequests.forEach { $0(true) }
        settings.enable()

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(backend.operations, ["install", "register"])
    }

    func testALateAnswerIsIgnoredAfterDisablingSuspendingChangingTheLetterOrStartingACapture() {
        let cases: [(String, HotKeySettings.Status, () -> Void)] = [
            ("disable", .off(.disabled), { self.settings.disable() }),
            ("suspend", .off(.suspended), { self.settings.suspend() }),
            ("select", .off(.reconfigured), { self.settings.select(.g) }),
            ("capture", .off(.interrupted), { self.controller.start() }),
        ]
        for (name, expected, invalidate) in cases {
            reset()
            microphone = .notDetermined
            settings.enable()

            invalidate()
            XCTAssertEqual(settings.status, expected, "\(name), before the answer")
            microphone = .authorized
            answerMicrophone(true)

            XCTAssertEqual(settings.status, expected, name)
            XCTAssertEqual(backend.operations, [], name)
            XCTAssertEqual(problems, [], name)
            XCTAssertNotEqual(savedEnabled, true, name)
        }
    }

    func testAnAnswerToAnEarlierClickCannotDecideALaterOne() {
        for earlier in [true, false] {
            reset()
            microphone = .notDetermined
            settings.enable()
            settings.disable()
            settings.enable()
            XCTAssertEqual(microphoneRequests.count, 2)

            answerMicrophone(earlier, request: 0)

            XCTAssertEqual(settings.status, .awaitingMicrophone, "the first click's request was withdrawn")
            XCTAssertEqual(backend.operations, [])
            XCTAssertEqual(problems, [])
            microphone = .authorized
            answerMicrophone(true, request: 1)
            XCTAssertEqual(settings.status, .active)
            XCTAssertEqual(backend.operations, ["install", "register"])
        }
    }

    // MARK: Armed at activation

    func testWithTheLetterUpTheFirstHoldRecords() {
        settings.enable()

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(backend.operations, ["install", "register"])
        XCTAssertEqual(backend.chord, PushToTalkShortcut.d.chord)
        XCTAssertTrue(microphoneRequests.isEmpty, "an authorized microphone is not asked again")
        XCTAssertEqual(keyReads, [CGKeyCode(kVK_ANSI_D)])
        XCTAssertEqual(keyReadsWhileRegistered, [true], "the letter is read once the chord is registered")
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D pronto: segure para gravar e solte para encerrar")
        XCTAssertEqual(permission.requests, 0, "activating never records")

        press()

        XCTAssertEqual(controller.origin, .pushToTalk)
        XCTAssertEqual(controller.phase, .awaitingPermission)
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D pressionado: solte para encerrar")
        release()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(problems, [])
    }

    func testWithTheLetterHeldAtActivationTheFirstPressOnlyArms() {
        letterDown = true

        settings.enable()

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D ativo: pressione e solte uma vez para armar (esse toque não grava)")
        press()
        XCTAssertEqual(controller.phase, .idle, "a press after activating with the letter down only arms")
        XCTAssertEqual(permission.requests, 0)
        release()
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D pronto: segure para gravar e solte para encerrar")

        press()

        XCTAssertEqual(controller.origin, .pushToTalk)
        XCTAssertEqual(controller.phase, .awaitingPermission)
    }

    func testTheLetterReadIsTheChosenOne() {
        settings.select(.k)

        settings.enable()

        XCTAssertEqual(keyReads, [CGKeyCode(kVK_ANSI_K)])
        XCTAssertEqual(backend.chord, PushToTalkShortcut.k.chord)
    }

    func testAdapterEventsAreRendered() {
        settings.enable()
        let before = renders

        press()
        release()

        XCTAssertEqual(renders, before + 2)
    }

    // MARK: Failure keeps manual capture and is reported

    func testConflictLeavesTheShortcutOffReportsItAndManualCaptureWorks() {
        backend.registerError = CarbonHotKey.Failure.native(OSStatus(eventHotKeyExistsErr))

        settings.enable()

        XCTAssertEqual(settings.status, .off(.conflict))
        XCTAssertEqual(backend.operations, ["install", "register", "remove"])
        XCTAssertFalse(backend.isRegistered)
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D já está em uso — use Iniciar e Parar")
        XCTAssertEqual(problems, ["Ctrl+Shift+D já está em uso — use Iniciar e Parar"])
        controller.start()
        XCTAssertEqual(controller.origin, .manual)
        XCTAssertEqual(controller.phase, .awaitingPermission)
    }

    func testOtherRegistrationFailureLeavesTheShortcutOffAndIsReported() {
        backend.registerError = CarbonHotKey.Failure.native(OSStatus(paramErr))

        settings.enable()

        XCTAssertEqual(settings.status, .off(.failed))
        XCTAssertEqual(settings.menuStatus, "Não foi possível registrar Ctrl+Shift+D — use Iniciar e Parar")
        XCTAssertEqual(problems, [settings.menuStatus])
    }

    // MARK: Teardown: cancel, unregister, stay off

    func testDisablingCancelsTheHeldSessionUnregistersAndIgnoresLateEvents() {
        holdAndRecord()

        settings.disable()

        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(capture.isRunning)
        XCTAssertEqual(controller.lastOutcome, .discarded(.cancelled, duration: 2.0))
        XCTAssertEqual(backend.operations, ["install", "register", "unregister", "remove"])
        XCTAssertEqual(settings.status, .off(.disabled))
        release()
        press()
        XCTAssertEqual(controller.phase, .idle, "an event queued before teardown is ignored")
        XCTAssertTrue(transcriber.received.isEmpty)
        XCTAssertEqual(problems, [])
    }

    func testSuspensionCancelsUnregistersAndDoesNotReenableByItself() {
        holdAndRecord()

        controller.suspend()
        settings.suspend()
        scheduler.advance(by: 60)
        press()

        XCTAssertEqual(controller.lastOutcome, .discarded(.suspended, duration: 2.0))
        XCTAssertEqual(backend.operations, ["install", "register", "unregister", "remove"])
        XCTAssertEqual(settings.status, .off(.suspended))
        XCTAssertEqual(settings.menuStatus, "Atalho desativado pela suspensão — ative de novo para usar")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(problems, [])
    }

    func testSuspensionWhileOffKeepsItsState() {
        settings.suspend()

        XCTAssertEqual(settings.status, .off(nil))
        XCTAssertEqual(backend.operations, [])
    }

    func testChoosingAnotherLetterCancelsUnregistersAndLeavesItOff() {
        holdAndRecord()

        settings.select(.g)

        XCTAssertEqual(controller.lastOutcome, .discarded(.cancelled, duration: 2.0))
        XCTAssertEqual(backend.operations, ["install", "register", "unregister", "remove"])
        XCTAssertEqual(settings.status, .off(.reconfigured))
        XCTAssertEqual(settings.shortcut, .g)
        XCTAssertEqual(settings.menuStatus, "Combinação trocada para Ctrl+Shift+G — ative o atalho de novo para usar")
        settings.enable()
        XCTAssertEqual(backend.chord, PushToTalkShortcut.g.chord)
    }

    func testEventsDeliveredDuringTeardownAreIgnored() {
        settings.enable()
        backend.duringUnregister = { [unowned self] in
            press()
            release()
            press()
        }

        settings.disable()

        XCTAssertEqual(permission.requests, 0)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: Remembered choice

    func testActivatingRemembersOnlyTheChoiceAndTheLetter() {
        settings.select(.g)
        XCTAssertEqual(savedLetter, "G", "the letter is remembered when chosen")

        settings.enable()

        XCTAssertEqual(preferences.values.keys.sorted(), ["pushToTalk.enabled", "pushToTalk.shortcut"])
        XCTAssertEqual(savedEnabled, true)
        XCTAssertEqual(savedLetter, "G")
    }

    func testTurningItOffByTheUserForgetsTheChoice() {
        settings.enable()
        settings.disable()
        XCTAssertEqual(savedEnabled, false)

        settings.enable()
        settings.select(.j)
        XCTAssertEqual(savedEnabled, false, "a new letter must be activated again")
        XCTAssertEqual(savedLetter, "J")

        microphone = .notDetermined
        settings.enable()
        settings.disable()
        XCTAssertEqual(savedEnabled, false)
    }

    func testSuspensionQuittingConflictAndFailureKeepTheChoice() {
        settings.enable()
        settings.suspend()
        XCTAssertEqual(savedEnabled, true, "suspension")

        settings.resume()
        settings.shutdown()
        XCTAssertEqual(savedEnabled, true, "quitting")
        XCTAssertFalse(backend.isRegistered)
        XCTAssertEqual(problems, [])

        for status in [OSStatus(eventHotKeyExistsErr), OSStatus(paramErr)] {
            backend.registerError = CarbonHotKey.Failure.native(status)
            settings.enable()
            XCTAssertEqual(savedEnabled, true, "registration error \(status)")
        }
    }

    // MARK: Launch

    func testLaunchBringsBackAShortcutLeftOnWhenTheMicrophoneIsAuthorized() {
        preferences.values = ["pushToTalk.enabled": true, "pushToTalk.shortcut": "J"]
        launch()
        XCTAssertEqual(settings.shortcut, .j)
        XCTAssertEqual(settings.status, .off(nil))
        XCTAssertEqual(backend.operations, [], "construction registers nothing")

        settings.restore()

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(backend.operations, ["install", "register"])
        XCTAssertEqual(backend.chord, PushToTalkShortcut.j.chord)
        XCTAssertTrue(microphoneRequests.isEmpty, "launch never asks for the microphone")
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+J pronto: segure para gravar e solte para encerrar")
        XCTAssertEqual(problems, [])
        press()
        XCTAssertEqual(controller.origin, .pushToTalk)
    }

    func testLaunchWithoutAnAuthorizedMicrophoneStaysOffWithoutAskingAndSaysSo() {
        for (access, reason) in [
            (MicrophoneAccess.notDetermined, HotKeySettings.OffReason.microphoneNotDetermined),
            (.denied, .microphoneDenied),
        ] {
            reset()
            preferences.values = ["pushToTalk.enabled": true, "pushToTalk.shortcut": "D"]
            launch()
            microphone = access

            settings.restore()

            XCTAssertEqual(settings.status, .off(reason))
            XCTAssertEqual(backend.operations, [])
            XCTAssertTrue(microphoneRequests.isEmpty, "launch never asks for the microphone")
            XCTAssertTrue(settings.menuStatus.contains("ative de novo"), settings.menuStatus)
            XCTAssertFalse(settings.menuStatus.contains("Iniciar"), settings.menuStatus)
            XCTAssertEqual(problems, [settings.menuStatus])
            XCTAssertEqual(savedEnabled, true, "the choice is kept")
        }
        // Ativar then asks, as on any click.
        microphone = .notDetermined
        settings.enable()
        XCTAssertEqual(microphoneRequests.count, 1)
    }

    func testLaunchWithTheShortcutOffDoesNothing() {
        for saved in [nil, false] as [Bool?] {
            reset()
            if let saved { preferences.values["pushToTalk.enabled"] = saved }
            launch()

            settings.restore()

            XCTAssertEqual(settings.status, .off(nil))
            XCTAssertEqual(backend.operations, [])
            XCTAssertEqual(microphoneReads, 0)
            XCTAssertTrue(keyReads.isEmpty)
            XCTAssertEqual(problems, [])
        }
    }

    func testLaunchConflictKeepsTheChoiceAndIsReported() {
        preferences.values = ["pushToTalk.enabled": true]
        launch()
        backend.registerError = CarbonHotKey.Failure.native(OSStatus(eventHotKeyExistsErr))

        settings.restore()

        XCTAssertEqual(settings.status, .off(.conflict))
        XCTAssertEqual(problems, ["Ctrl+Shift+D já está em uso — use Iniciar e Parar"])
        XCTAssertEqual(savedEnabled, true)
    }

    func testAnUnknownSavedLetterFallsBackToD() {
        preferences.values = ["pushToTalk.shortcut": "Z"]
        launch()

        XCTAssertEqual(settings.shortcut, .d)
    }

    // MARK: Wake

    func testWakeBringsBackASuspendedShortcutArmed() {
        settings.enable()
        settings.suspend()

        settings.resume()

        XCTAssertEqual(settings.status, .active)
        XCTAssertEqual(backend.operations, ["install", "register", "unregister", "remove", "install", "register"])
        XCTAssertTrue(microphoneRequests.isEmpty)
        settings.resume()
        XCTAssertEqual(backend.operations.count, 6, "a second wake notification changes nothing")
        press()
        XCTAssertEqual(controller.origin, .pushToTalk)
        XCTAssertEqual(problems, [])
    }

    func testWakeLeavesItOffWhenTheUserTurnedItOffOrNeverTurnedItOn() {
        settings.resume()
        XCTAssertEqual(settings.status, .off(nil))

        settings.enable()
        settings.disable()
        settings.suspend()
        settings.resume()

        XCTAssertEqual(settings.status, .off(.disabled))
        XCTAssertEqual(backend.operations, ["install", "register", "unregister", "remove"])
        XCTAssertEqual(problems, [])
    }

    func testWakeWithTheMicrophoneRevokedStaysOffWithoutAskingAndSaysSo() {
        settings.enable()
        settings.suspend()
        microphone = .denied

        settings.resume()

        XCTAssertEqual(settings.status, .off(.microphoneDenied))
        XCTAssertTrue(microphoneRequests.isEmpty)
        XCTAssertEqual(problems, [settings.menuStatus])
        XCTAssertEqual(savedEnabled, true)
    }

    // MARK: Blocks: settings dialogs, first-send question, Secure Input

    func testPressDuringASettingsDialogStartsNothingAndTheReleaseStillArms() {
        settings.enable()

        settings.duringSettingsDialog {
            XCTAssertTrue(settings.isBlocked)
            press()
            release()
        }
        XCTAssertEqual(permission.requests, 0)
        XCTAssertFalse(settings.isBlocked)
        press()

        XCTAssertEqual(controller.origin, .pushToTalk)
    }

    func testPressWhileTheFirstSendQuestionIsOpenOrUnderSecureInputStartsNothing() {
        for block in 0..<2 {
            setUpBlock(block, on: true)
            settings.enable()
            press()
            release()

            press()

            XCTAssertTrue(settings.isBlocked)
            XCTAssertEqual(permission.requests, 0)
            settings.disable()
            setUpBlock(block, on: false)
        }
    }

    private func setUpBlock(_ block: Int, on: Bool) {
        if block == 0 { firstSendOpen = on } else { secureInput = on }
    }

    func testSecureInputAtReleaseDiscardsTheHeldClipUnsent() {
        holdAndRecord()
        secureInput = true

        release()

        XCTAssertEqual(controller.lastOutcome, .discarded(.cancelled, duration: 2.0))
        XCTAssertTrue(transcriber.received.isEmpty)
        XCTAssertEqual(settings.menuStatus, "Ctrl+Shift+D bloqueado: entrada segura ativa (campo de senha)")
    }

    func testValidReleaseHandsTheClipToTheTranscriberOnce() {
        holdAndRecord()

        release()
        release()

        XCTAssertEqual(transcriber.received.count, 1)
        XCTAssertEqual(controller.phase, .processing)
    }
}

// MARK: Fakes (the core test target's fakes are not visible here)

@MainActor
final class RecordingHotKeyBackend: CarbonHotKeyBackend {
    var operations: [String] = []
    var registerError: Error?
    var chord: CarbonHotKey.Chord?
    var duringUnregister: (() -> Void)?
    private(set) var isRegistered = false
    private var handler: (@MainActor (CarbonHotKeyEvent) -> Bool)?
    /// Kept after removal, like an event Carbon had already queued.
    private var lastHandler: (@MainActor (CarbonHotKeyEvent) -> Bool)?
    private var signature: UInt32 = 0
    private var id: UInt32 = 0

    func install(_ handler: @escaping @MainActor (CarbonHotKeyEvent) -> Bool) throws {
        operations.append("install")
        self.handler = handler
        lastHandler = handler
    }

    func register(_ chord: CarbonHotKey.Chord, signature: UInt32, id: UInt32) throws {
        operations.append("register")
        if let registerError { throw registerError }
        self.chord = chord
        self.signature = signature
        self.id = id
        isRegistered = true
    }

    func unregister() {
        guard isRegistered else { return }
        operations.append("unregister")
        isRegistered = false
        duringUnregister?()
    }

    func removeHandler() {
        guard handler != nil else { return }
        operations.append("remove")
        handler = nil
    }

    @discardableResult
    func deliver(_ kind: UInt32) -> Bool {
        lastHandler?(CarbonHotKeyEvent(eventClass: UInt32(kEventClassKeyboard), kind: kind, signature: signature, id: id)) ?? false
    }
}

@MainActor
final class MacFakePermission: MicrophonePermission {
    private(set) var requests = 0
    private var pending: [@Sendable @MainActor (Bool) -> Void] = []

    func requestAccess(_ completion: @escaping @Sendable @MainActor (Bool) -> Void) {
        requests += 1
        pending.append(completion)
    }

    func answer(_ granted: Bool) {
        let answers = pending
        pending = []
        answers.forEach { $0(granted) }
    }
}

@MainActor
final class MacFakeCapture: AudioCapture {
    private(set) var isRunning = false
    private var sink: (@Sendable @MainActor (AudioChunk) -> Void)?

    func start(
        onChunk: @escaping @Sendable @MainActor (AudioChunk) -> Void,
        onFailure: @escaping @Sendable @MainActor (CaptureFailure) -> Void
    ) throws {
        isRunning = true
        sink = onChunk
    }

    func stop() { isRunning = false }

    /// Synthetic 440 Hz tone at 48 kHz; never real speech.
    func feed(seconds: Double) {
        let rate = 48_000.0
        let samples = (0..<Int(seconds * rate)).map { Float(0.1 * sin(2 * Double.pi * 440 * Double($0) / rate)) }
        sink?(AudioChunk(samples: samples, sampleRate: rate))
    }
}

@MainActor
final class MacFakeScheduler: Scheduler {
    private var now: TimeInterval = 0
    private var timers: [(due: TimeInterval, action: @Sendable @MainActor () -> Void)] = []

    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable @MainActor () -> Void) {
        timers.append((now + delay, action))
    }

    func advance(by seconds: TimeInterval) {
        now += seconds
        let due = timers.filter { $0.due <= now }.sorted { $0.due < $1.due }
        timers.removeAll { $0.due <= now }
        due.forEach { $0.action() }
    }
}

@MainActor
final class MacFakeTranscriber: Transcriber {
    private(set) var received: [CapturedAudio] = []

    func transcribe(
        _ audio: CapturedAudio,
        completion: @escaping @Sendable @MainActor (Result<String, Error>) -> Void
    ) -> TranscriptionCancellation {
        received.append(audio)
        return .finished
    }
}

/// The saved choice in memory; the app uses `UserDefaults.standard`.
final class MemoryHotKeyPreferences: HotKeyPreferenceStorage {
    var values: [String: Any] = [:]

    func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
    func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}
