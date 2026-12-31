import AppKit
import XCTest
import iCloudyCommandWire
@testable import iCloudy

/// Answers for Touch ID and the Mac's password: the outcomes queued, in order, then success.
@MainActor
final class FakeAuthenticator: AppLockAuthenticating {
    var outcomes: [AppLockOutcome] = []
    var unavailable: String?
    private(set) var asked = 0
    func unavailableReason() -> String? { unavailable }
    func authenticate(reason: String) async -> AppLockOutcome {
        asked += 1
        return outcomes.isEmpty ? .success : outcomes.removeFirst()
    }
}

/// The welcome's visibility and the next steps after the first account.
@MainActor
final class WelcomeFlowTests: XCTestCase {
    func testTheFirstLaunchGreetsAtOnceAndALaterOneWaitsForTheKeychain() {
        let first = Onboarding()
        XCTAssertTrue(first.showsWelcome(accounts: 0, loading: true), "Nothing in the Keychain to wait for on the first launch")
        first.accountsChanged(count: 0, loading: false)
        XCTAssertTrue(first.launchedBefore)
        XCTAssertTrue(first.showsWelcome(accounts: 0, loading: false))

        let later = Onboarding()
        XCTAssertTrue(later.launchedBefore, "Remembered across launches")
        XCTAssertFalse(later.showsWelcome(accounts: 0, loading: true), "No welcome flashing while the stored accounts are read")
        XCTAssertFalse(later.showsWelcome(accounts: 2, loading: false))
    }

    func testTheFirstAccountOffersNextStepsOnceAndZeroAccountsBringTheWelcomeBack() {
        let flow = Onboarding()
        flow.accountsChanged(count: 0, loading: false)
        XCTAssertFalse(flow.offersNextSteps)
        flow.accountsChanged(count: 1, loading: false)
        XCTAssertFalse(flow.showsWelcome(accounts: 1, loading: false))
        XCTAssertTrue(flow.offersNextSteps, "The first account brings the suggestions")
        flow.accountsChanged(count: 2, loading: false)
        XCTAssertTrue(flow.offersNextSteps, "A second account does not take them away")
        flow.dismissNextSteps()
        XCTAssertFalse(flow.offersNextSteps)

        flow.accountsChanged(count: 0, loading: false)
        XCTAssertTrue(flow.showsWelcome(accounts: 0, loading: false), "Back to zero, back to the welcome")
        flow.accountsChanged(count: 1, loading: false)
        XCTAssertFalse(flow.offersNextSteps, "Closed once, never offered again")
        XCTAssertFalse(Onboarding().offersNextSteps)
    }

    func testAMacThatAlreadyHasAccountsIsNeverOfferedTheSteps() {
        let flow = Onboarding()
        flow.accountsChanged(count: 3, loading: true)
        flow.accountsChanged(count: 3, loading: false)
        flow.accountsChanged(count: 4, loading: false)
        XCTAssertFalse(flow.offersNextSteps)
    }

    func testTheModelFollowsItsAccounts() {
        let model = AppModel()
        XCTAssertTrue(model.showsWelcome, "First launch, no account")
        model.loadingAccounts = false
        XCTAssertTrue(model.showsWelcome)
        model.enableDemo()
        XCTAssertFalse(model.showsWelcome)
        XCTAssertTrue(model.onboarding.offersNextSteps, "Connecting from the welcome offers the next steps")
        model.accounts = []
        XCTAssertTrue(model.showsWelcome)
        XCTAssertFalse(model.onboarding.offersNextSteps)
    }

    func testEveryKindOfCloudHasATileThatStartsItsOwnFlow() {
        let ids = WelcomeView.groups.flatMap(\.choices).map(\.id)
        XCTAssertEqual(Set(ids), Set(Cloud.allCases.map(\.rawValue)).union(["icloud"]), "Every cloud, and iCloud Drive")
        XCTAssertEqual(WelcomeView.groups.map(\.id), ["personal", "servers", "storage", "experimental"])
        let model = AppModel()
        WelcomeView.groups.flatMap(\.choices).first { $0.id == Cloud.sftp.rawValue }?.start(model)
        XCTAssertEqual(model.ui.serverLogin, .sftp, "A server opens its form")
        WelcomeView.groups.flatMap(\.choices).first { $0.id == Cloud.o2.rawValue }?.start(model)
        XCTAssertNotNil(model.ui.o2Login, "O2 opens its pages")
        let preset = try? XCTUnwrap(ServerPreset.all.first)
        model.ui.serverLogin = nil
        if let preset { model.beginConnecting(preset) }
        XCTAssertEqual(model.ui.serverPreset, preset)
        XCTAssertEqual(model.ui.serverLogin, preset?.cloud)
    }

