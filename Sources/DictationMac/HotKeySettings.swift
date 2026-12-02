import AVFoundation
import Carbon
import CoreGraphics
import DictationCore

/// The fixed, short list of Ctrl+Shift+letter combinations the menu offers.
enum PushToTalkShortcut: String, CaseIterable, Sendable {
    case d = "D", g = "G", j = "J", k = "K"

    var title: String { "Ctrl+Shift+" + rawValue }

    var chord: CarbonHotKey.Chord {
        let key = switch self {
        case .d: kVK_ANSI_D
        case .g: kVK_ANSI_G
        case .j: kVK_ANSI_J
        case .k: kVK_ANSI_K
        }
        return CarbonHotKey.Chord(keyCode: UInt32(key), modifiers: UInt32(controlKey | shiftKey))
    }
}

/// Microphone authorization as read when the shortcut is turned on.
enum MicrophoneAccess: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied

    /// Reads the status only; asking is a separate, explicit step.
    static func current() -> MicrophoneAccess {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        default: .denied
        }
    }
}

/// Non-secret storage for the user's choice: `UserDefaults` in the app, memory in tests.
protocol HotKeyPreferenceStorage: AnyObject {
    func bool(forKey defaultName: String) -> Bool
    func string(forKey defaultName: String) -> String?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: HotKeyPreferenceStorage {}

/// The menu's push-to-talk: one exclusive Ctrl+Shift+letter bound to the capture controller.
///
/// Turned on by the user's Ativar, which asks for the microphone if it was never asked. The choice
/// and the letter are remembered, so the next launch or a wake turns it back on by itself, but
/// only with the microphone already authorized and without asking. When the letter is up as it is
/// registered, the first hold records; otherwise a release must come first. Presses are ignored
/// while a settings dialog or the first-send question is open and under Secure Input; a release
/// then discards the held clip. Turning it off, suspension, quitting or choosing another letter
/// cancel the held session and unregister the key, and a microphone answer arriving afterwards is
/// ignored. Only the user's Desativar, or another letter while on, forgets the choice.
@MainActor
final class HotKeySettings {
    enum OffReason: Equatable, Sendable {
        case disabled, suspended, reconfigured, interrupted, microphoneNotDetermined, microphoneDenied, conflict, failed
    }

    enum Status: Equatable, Sendable {
        /// `nil` until the user, a launch or a wake tries to turn it on in this run.
        case off(OffReason?)
        /// Ativar asked for the microphone; the system prompt has not been answered yet.
        case awaitingMicrophone
        case active
    }

    static let enabledKey = "pushToTalk.enabled"
    static let shortcutKey = "pushToTalk.shortcut"

    private(set) var shortcut: PushToTalkShortcut
    private(set) var status = Status.off(nil)
    /// Called after every change here, including each delivered key event.
    var onChange: (() -> Void)?
    /// Called with the reason when turning it on, by the user or by itself, ends off because of the
    /// microphone, a conflict or a registration failure.
    var onProblem: ((String) -> Void)?
    let maximumHold: TimeInterval

    private let capture: CaptureController
    private let hotKey: CarbonHotKey
    private var gesture: PushToTalk!
    private let preferences: HotKeyPreferenceStorage
    private let microphone: @MainActor () -> MicrophoneAccess
    private let requestMicrophone: @MainActor (@escaping @Sendable @MainActor (Bool) -> Void) -> Void
    private let keyIsDown: @MainActor (CGKeyCode) -> Bool
    private let secureInput: @MainActor () -> Bool
    private let firstSendOpen: @MainActor () -> Bool
    private var openDialogs = 0
    /// Identifies the pending microphone request; anything that turns the shortcut off moves it on.
    private var microphoneRequest = 0

    /// `now` must be the controller's monotonic clock. Construction reads only the saved letter.
    init(
        capture: CaptureController,
        scheduler: Scheduler,
        preferences: HotKeyPreferenceStorage,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        backend: CarbonHotKeyBackend = NativeCarbonHotKeyBackend(),
        microphone: @escaping @MainActor () -> MicrophoneAccess = MicrophoneAccess.current,
        requestMicrophone: @escaping @MainActor (@escaping @Sendable @MainActor (Bool) -> Void) -> Void = {
            SystemMicrophonePermission().requestAccess($0)
        },
        keyIsDown: @escaping @MainActor (CGKeyCode) -> Bool = {
            CGEventSource.keyState(.combinedSessionState, key: $0)
        },
        secureInput: @escaping @MainActor () -> Bool = { IsSecureEventInputEnabled() },
        firstSendOpen: @escaping @MainActor () -> Bool = { FirstSendPrompt.isOpen },
        maximumHold: TimeInterval = 25
    ) {
        self.capture = capture
        hotKey = CarbonHotKey(backend: backend)
        self.preferences = preferences
        shortcut = preferences.string(forKey: Self.shortcutKey).flatMap(PushToTalkShortcut.init(rawValue:)) ?? .d
        self.microphone = microphone
        self.requestMicrophone = requestMicrophone
        self.keyIsDown = keyIsDown
        self.secureInput = secureInput
        self.firstSendOpen = firstSendOpen
        self.maximumHold = maximumHold
        gesture = PushToTalk(
            capture: capture, scheduler: scheduler, maximumHold: maximumHold, now: now,
            blocked: { [weak self] in self?.isBlocked ?? true }
        )
    }

    /// Read at each press and release; the release is still latched.
    var isBlocked: Bool { openDialogs > 0 || firstSendOpen() || secureInput() }

    /// On, or waiting for the microphone answer to turn on.
    private var isOn: Bool { status == .active || status == .awaitingMicrophone }

