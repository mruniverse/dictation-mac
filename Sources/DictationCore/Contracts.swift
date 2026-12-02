import Foundation

/// Mono PCM block delivered by the capture device.
public struct AudioChunk: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

/// Audio of one finished session, held only in memory.
public struct CapturedAudio: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var duration: TimeInterval { Double(samples.count) / sampleRate }
}

public enum CaptureFailure: Error, Equatable, Sendable {
    case noInputDevice
    case deviceChanged
    case engineFailure
}

@MainActor
public protocol MicrophonePermission {
    /// Answers with the current decision; only an undetermined status may show the system prompt.
    func requestAccess(_ completion: @escaping @Sendable @MainActor (Bool) -> Void)
}

@MainActor
public protocol AudioCapture: AnyObject {
    /// Starts the device. Callbacks may arrive after `stop()`; the caller filters them.
    func start(
        onChunk: @escaping @Sendable @MainActor (AudioChunk) -> Void,
        onFailure: @escaping @Sendable @MainActor (CaptureFailure) -> Void
    ) throws
    /// Releases the device. Must be idempotent.
    func stop()
}

@MainActor
public protocol Scheduler {
    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable @MainActor () -> Void)
}

@MainActor
public protocol Transcriber {
    /// Starts one request and returns its cancellation handle. The caller cancels on cancel,
    /// suspension or deadline, and still ignores any completion that arrives afterwards.
    func transcribe(
        _ audio: CapturedAudio,
        completion: @escaping @Sendable @MainActor (Result<String, Error>) -> Void
    ) -> TranscriptionCancellation
}

/// Stops an in-flight transcription. Must be idempotent; after it runs, the completion may never arrive.
public struct TranscriptionCancellation: Sendable {
    /// For requests that already reported: nothing left to stop.
    public static let finished = TranscriptionCancellation {}

    private let action: @Sendable @MainActor () -> Void

    public init(_ action: @escaping @Sendable @MainActor () -> Void) {
        self.action = action
    }

    @MainActor public func cancel() { action() }
}

/// Provider failures without payload: never carries response bodies, provider messages or credentials.
public enum TranscriptionError: Error, Equatable, Sendable {
    /// The user has not authorized sending audio to this destination; nothing was sent.
    case consentRequired
    /// The user declined the first-send confirmation; nothing was sent.
    case declined
    /// No credential configured; nothing was sent.
    case missingCredential
    /// No key in memory for this run and no read to wait for: this run's automatic read was already
    /// spent, or a save or removal came first. Nothing was sent.
    case credentialNotLoaded
    /// The keychain refused the lookup or the read (locked, access denied, damaged item): whether
    /// a key exists is unknown, so this is never reported as a missing key. Nothing was sent.
    case credentialUnavailable
    /// Invalid format or above the provider's upload limit; nothing was sent.
    case unsupportedAudio
    /// Credential refused or without permission (HTTP 401/403).
    case unauthorized
    /// Rate limit or quota reached (HTTP 429).
    case rateLimited
    /// Other request refusal (HTTP 4xx).
    case rejected
    /// Provider failure (HTTP 5xx).
    case server
    /// Transport failure: offline, DNS, TLS or network timeout.
    case network
    /// Redirect, unexpected status or malformed body.
    case invalidResponse
    case cancelled
}

public struct CaptureLimits: Sendable {
    public var minDuration: TimeInterval = 0.5
    public var maxDuration: TimeInterval = 30
    /// Loudest block below this RMS (about -50 dBFS) counts as silence; provisional until calibrated.
    public var silenceRMS: Float = 0.003
    public var processingTimeout: TimeInterval = 30

    public init() {}
}

public enum DiscardReason: Equatable, Sendable {
    case cancelled
    case suspended
    case permissionDenied
    case capture(CaptureFailure)
    case tooShort
    case silent
    case transcriptionUnavailable
    case transcriptionKeyNotLoaded
    case transcriptionKeychainUnavailable
    case transcriptionNotAuthorized
    case transcriptionDeclined
    case transcriptionTimedOut
    case transcriptionUnauthorized
    case transcriptionRateLimited
    case transcriptionEmpty
    case transcriptionFailed
}

public enum Outcome: Equatable, Sendable {
    case discarded(DiscardReason, duration: TimeInterval)
    case transcribed(String, duration: TimeInterval)

    public var message: String {
        let text: String
        let duration: TimeInterval
        switch self {
        case let .transcribed(transcript, measured):
            text = transcript
            duration = measured
        case let .discarded(reason, measured):
            text = reason.message
            duration = measured
        }
        guard duration > 0 else { return text }
        return text + " (" + String(format: "%.1f", duration).replacingOccurrences(of: ".", with: ",") + " s)"
    }
}

extension DiscardReason {
    init(transcriptionFailure error: Error) {
        self = switch error as? TranscriptionError {
        case .consentRequired: .transcriptionNotAuthorized
        case .declined: .transcriptionDeclined
        case .missingCredential: .transcriptionUnavailable
        case .credentialNotLoaded: .transcriptionKeyNotLoaded
        case .credentialUnavailable: .transcriptionKeychainUnavailable
        case .unauthorized: .transcriptionUnauthorized
        case .rateLimited: .transcriptionRateLimited
        default: .transcriptionFailed
        }
    }

    var message: String {
        switch self {
        case .cancelled: "Cancelado — áudio descartado"
        case .suspended: "Sistema suspenso — áudio descartado"
        case .permissionDenied: "Microfone não autorizado — libere em Ajustes do Sistema › Privacidade e Segurança › Microfone"
        case .capture(.noInputDevice): "Nenhum microfone disponível"
        case .capture(.deviceChanged): "Dispositivo de áudio mudou — áudio descartado"
        case .capture(.engineFailure): "Falha na captura — áudio descartado"
        case .tooShort: "Gravação curta demais — áudio descartado"
        case .silent: "Silêncio — áudio descartado"
        case .transcriptionUnavailable: "Transcrição não configurada — áudio descartado"
        case .transcriptionKeyNotLoaded: "Chave de API não carregada nesta execução — áudio descartado"
        case .transcriptionKeychainUnavailable: "Keychain não liberou a chave de API — áudio descartado"
        case .transcriptionNotAuthorized: "Envio à OpenAI não autorizado — áudio descartado"
        case .transcriptionDeclined: "Envio recusado — áudio descartado"
        case .transcriptionTimedOut: "Transcrição excedeu o prazo — áudio descartado"
        case .transcriptionUnauthorized: "Chave de API recusada ou sem permissão — áudio descartado"
        case .transcriptionRateLimited: "Limite ou cota do provedor atingido — áudio descartado"
        case .transcriptionEmpty: "Nenhuma fala reconhecida — áudio descartado"
        case .transcriptionFailed: "Falha na transcrição — áudio descartado"
        }
    }
}
