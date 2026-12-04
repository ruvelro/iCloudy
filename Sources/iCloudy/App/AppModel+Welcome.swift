import AppKit

extension AppModel {
    /// True while the window should greet instead of exploring: no account yet, or none left.
    var showsWelcome: Bool { onboarding.showsWelcome(accounts: accounts.count, loading: loadingAccounts) }

    /// Starts adding an account of `cloud` the way «Añadir cuenta» does: a sign-in page for the services, a form for
    /// a server or a storage account, O2's own pages, or a folder picker for a volume. The welcome and the sheet
    /// both come through here, so they cannot drift apart.
    func beginConnecting(_ cloud: Cloud) {
        if cloud == .volume { Task { await connectVolume() } }
        else if cloud.usesWebLogin { ui.connectionError = nil; ui.o2Login = O2LoginRequest(host: "cloud.o2online.es") }
        else if cloud.usesPasswordLogin { ui.connectionError = nil; ui.serverLogin = cloud }
        else { Task { await connect(cloud: cloud) } }
    }

    /// A server whose protocol and address are already known, from «Más servidores».
    func beginConnecting(_ preset: ServerPreset) {
        ui.connectionError = nil
        ui.serverPreset = preset
        ui.serverLogin = preset.cloud
    }

    /// What the lock does as it engages, besides covering the windows: the preview and every other window that lists
    /// files or accounts go away, so neither the screen nor Mission Control shows them. Only the explorer stays, with
    /// the lock in place of its content; the menu bar's status item is not a titled window and is left alone.
    func lockEngaged() {
        preview.close()
        // The tests' off-screen windows are theirs to close.
        guard !AppEnvironment.isTesting, let app = NSApp else { return }
        for window in app.windows where window.isVisible && window.styleMask.contains(.titled) && !Self.isExplorer(window) {
            window.close()
        }
    }

    /// The explorer's window: the one its reader saw, or one of the "explorer" group SwiftUI names after its id.
    static func isExplorer(_ window: NSWindow) -> Bool {
        window === ExplorerWindowReader.window || window.identifier?.rawValue.hasPrefix("explorer") == true
    }
}