    func testTheWelcomeOffersToBringAccountsFromRcloneOrASavedConfiguration() {
        XCTAssertEqual(WelcomeHooks.actions.map(\.id), ["rclone", "configuration"])
        let model = AppModel()
        WelcomeHooks.actions[0].action(model)
        XCTAssertEqual(model.ui.configTransfer, .rclone)
        WelcomeHooks.actions[1].action(model)
        XCTAssertEqual(model.ui.configTransfer, .importArchive)
    }
}

/// «Bloquear iCloudy»: the state machine, with its clock, its authenticator and its notifications in the test's hands.
@MainActor
final class AppLockTests: XCTestCase {
    var clock = Date(timeIntervalSince1970: 1_000_000)
    let auth = FakeAuthenticator()

    private func makeLock(enabled: Bool = true) async -> AppLock {
        let lock = AppLock(authenticator: auth, now: { [unowned self] in self.clock })
        if enabled { await lock.enable() }
        return lock
    }

    func testOffByDefaultAndTurningItOnProvesTheOwnerFirst() async {
        let lock = await makeLock(enabled: false)
        XCTAssertFalse(lock.enabled)
        lock.lock()
        XCTAssertFalse(lock.isLocked, "Off, nothing locks")

        auth.outcomes = [.cancelled]
        await lock.enable()
        XCTAssertFalse(lock.enabled, "A cancel does not turn it on")
        auth.outcomes = [.failed("no")]
        await lock.enable()
        XCTAssertFalse(lock.enabled)
        await lock.enable()
        XCTAssertTrue(lock.enabled)
        XCTAssertTrue(Prefs.bool(AppLock.enabledKey, default: false), "Saved")
        XCTAssertTrue(AppLock(authenticator: auth).enabled, "and read back")

        lock.lock()
        lock.disable()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.enabled)
    }

    func testTurningItOffIsBehindTheCheckToo() async {
        let lock = await makeLock()
        auth.outcomes = [.failed("no"), .cancelled]
        let refused = await lock.turnOff()
        XCTAssertEqual(refused, .failed("no"))
        XCTAssertTrue(lock.enabled, "Whoever the lock is meant to stop cannot switch it off")
        await lock.turnOff()
        XCTAssertTrue(lock.enabled)
        await lock.turnOff()
        XCTAssertFalse(lock.enabled)
    }

    func testARememberedVaultPassphraseWaitsForTheOwner() async {
        let lock = await makeLock()
        XCTAssertTrue(lock.protectsVaults, "On unless turned off")
        auth.outcomes = [.failed("no")]
        let denied = await lock.confirmOwner(for: "abrir la bóveda")
        XCTAssertEqual(denied, .failed("no"))
        // Nothing is asked with the option off, nor with the lock off: the next answer would have been a refusal.
        auth.outcomes = [.failed("no")]
        lock.protectsVaults = false
        let free = await lock.confirmOwner(for: "abrir la bóveda")
        XCTAssertEqual(free, .success)
        lock.protectsVaults = true; lock.disable()
        let off = await lock.confirmOwner(for: "abrir la bóveda")
        XCTAssertEqual(off, .success)
        XCTAssertEqual(auth.outcomes, [.failed("no")])
    }

    func testWithoutLocalAuthenticationItCannotBeTurnedOn() async {
        auth.unavailable = "Sin Touch ID ni contraseña"
        let lock = await makeLock(enabled: false)
        XCTAssertEqual(lock.unavailableReason, "Sin Touch ID ni contraseña")
        let outcome = await lock.enable()
        XCTAssertEqual(outcome, .failed("Sin Touch ID ni contraseña"))
        XCTAssertFalse(lock.enabled)
        XCTAssertEqual(auth.asked, 0, "Nothing is asked of a Mac that cannot answer")
    }

    func testItLocksAtLaunchWhenOn() async {
        let lock = await makeLock()
        lock.start(workspace: NotificationCenter(), distributed: NotificationCenter(), local: NotificationCenter(), eventsAndTimer: false)
        XCTAssertTrue(lock.isLocked)
        lock.stop()
        lock.disable()

        let off = await makeLock(enabled: false)
        off.start(workspace: NotificationCenter(), distributed: NotificationCenter(), local: NotificationCenter(), eventsAndTimer: false)
        XCTAssertFalse(off.isLocked)
        off.stop()
    }

    func testIdleTimeLocksAndActivityPostponesIt() async {
        let lock = await makeLock()
        lock.idleMinutes = 5
        clock += 4 * 60 + 59
        lock.checkIdle()
        XCTAssertFalse(lock.isLocked)
        lock.noteActivity()
        clock += 4 * 60
        lock.checkIdle()
        XCTAssertFalse(lock.isLocked, "A click restarts the count")
        clock += 60
        lock.checkIdle()
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(Prefs.defaults.integer(forKey: AppLock.idleKey), 5)

        await lock.unlock()
        lock.idleMinutes = 0
        clock += 24 * 3600
        lock.checkIdle()
        XCTAssertFalse(lock.isLocked, "Never means never")
    }

    func testSleepAndTheScreenLockLockUnlessTurnedOff() async {
        let lock = await makeLock()
        let workspace = NotificationCenter(), distributed = NotificationCenter(), local = NotificationCenter()
        lock.observe(workspace: workspace, distributed: distributed, local: local)
        defer { lock.stop() }
        for (center, name) in [(workspace, NSWorkspace.willSleepNotification), (workspace, NSWorkspace.screensDidSleepNotification),
                               (workspace, NSWorkspace.sessionDidResignActiveNotification), (distributed, Notification.Name("com.apple.screenIsLocked"))] {
            XCTAssertFalse(lock.isLocked)
            center.post(name: name, object: nil)
            XCTAssertTrue(lock.isLocked, name.rawValue)
            await lock.unlock()
        }
        lock.lockOnScreenLock = false
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(lock.isLocked, "Only the idle time and the launch lock now")

        lock.idleMinutes = 1
        clock += 120
        local.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(lock.isLocked, "Coming back to the app checks the time the timer slept through")
    }

    func testUnlockingSucceedsFailsOrIsCancelled() async {
        let lock = await makeLock()
        lock.lock()
        XCTAssertThrowsError(try lock.requireUnlocked()) { XCTAssertEqual($0 as? AppLockError, .locked) }
        XCTAssertNotNil(lock.refusal, "The lock screen says what was refused")

        auth.outcomes = [.failed("No coincide"), .cancelled, .success]
        var outcome = await lock.unlock()
        XCTAssertEqual(outcome, .failed("No coincide"))
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(lock.failure, "No coincide")
        outcome = await lock.unlock()
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(lock.isLocked)
        XCTAssertNil(lock.failure, "A cancel needs no explanation")
        outcome = await lock.unlock()
        XCTAssertEqual(outcome, .success)
        XCTAssertFalse(lock.isLocked)
        XCTAssertNil(lock.refusal)
        XCTAssertNoThrow(try lock.requireUnlocked())
    }

    func testLockingClosesThePreviewAndCallsTheModelBack() async {
        let model = AppModel()
        var engaged = 0
        model.appLock.authenticator = auth
        await model.appLock.enable()
        model.appLock.didLock = { engaged += 1 }
        model.appLock.lock()
        model.appLock.lock()
        XCTAssertEqual(engaged, 1, "Once per lock")
    }
}

