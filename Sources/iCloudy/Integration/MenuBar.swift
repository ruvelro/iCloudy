import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Status-bar menu: what the queue is doing right now, plus the actions worth reaching without switching windows.
struct MenuBarContent: View {
    @Bindable var model: AppModel
    @Bindable var queue: TransferQueue
    @Environment(\.openWindow) private var openWindow

    private var running: [Transfer] { queue.items.filter { $0.state == .running } }
    private var waiting: Int { queue.items.filter { $0.state == .queued }.count }
    private var paused: Int { queue.items.filter { $0.state == .paused }.count }
    private var failed: Int { queue.items.filter { $0.state == .failed }.count }

    var body: some View {
        if model.appLock.isLocked { locked } else { unlocked }
    }

    /// While iCloudy is locked the menu names no file, account, search or job: it says that transfers go on, and
    /// offers to unlock or to quit.
    @ViewBuilder private var locked: some View {
        Text("iCloudy está bloqueado")
        if !running.isEmpty || waiting > 0 { Text("Las transferencias siguen en marcha") }
        Divider()
        Button("Desbloquear iCloudy…") { activate(); Task { await model.appLock.unlock() } }
        Divider()
        Button("Salir de iCloudy") { NSApp.terminate(nil) }
    }

    @ViewBuilder private var unlocked: some View {
        if running.count == 1, let active = running.first {
            Text(active.name)
            Text(active.metrics)
            if waiting > 0 { Text("\(waiting) en espera") }
        } else if running.count > 1 {
            // Several at once: the whole queue first, then each job, so the line under the icon still adds up.
            let activity = TransferActivity(queue.items)
            Text("\(running.count) transferencias en curso")
            Text(verbatim: ([activity.progress.formatted(.percent.precision(.fractionLength(0)))] + (activity.speed.map { [$0] } ?? [])).joined(separator: " · "))
            ForEach(running.prefix(5)) { transfer in
                Text(verbatim: transfer.name + " · " + transfer.progress.formatted(.percent.precision(.fractionLength(0))))
            }
            if waiting > 0 { Text("\(waiting) en espera") }
        } else if waiting > 0 {
            Text("\(waiting) transferencias en espera")
        } else if !model.isOnline {
            Text("Sin conexión")
        } else {
            Text("Sin transferencias activas")
        }
        if let hold = queue.hold, hold != .offline { Text(verbatim: hold.detail(window: queue.policy.window)) }
        if paused > 0 { Text("\(paused) en pausa") }
        if failed > 0 { Text("\(failed) con error") }
        Divider()
        Button("Abrir iCloudy") { activate() }
        Button("Subir el portapapeles…") { activate(); model.uploadFromPasteboard() }
            .disabled(!model.canWrite)
        Button("Buscar en todas las nubes") { activate(); model.preview.close(); model.ui.showGlobalSearch = true }
        if !model.savedSearches.items.isEmpty {
            Menu("Búsquedas guardadas") {
                ForEach(model.savedSearches.items) { item in Button(item.name) { activate(); model.runSavedSearch(item) } }
            }
        }
        Divider()
        if queue.hasActive { Button("Pausar todas") { queue.pauseAll() } }
        if queue.resumableCount > 0 { Button("Reanudar todas") { _ = queue.resumeAll() } }
        if !model.mirrors.mirrors.isEmpty {
            Button("Sincronizar reflejos") { _ = model.syncAllMirrors() }
        }
        Menu("Trabajos guardados") {
            ForEach(model.jobs.jobs) { job in
                Button(job.name) {
                    Task { do { try await model.runJob(id: job.id) } catch { model.error = error.localizedDescription } }
                }.disabled(job.running)
            }
            if !model.jobs.jobs.isEmpty { Divider() }
            Button("Gestionar trabajos…") { NSApp.activate(ignoringOtherApps: true); openWindow(id: "jobs") }
        }
        Divider()
        ForEach(model.accounts) { account in
            Text(model.accountTitle(account) + " · " + storage(account))
        }
        Divider()
        SettingsLink { Label("Configuración…", systemImage: "gearshape") }
        Button("Salir de iCloudy") { NSApp.terminate(nil) }
    }
    private func storage(_ account: Account) -> String {
        switch model.storageQuotas[account.id] {
        case .available(let quota): return quota.summary
        case .unavailable: return L("espacio no disponible")
        default: return L("consultando…")
        }
    }
    private func activate() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "explorer")
    }
}

/// Receives files and text sent from any app through the Services menu. It runs inside iCloudy, so it needs neither an
/// app extension nor an App Group; the pasteboard carries the sandbox extensions that grant read access to the files.
/// Picking the service can launch the app, so the request waits for the accounts instead of finding no model.
final class ServicesProvider: NSObject {
    @objc func uploadToICloudy(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []).filter(\.isFileURL)
        let text = pasteboard.string(forType: .string)
        guard !urls.isEmpty || !(text ?? "").isEmpty else {
            error.pointee = L("No hay archivos ni texto que subir.") as NSString
            return
        }
        // A locked iCloudy says so to the app that asked; a cold start that finds it locked is refused by ColdStart.
        let locked = MainActor.assumeIsolated { AppModel.shared?.appLock.refuses() ?? false }
        guard !locked else {
            error.pointee = AppLockError.locked.localizedDescription as NSString
            return
        }
        // The pasteboard is read above, while the system still holds it; only the upload waits.
        Task { @MainActor in
            ColdStart.deliver { model in
                NSApp.activate(ignoringOtherApps: true)
                if !urls.isEmpty { _ = model.enqueueUploads(urls) }
                else if let text { model.uploadText(text) }
            }
        }
    }
}
