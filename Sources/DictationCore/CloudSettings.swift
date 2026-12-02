import Foundation

/// The menu's cloud settings, and the only code that touches the Keychain: on the user's explicit
/// load, save or removal, and once per run when the first clip with consent finds no key in memory
/// (`awaitKey`). Launching, opening the menu and recording never touch it; once a key is in
/// memory, clips use it without reading again. Consent and key stay separate: saving or loading a
/// key never grants consent, revoking never deletes or forgets a key already in memory.
/// Withdrawing either takes effect at once: a clip waiting for the key, its first-send question or
/// its request is stopped and discarded, unsent. Keychain calls run on the keychain queue, never on
/// the main thread.
@MainActor
public final class CloudSettings {
    /// What the last read, save or removal left in memory; reading it touches nothing.
    public var keyStatus: APIKeyStatus { session.status }
    /// A read, save or removal is waiting on the Keychain, which may be showing its own dialog.
    public var isWaitingForKeychain: Bool { pending > 0 }
    /// Called after the key status, the wait or the consent changed here.
    public var onChange: (() -> Void)?
    public let consent: CloudConsent

    private let keys: any APIKeyStore
    private let queue: KeychainQueue
    private let gate: ConsentGatedTranscriber
    private let session: SessionAPIKey
    private var pending = 0
    /// Counts removals: a load or save asked before the latest one never fills memory or reports an error.
    private var removals = 0
    /// Counts revocations: the automatic read asked before the latest one never fills memory.
    private var revocations = 0
    /// Reads of the saved key not yet answered, explicit or automatic.
    private var readsInFlight = 0
    /// Clips waiting for a read in flight.
    private var keyWaiters: [@MainActor () -> Void] = []
    /// This run's one automatic read already ran, or a save or removal decided this run's key.
    private var automaticReadSpent = false

    init(
        consent: CloudConsent,
        keys: any APIKeyStore,
        queue: KeychainQueue,
        gate: ConsentGatedTranscriber,
        session: SessionAPIKey
    ) {
        self.consent = consent
        self.keys = keys
        self.queue = queue
        self.gate = gate
        self.session = session
    }

    /// Explicit user action only.
    public func grantConsent() {
        consent.grant()
        onChange?()
    }

    /// Withdraws consent and the first-send confirmation; the clip on its way is discarded. Keeps the key.
    public func revokeConsent() {
        revocations += 1
        consent.revoke()
        gate.refuseAll(.consentRequired)
        onChange?()
    }

    /// Explicit user action: reads this app's item once, on the keychain queue — the system may
    /// ask to allow it — and keeps the key in memory for this run. No saved key reads as `.missing`;
    /// a refusal as `.unavailable`, unless a key is already in memory, which then stays.
    /// `completion` gets the keychain failure, if any; nil if a removal overtook the load.
    /// Also the explicit retry after this run's automatic read found nothing or was refused.
    public func loadKey(completion: @escaping @Sendable @MainActor (KeychainError?) -> Void) {
        read(automatic: false, completion: completion)
    }

    /// For the gate: a clip with consent and no key in memory waits for a read of the saved key,
    /// then `resume` runs. It joins the read in flight, if any; otherwise it starts this run's only
    /// automatic read — unless that already ran, or a save or removal decided this run's key. A
    /// missing or refused key is not read again automatically: later clips fail at once until an
    /// explicit load. False when there is nothing to wait for.
    func awaitKey(_ resume: @escaping @MainActor () -> Void) -> Bool {
        guard session.status == .notLoaded else { return false }
        if readsInFlight == 0 {
            guard !automaticReadSpent else { return false }
            automaticReadSpent = true
            keyWaiters.append(resume)
            read(automatic: true) { _ in } // a failure reaches the user through the clip's outcome
            return true
        }
        keyWaiters.append(resume)
        return true
    }

    private func read(automatic: Bool, completion: @escaping @Sendable @MainActor (KeychainError?) -> Void) {
        let revoked = revocations
        readsInFlight += 1
        let answered: @Sendable @MainActor (KeychainError?) -> Void = { [weak self] failure in
            self?.readAnswered()
            completion(failure)
        }
        perform({ try $0.read() }, completion: answered, unlessRemoved: true) { [weak self, session] result in
            // The clip that asked for this read was refused when consent was withdrawn; keep nothing.
            if automatic, revoked != self?.revocations { return nil }
            switch result {
            case let .success(key?):
                session.hold(key)
            case .success(nil):
                session.forget(.missing)
            case let .failure(failure):
                if session.key == nil { session.forget(.unavailable(failure)) }
                return failure
            }
            return nil
        }
    }