/// Every way into iCloudy from outside the window refuses while it is locked, with the same clear sentence.
@MainActor
final class LockedEntryPointTests: XCTestCase {
    let auth = FakeAuthenticator()
    private let lockedText = AppLockError.locked.localizedDescription

    private func lockedModel() async -> AppModel {
        let model = AppModel()
        model.enableDemo()
        model.demo?.latency = .milliseconds(1)
        model.loadingAccounts = false
        model.appLock.authenticator = auth
        await model.appLock.enable()
        model.appLock.lock()
        return model
    }

    func testShortcutsAndEverythingThatWaitsForTheModelAreRefused() async throws {
        let model = await lockedModel()
        do { _ = try await ColdStart.model(); XCTFail("Locked") } catch { XCTAssertEqual(error as? AppLockError, .locked) }
        do { _ = try await PauseTransfersIntent().perform(); XCTFail("Locked") } catch { XCTAssertEqual(error as? AppLockError, .locked) }
        do { _ = try await SavedJobQuery().suggestedEntities(); XCTFail("Locked") } catch { XCTAssertEqual(error as? AppLockError, .locked) }
        let unlockedModel = try await ColdStart.model(evenWhenLocked: true)
        XCTAssertTrue(unlockedModel === model, "Links still reach the model, to answer for themselves")

        // Dock drops, «show» from AppleScript and a cold Services request are delivered through here.
        var ran = false
        ColdStart.deliver { _ in ran = true }
        await drainMainActor(40)
        XCTAssertFalse(ran)
        XCTAssertNil(model.error, "Said on the lock screen, not in an alert waiting behind it")
        XCTAssertEqual(model.appLock.refusal, lockedText)

        await model.appLock.unlock()
        _ = try await PauseTransfersIntent().perform()
    }