    /// The user's Ativar. Asks for the microphone only while undetermined; further clicks while the
    /// answer is pending do nothing.
    func enable() {
        guard !isOn, capture.phase == .idle else { return }
        turnOn(asking: true)
    }

    /// The user's Desativar: off, and the choice is forgotten.
    func disable() {
        preferences.set(false, forKey: Self.enabledKey)
        turnOff(.disabled)
    }

    /// At launch: turns on a shortcut the user left on, only if the microphone is authorized.
    func restore() {
        guard preferences.bool(forKey: Self.enabledKey), !isOn, capture.phase == .idle else { return }
        turnOn(asking: false)
    }

    /// Sleep or session switch: off, keeping the choice for `resume()`.
    func suspend() { turnOff(.suspended) }

    /// Wake or session back: undoes `suspend()` while the choice is still on.
    func resume() {
        guard status == .off(.suspended), preferences.bool(forKey: Self.enabledKey), capture.phase == .idle else { return }
        turnOn(asking: false)
    }

    /// Quitting: off, keeping the choice for the next launch.
    func shutdown() { turnOff(.disabled) }

    /// Another letter takes effect only when the user enables the shortcut again.
    func select(_ shortcut: PushToTalkShortcut) {
        guard capture.phase == .idle || capture.origin == .pushToTalk,
              shortcut != self.shortcut else { return }
        if isOn { preferences.set(false, forKey: Self.enabledKey) }
        turnOff(.reconfigured)
        self.shortcut = shortcut
        preferences.set(shortcut.rawValue, forKey: Self.shortcutKey)
        onChange?()
    }

    /// Forward every capture transition, before rendering. A capture started while the microphone
    /// answer is pending withdraws the activation.
    func captureChanged() {
        gesture.captureChanged()
        if status == .awaitingMicrophone, capture.phase != .idle {
            microphoneRequest += 1
            settle(.off(.interrupted))
        }
    }

    /// Modal settings dialogs (key, consent, enabling): presses start nothing meanwhile.
    func duringSettingsDialog<T>(_ body: () -> T) -> T {
        openDialogs += 1
        defer { openDialogs -= 1 }
        return body()
    }

    var menuStatus: String {
        let name = shortcut.title
        switch status {
        case .off(nil), .off(.disabled): return "Atalho de gravação: desativado"
        case .off(.suspended): return "Atalho desativado pela suspensão — ative de novo para usar"
        case .off(.reconfigured): return "Combinação trocada para \(name) — ative o atalho de novo para usar"
        case .off(.interrupted): return "Ativação do atalho interrompida pela gravação — ative de novo para usar"
        case .off(.microphoneNotDetermined):
            return "Atalho desligado: o microfone ainda não foi permitido — ative de novo para permitir"
        case .off(.microphoneDenied):
            return "Atalho não ativado: libere o microfone em Ajustes do Sistema › Privacidade e Segurança › Microfone e ative de novo"
        case .off(.conflict): return "\(name) já está em uso — use Iniciar e Parar"
        case .off(.failed): return "Não foi possível registrar \(name) — use Iniciar e Parar"
        case .awaitingMicrophone: return "Aguardando permissão do microfone…"
        case .active:
            if secureInput() { return "\(name) bloqueado: entrada segura ativa (campo de senha)" }
            if gesture.isPressed { return "\(name) pressionado: solte para encerrar" }
            if gesture.isArmed { return "\(name) pronto: segure para gravar e solte para encerrar" }
            return "\(name) ativo: pressione e solte uma vez para armar (esse toque não grava)"
        }
    }

    /// `asking` only for the user's click: a launch or a wake never shows the system prompt.
    private func turnOn(asking: Bool) {
        switch microphone() {
        case .authorized: register()
        case .denied: fail(.microphoneDenied)
        case .notDetermined:
            guard asking else { return fail(.microphoneNotDetermined) }
            microphoneRequest += 1
            let request = microphoneRequest
            settle(.awaitingMicrophone)
            requestMicrophone { [weak self] granted in
                guard let self, self.microphoneRequest == request, self.status == .awaitingMicrophone else { return }
                guard self.capture.phase == .idle else { return self.settle(.off(.interrupted)) }
                if granted { self.register() } else { self.fail(.microphoneDenied) }
            }
        }
    }

    /// Registers the chord, then reads its letter: up means the first hold records.
    private func register() {
        do {
            let generation = try hotKey.activate(chord: shortcut.chord) { [weak self] event, generation in
                self?.deliver(event, generation: generation)
            }
            gesture.activate(registration: generation, keyIsDown: keyIsDown(CGKeyCode(shortcut.chord.keyCode)))
            preferences.set(true, forKey: Self.enabledKey)
            preferences.set(shortcut.rawValue, forKey: Self.shortcutKey)
            settle(.active)
        } catch {
            gesture.deactivate()
            fail(Self.isConflict(error) ? .conflict : .failed)
        }
    }

    /// Cancels the held session, then unregisters; each layer invalidates its generation first.
    private func turnOff(_ reason: OffReason) {
        microphoneRequest += 1
        if isOn { status = .off(reason) }
        gesture.deactivate()
        hotKey.deactivate()
        onChange?()
    }

    private func fail(_ reason: OffReason) {
        settle(.off(reason))
        onProblem?(menuStatus)
    }

    private func deliver(_ event: PushToTalkEvent, generation: UUID) {
        gesture.receive(event, registration: generation)
        onChange?()
    }

    private func settle(_ next: Status) {
        status = next
        onChange?()
    }

    private static func isConflict(_ error: Error) -> Bool {
        if case let CarbonHotKey.Failure.native(status) = error { return status == OSStatus(eventHotKeyExistsErr) }
        return false
    }
}