    /// Saves the key, then keeps it in memory for this run without reading it back. A failed save
    /// changes nothing. `completion` gets the keychain failure, if any; nil if a removal
    /// overtook the save, whose key then stays out of memory (the queued delete follows it).
    public func saveKey(_ key: OpenAIAPIKey, completion: @escaping @Sendable @MainActor (KeychainError?) -> Void) {
        automaticReadSpent = true
        perform({ try $0.save(key) }, completion: completion, unlessRemoved: true) { [session] result in
            guard case let .failure(failure) = result else {
                session.hold(key)
                return nil
            }
            return failure
        }
    }

    /// Forgets this run's key, revokes consent and stops the clip on its way, at once — even if the
    /// Keychain then refuses to delete the item. `completion` gets the keychain failure, if any.
    public func removeKey(completion: @escaping @Sendable @MainActor (KeychainError?) -> Void) {
        removals += 1
        automaticReadSpent = true
        session.forget(.notLoaded)
        consent.revoke()
        perform(
            { try $0.delete() }, completion: completion, unlessRemoved: false,
            afterEnqueue: { gate.refuseAll(.missingCredential) }
        ) { [session] result in
            guard case let .failure(failure) = result else {
                if session.key == nil { session.forget(.missing) }
                return nil
            }
            return failure
        }
    }

    /// Lets the clips waiting for a read go on, now that one answered; one still waiting for the
    /// key (a removal overtook this read) waits for the next read in flight, if any, or fails.
    private func readAnswered() {
        readsInFlight -= 1
        let waiting = keyWaiters
        keyWaiters = []
        for resume in waiting { resume() }
    }

    /// Runs `operation` on the keychain queue; `apply` updates memory from its result on the main
    /// actor and returns the failure to report. With `unlessRemoved`, a result that arrives after a
    /// later removal is dropped: it changes nothing and reports no failure.
    private func perform<T: Sendable>(
        _ operation: @escaping @Sendable (any APIKeyStore) throws -> T,
        completion: @escaping @Sendable @MainActor (KeychainError?) -> Void,
        unlessRemoved: Bool,
        afterEnqueue: @MainActor () -> Void = {},
        apply: @escaping @MainActor (Result<T, KeychainError>) -> KeychainError?
    ) {
        let asked = removals
        pending += 1
        let receive: @MainActor (Result<T, KeychainError>) -> Void = { [weak self] result in
            guard let self else { return }
            self.pending -= 1
            let overtaken = unlessRemoved && asked != self.removals
            let failure = overtaken ? nil : apply(result)
            self.onChange?()
            completion(failure)
        }
        // Enqueue before notifying anyone who could synchronously request another operation.
        // Some queues deliver inline; publish their result only after the removal cancels old sends.
        let delivery = EnqueuedResult<T>()
        queue.run({ [keys] in Result { try operation(keys) }.mapError(KeychainError.init) }) { result in
            if delivery.isReady { receive(result) } else { delivery.result = result }
        }
        afterEnqueue()
        delivery.isReady = true
        if let result = delivery.result { receive(result) } else { onChange?() }
    }
}

@MainActor
private final class EnqueuedResult<Value: Sendable> {
    var isReady = false
    var result: Result<Value, KeychainError>?
}

/// The API key for this run, in memory only: never written anywhere else and never described (the
/// key's own descriptions are redacted). Filled by a save or a read of the saved key; emptied by removal.
@MainActor
final class SessionAPIKey {
    private(set) var key: OpenAIAPIKey?
    private(set) var status = APIKeyStatus.notLoaded

    func hold(_ key: OpenAIAPIKey) {
        self.key = key
        status = .loaded
    }

    /// Drops the key; `reason` tells why there is none.
    func forget(_ reason: APIKeyStatus) {
        key = nil
        status = reason == .loaded ? .notLoaded : reason
    }
}