    func testLinksOpenAndSearchNothing() async throws {
        let model = await lockedModel()
        let before = (model.selectedAccountID, model.path.map(\.id))
        await model.handle(try XCTUnwrap(URL(string: "icloudy://search?q=factura")))
        await model.handle(try XCTUnwrap(URL(string: "icloudy://open?account=demo:local&path=/Proyectos")))
        XCTAssertFalse(model.ui.showGlobalSearch)
        XCTAssertEqual(model.selectedAccountID, before.0, "Nothing was opened")
        XCTAssertEqual(model.path.map(\.id), before.1)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.appLock.refusal, lockedText)
    }

    func testTheCommandLineIsAnsweredWithTheRefusal() async throws {
        let model = await lockedModel()
        let bridge = CLIBridge()
        var asked = false
        bridge.approve = { _ in asked = true; return true }
        for command in ["pair", "accounts"] {
            let companion = try CLIBridgeTests.Companion()
            async let frames = companion.exchange()
            let request = CLIRequest(command: command, arguments: [], port: companion.port,
                                     nonce: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            await bridge.handle(request, model: model)
            guard case .message(let answer)? = try await frames.first else { return XCTFail("No answer to \(command)") }
            XCTAssertEqual(answer.ok, false)
            XCTAssertEqual(answer.error, lockedText, command)
        }
        XCTAssertFalse(asked, "No pairing dialog over the lock")
    }

    func testAppleScriptAndServicesSayItIsLocked() async throws {
        _ = await lockedModel()
        for (name, code) in [("ICListAccountsCommand", "lsac"), ("ICShowCommand", "show"), ("ICSearchCommand", "srch")] {
            let description = try XCTUnwrap(NSScriptCommandDescription(suiteName: "iCloudy Suite", commandName: name, dictionary: [
                "CommandClass": name, "AppleEventCode": code, "AppleEventClassCode": "ICLD",
            ]))
            let type = try XCTUnwrap(NSClassFromString(name) as? NSScriptCommand.Type)
            let command = type.init(commandDescription: description)
            command.directParameter = "demo:local:/Proyectos"
            XCTAssertNil(command.performDefaultImplementation())
            XCTAssertEqual(command.scriptErrorString, lockedText, name)
        }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("icloudy-test-" + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("secreto", forType: .string)
        var message: NSString = ""
        ServicesProvider().uploadToICloudy(pasteboard, userData: nil, error: &message)
        XCTAssertEqual(message as String, lockedText)
    }

    func testSpotlightResultsOpenNothing() async {
        let model = await lockedModel()
        model.openSpotlightItem(identifier: "demo:local|whatever")
        XCTAssertNil(model.error, "Not the «no longer available» alert: the lock says why")
        XCTAssertEqual(model.appLock.refusal, lockedText)
        XCTAssertFalse(model.preview.isVisible)
    }
}
