import AppKit
import LocalAuthentication

/// How an attempt to prove who is at the Mac ended.
enum AppLockOutcome: Equatable {
    case success
    /// The person tried and was not recognised, or the system could not ask; the text says which.
    case failed(String)
    /// The person, the app or the system dismissed the question. Not an error: the lock simply stays.
    case cancelled
}

/// Who checks that the person at the Mac is its owner. The app asks LocalAuthentication; tests answer for it.
@MainActor
protocol AppLockAuthenticating {
    /// Nil when the check can be made, otherwise why not, in words for the person.
    func unavailableReason() -> String?
    func authenticate(reason: String) async -> AppLockOutcome
}

/// Touch ID, or the Mac's own password when there is no sensor or it is not set up: `.deviceOwnerAuthentication`.
/// The password goes to macOS, never through iCloudy, and nothing of it is kept.
struct SystemAuthenticator: AppLockAuthenticating {
    func unavailableReason() -> String? {
        var problem: NSError?
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.localizedDescription ?? L("Este Mac no puede comprobar tu identidad con Touch ID ni con su contraseña.")
        }
        return nil
    }

    func authenticate(reason: String) async -> AppLockOutcome {
        // The context is the receiver of the call, so it lives until the system has answered.
        let context = LAContext()
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                ? .success : .failed(L("No se pudo comprobar tu identidad."))
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// What a request from outside the window gets while iCloudy is locked.
enum AppLockError: LocalizedError, Equatable {
    case locked
    var errorDescription: String? {
        L("iCloudy está bloqueado. Desbloquéalo en su ventana con Touch ID o la contraseña del Mac y vuelve a intentarlo.")
    }
}

/// "Bloquear iCloudy": an optional lock over the app's windows, off unless the person turns it on.
///
/// While locked, the windows show the lock instead of their content (not over it), the menu bar extra shows no
/// account, and every way in from outside (links, the command line, AppleScript, Shortcuts, Services, Spotlight
/// results, files dropped on the Dock) is refused with `AppLockError.locked`. Transfers and mirrors carry on: this is
/// a lock on what the screen shows and on what other programs can ask for, not encryption of anything on disk.
///
/// The state machine is driven from outside: `start()` wires it to the system (sleep, screen lock, the app's own
/// events and a timer), and tests call the same entry points with their own clock and authenticator.
@MainActor
@Observable
final class AppLock {
    /// The idle times the setting offers, in minutes; 0 is never.
    static let idleChoices = [0, 1, 5, 15, 60]
    static let enabledKey = "appLock.enabled"
    static let idleKey = "appLock.idleMinutes"
    static let screenLockKey = "appLock.onScreenLock"
    static let vaultsKey = "appLock.vaults"

    enum SystemEvent: Equatable { case sleep, screensSlept, screenLocked, sessionResigned }

    private(set) var isLocked = false
    /// True while the system's question is on screen, so a second click does not stack another one.
    private(set) var authenticating = false
    /// Why the last attempt to unlock did not work; nil after a cancel, which needs no explanation.
    private(set) var failure: String?
    /// The last request from outside that was refused while locked, said on the lock screen.
    private(set) var refusal: String?
    private(set) var enabled: Bool
    var idleMinutes: Int { didSet { Prefs.defaults.set(idleMinutes, forKey: Self.idleKey) } }
    var lockOnScreenLock: Bool { didSet { Prefs.defaults.set(lockOnScreenLock, forKey: Self.screenLockKey) } }
    /// Whether a vault's remembered passphrase is only used after the same check.
    var protectsVaults: Bool { didSet { Prefs.defaults.set(protectsVaults, forKey: Self.vaultsKey) } }

    @ObservationIgnored var authenticator: any AppLockAuthenticating
    @ObservationIgnored var now: () -> Date
    /// Runs as the lock engages: the model closes the preview and the windows that would still show files.
    @ObservationIgnored var didLock: (() -> Void)?
    @ObservationIgnored private(set) var lastActivity: Date
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var eventMonitor: Any?
    @ObservationIgnored private var timer: Timer?

    init(authenticator: any AppLockAuthenticating = SystemAuthenticator(), now: @escaping () -> Date = { Date() }) {
        self.authenticator = authenticator
        self.now = now
        lastActivity = now()
        enabled = Prefs.bool(Self.enabledKey, default: false)
        idleMinutes = max(0, Prefs.defaults.integer(forKey: Self.idleKey))
        lockOnScreenLock = Prefs.bool(Self.screenLockKey, default: true)
        protectsVaults = Prefs.bool(Self.vaultsKey, default: true)
    }

    /// Nil when the lock can be offered; otherwise why the setting is disabled.
    var unavailableReason: String? { authenticator.unavailableReason() }

    /// Turning the lock on proves first that this person can turn it off again, so nobody locks themselves out.
    @discardableResult
    func enable() async -> AppLockOutcome {
        if let reason = unavailableReason { failure = reason; return .failed(reason) }
        let outcome = await authenticator.authenticate(reason: L("activar el bloqueo de iCloudy"))
        if outcome == .success { setEnabled(true); lastActivity = now() }
        return outcome
    }

    /// Only reachable from Configuración, which is not on screen while locked.
    func disable() { setEnabled(false); isLocked = false }

    /// What the setting does: turning the lock off is behind the check too, so the person it is meant to stop cannot
    /// simply switch it off. A Mac that can no longer make the check is not left with a lock nobody can remove.
    @discardableResult
    func turnOff() async -> AppLockOutcome {
        guard enabled, unavailableReason == nil else { disable(); return .success }
        let outcome = await authenticator.authenticate(reason: L("desactivar el bloqueo de iCloudy"))
        if outcome == .success { disable() }
        return outcome
    }

    /// Before a vault is opened with the passphrase kept in the Keychain. Success when no check is asked for.
    func confirmOwner(for reason: String) async -> AppLockOutcome {
        guard enabled, protectsVaults else { return .success }
        return await authenticator.authenticate(reason: reason)
    }

    private func setEnabled(_ value: Bool) {
        enabled = value
        Prefs.defaults.set(value, forKey: Self.enabledKey)
    }

    /// Locks now, if the lock is on. Called at launch, on the timer, on the system's events and from the menu.
    func lock() {
        guard enabled, !isLocked else { return }
        isLocked = true
        failure = nil
        refusal = nil
        didLock?()
    }

    /// Something the person did inside iCloudy: a key, a click, a scroll.
    func noteActivity() { if !isLocked { lastActivity = now() } }

    /// Locks once the app has gone unused for the chosen time.
    func checkIdle() {
        guard enabled, !isLocked, idleMinutes > 0, now().timeIntervalSince(lastActivity) >= TimeInterval(idleMinutes * 60) else { return }
        lock()
    }

    func handle(_ event: SystemEvent) {
        guard lockOnScreenLock else { return }
        lock()
    }

    /// Asks the system who is there. Success opens the windows; a failure is said; a cancel leaves things as they were.
    @discardableResult
    func unlock() async -> AppLockOutcome {
        guard isLocked else { return .success }
        guard !authenticating else { return .cancelled }
        authenticating = true
        defer { authenticating = false }
        failure = nil
        let outcome = await authenticator.authenticate(reason: L("desbloquear tus archivos"))
        switch outcome {
        case .success:
            isLocked = false; refusal = nil; lastActivity = now()
        case .failed(let message): failure = message
        case .cancelled: break
        }
        return outcome
    }

    /// For entry points from outside: throws, and says on the lock screen what was refused, while locked.
    func requireUnlocked() throws {
        guard isLocked else { return }
        refusal = AppLockError.locked.localizedDescription
        throw AppLockError.locked
    }

    /// The same as `requireUnlocked`, for callers that report the refusal themselves instead of throwing.
    func refuses() -> Bool { (try? requireUnlocked()) == nil }

    // MARK: - The system

    /// Wires the lock to the system and locks at once if the setting is on. The app calls it once, at launch.
    func start(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
               distributed: NotificationCenter = DistributedNotificationCenter.default(),
               local: NotificationCenter = .default, eventsAndTimer: Bool = true) {
        observe(workspace: workspace, distributed: distributed, local: local)
        lock()
        guard eventsAndTimer else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated { self?.noteActivity() }
            return event
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIdle() }
        }
    }

    /// The notifications that lock: the Mac going to sleep, its screens sleeping, the screen being locked and a switch
    /// to another user. Coming back to the app checks the idle time at once, since the timer does not run asleep.
    func observe(workspace: NotificationCenter, distributed: NotificationCenter, local: NotificationCenter) {
        let events: [(NotificationCenter, Notification.Name, SystemEvent?)] = [
            (workspace, NSWorkspace.willSleepNotification, .sleep),
            (workspace, NSWorkspace.screensDidSleepNotification, .screensSlept),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
            (distributed, Notification.Name("com.apple.screenIsLocked"), .screenLocked),
            (local, NSApplication.didBecomeActiveNotification, nil),
        ]
        for (center, name, event) in events {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                let act: @MainActor () -> Void = { if let event { self?.handle(event) } else { self?.checkIdle() } }
                if Thread.isMainThread { MainActor.assumeIsolated(act) } else { Task { @MainActor in act() } }
            }
            observers.append((center, token))
        }
    }

    func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        timer?.invalidate(); timer = nil
    }
}
