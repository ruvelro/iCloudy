import AppKit
import SwiftUI
import XCTest
@testable import iCloudy

/// The welcome, the lock and the locked menu, laid out for real. Off screen, AppKit exposes the toolbar and the
/// AppKit-backed controls (the collection picker, the sidebar's tabs) to accessibility but not every SwiftUI text, so
/// what is checked is that each view draws, and that the explorer's own controls are there or gone.
extension ViewRenderingTests {
    func testTheWelcomeTakesThePlaceOfTheEmptyExplorer() async throws {
        model.accounts = []
        XCTAssertTrue(model.showsWelcome)
        let rendered = try await render(ExplorerView(model: model)) { $0.contains(L("Actualizar carpeta")) }
        assertDrawn(rendered)
        XCTAssertFalse(rendered.labels.contains(L("Mis archivos")), "No empty explorer header under the welcome")
        model.enableDemo()
        XCTAssertFalse(model.showsWelcome)
        let explorer = try await render(ExplorerView(model: model)) { $0.contains(L("Mis archivos")) }
        assertOffers([L("Mis archivos")], in: explorer)
    }

    func testTheNextStepsBannerRendersAboveTheFiles() async throws {
        model.accounts = []
        model.enableDemo()
        XCTAssertTrue(model.onboarding.offersNextSteps)
        let rendered = try await render(ExplorerView(model: model)) { $0.contains(L("Mis archivos")) }
        assertDrawn(rendered)
        assertOffers([L("Mis archivos")], in: rendered)
    }

    func testTheLockedWindowShowsTheLockInsteadOfTheExplorer() async throws {
        model.appLock.authenticator = FakeAuthenticator()
        await model.appLock.enable()
        let open = try await render(LockGate(model: model, compact: false) { ExplorerView(model: self.model) }) { $0.contains(L("Mis archivos")) }
        assertOffers([L("Mis archivos"), L("Actualizar carpeta"), Account.demo.name], in: open)
        model.appLock.lock()
        let locked = try await render(LockGate(model: model, compact: false) { ExplorerView(model: self.model) }) { _ in true }
        assertDrawn(locked)
        XCTAssertFalse(locked.labels.contains { [L("Mis archivos"), L("Actualizar carpeta"), Account.demo.name, "Proyectos"].contains($0) },
                       "Nothing of the explorer is left under the lock: \(locked.labels)")
        let settings = try await render(LockGate(model: model) { SettingsView(model: self.model) }, size: NSSize(width: 540, height: 430)) { _ in true }
        XCTAssertFalse(settings.labels.contains(L("Megabytes antes de preguntar")), "Configuración is locked too")
    }

    func testTheMenuBarRendersLockedAndUnlocked() async throws {
        assertDrawn(try await render(VStack { MenuBarContent(model: self.model, queue: self.model.queue) }, size: NSSize(width: 400, height: 600)) { _ in true })
        model.appLock.authenticator = FakeAuthenticator()
        await model.appLock.enable()
        model.appLock.lock()
        assertDrawn(try await render(VStack { MenuBarContent(model: self.model, queue: self.model.queue) }, size: NSSize(width: 400, height: 600)) { _ in true })
    }

    func testTheLockSettingsRender() async throws {
        let rendered = try await render(AppLockSettings(lock: model.appLock), size: NSSize(width: 540, height: 430)) { $0.contains(L("Siempre")) }
        assertDrawn(rendered)
        assertOffers([L("Siempre")], in: rendered)
    }
}
