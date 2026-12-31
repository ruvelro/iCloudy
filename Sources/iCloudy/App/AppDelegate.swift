import SwiftUI
import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    /// The window sets `model` when it appears, which is after a cold start's first requests; the model registers
    /// itself as soon as it exists, so quitting before any window was shown still saves the queue.
    @MainActor private var current: AppModel? { model ?? AppModel.shared }
    private let services = ServicesProvider()
    /// Clicking the Dock icon with no window open must bring the explorer back, not just activate a headless process.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { true }
    /// `icloudy://` links arrive as a Get URL Apple Event. Handling it here, before SwiftUI sees it, keeps a link from
    /// opening a second window, and a link that launches the app waits for the accounts like any other request.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }
    @MainActor @objc func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, let url = URL(string: text) else { return }
        // `handle` answers a locked app itself, so a command-line request hears why instead of waiting.
        ColdStart.deliver(evenWhenLocked: true) { model in Task { await model.handle(url) } }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        DockIcon.apply()
        NSApp.activate(ignoringOtherApps: true)
        // "Subir a iCloudy" in any app's Services menu, declared in Info.plist and handled in this process.
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
    }
    /// Files dropped on the Dock icon, or opened with "Abrir con", go to the folder currently shown. When the drop is
    /// what launches the app this arrives before the model exists, so it waits for the accounts instead of being lost.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        ColdStart.deliver { $0.enqueueUploads(files) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let unsaved = current?.editor.unsaved, !unsaved.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("Hay cambios sin subir")
            // While iCloudy is locked nothing outside its window names a file, this alert included.
            let names = current?.appLock.isLocked == true ? "«…»" : unsaved.prefix(5).map { "«\($0.remoteName)»" }.joined(separator: ", ")
            alert.informativeText = L("Guardaste cambios en \(names) que todavía no están en la nube. Si sales ahora, iCloudy conserva las copias y te las ofrecerá para subir la próxima vez que lo abras.")
            alert.addButton(withTitle: L("Continuar en iCloudy"))
            alert.addButton(withTitle: L("Salir"))
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        guard current?.hasActiveTransfers == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L("Hay transferencias pendientes")
        alert.informativeText = L("La cola se guardará en pausa. Al volver a abrir podrás reanudarla. Los elementos ya completados se conservarán.")
        alert.addButton(withTitle: L("Continuar en iCloudy"))
        alert.addButton(withTitle: L("Salir"))
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        current?.queue.pauseAll()
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        current?.queue.flush() // coalesced checkpoints still in memory
        current?.localCopies.flush() // and the index of what a finished transfer put on this Mac
        current?.offline.flush() // and the copies kept for offline use
        current?.mirrors.flush() // and the baseline of a two-way sync that was running
        if let model = current { model.workspaceStore.save(model.workspace) } // tabs changed in the last second
        current?.preview.close()
        StoreWriter.shared.flush() // everything handed to the background writer reaches the disk before exiting
    }
}
