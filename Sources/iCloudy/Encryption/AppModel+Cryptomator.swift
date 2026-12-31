import AppKit
import SwiftUI

extension AppModel {
    /// True while the explorer shows the inside of an unlocked vault.
    var inEncryptedVault: Bool { account?.isCryptomatorVault == true }

    /// Vaults live in real folders of real accounts; the demo and a vault itself are neither.
    var canHostVault: Bool { account.map { !$0.isDemo && !$0.isCryptomatorVault } ?? false }

    /// The folder on screen holds a vault that is still locked.
    var currentFolderIsLockedVault: Bool { folderIsLockedVault(in: workspace.current) }

    /// The same for any tab, so each pane can say it about its own folder.
    func folderIsLockedVault(in tab: BrowserState) -> Bool {
        guard let account = account(of: tab), !account.isDemo, !account.isCryptomatorVault,
              let folder = tab.path.last, tab.collection == .files else { return false }
        return CryptomatorVault.isVault(tab.files) && cryptomator.unlocked(base: account.id, folder: folder.id) == nil
    }

    /// The account and the provider behind a vault, resolved again on every call so a reconnected account is used.
    private func vaultStorage(_ base: Account) -> () throws -> any CloudProvider {
        { [weak self] in
            guard let self else { throw CryptomatorError.locked }
            return try self.client(base).provider
        }
    }

    private func wireVaults() {
        guard cryptomator.didLock == nil else { return }
        cryptomator.isBusy = { [weak self] id in self?.queue.hasActive(accountID: id) ?? false }
        cryptomator.didLock = { [weak self] entry in self?.vaultDidLock(entry) }
        cryptomator.didFail = { [weak self] message in self?.error = message }
    }

    /// "Abrir bóveda…". A passphrase kept in the Keychain is tried first; the sheet only appears when it is missing or
    /// no longer opens the vault.
    func requestVaultUnlock(_ folder: CloudFile) {
        guard canHostVault, let account else { return }
        wireVaults()
        if let open = cryptomator.unlocked(base: account.id, folder: folder.id) { select(open.id); return }
        let request = CryptomatorVaults.Request(base: account, folder: folder, tab: workspace.current.id)
        guard let remembered = cryptomator.rememberedPassphrase(base: account.id, folder: folder.id) else { cryptomator.unlocking = request; return }
        Task {
            // A remembered passphrase opens the vault for whoever is at the Mac. With the lock on, that person is
            // asked to prove who they are first; a refusal opens nothing, not even the sheet to type it.
            switch await appLock.confirmOwner(for: L("abrir la bóveda «\(folder.name)»")) {
            case .success: break
            case .failed(let message): self.error = message; return
            case .cancelled: return
            }
            do { try await unlockVault(request, passphrase: remembered, remember: false) }
            catch {
                // A remembered passphrase that no longer opens the vault is forgotten; any other failure keeps it.
                if error as? CryptomatorError == .invalidPassphrase {
                    cryptomator.forgetPassphrase(CryptomatorVaults.accountID(base: account.id, folder: folder.id))
                }
                cryptomator.unlocking = request
            }
        }
    }

    /// The folder on screen, unlocked.
    func unlockCurrentFolder() {
        guard let folder = path.last else { return }
        requestVaultUnlock(folder)
    }

    /// Opens the vault on screen, or throws what went wrong for the sheet to show beside the passphrase. A sheet
    /// action throws and the sheet shows `localizedDescription`; the caller can still tell one failure from another.
    func unlockVault(_ request: CryptomatorVaults.Request, passphrase: String, remember: Bool) async throws {
        wireVaults()
        do {
            let entry = try await cryptomator.unlock(folder: request.folder, base: request.base, provider: vaultStorage(request.base),
                                                     passphrase: passphrase, remember: remember)
            showVault(entry.id, in: request.tab)
        } catch is CancellationError {}
    }

    /// Opens an unlocked vault in the tab that asked for it, or in the focused one when that tab has been closed.
    private func showVault(_ id: String, in tab: UUID?) {
        guard let tab, workspace.tab(tab) != nil else { select(id); return }
        preview.close(); globalSearch.cancel(); ui.showGlobalSearch = false
        go(to: BrowserLocation(accountID: id), tab: tab)
    }

    /// "Crear bóveda cifrada…" on a folder, or on the folder on screen when `parent` is nil.
    func requestVaultCreation(in parent: CloudFile? = nil) {
        guard canHostVault, let account, collection == .files else { return }
        let folder = parent ?? path.last ?? CloudFile(id: folderID, name: L("Mis archivos"), mime: CryptomatorProvider.folderMime,
                                                      size: nil, modified: nil, webURL: nil, isFolder: true)
        cryptomator.creating = CryptomatorVaults.Request(base: account, folder: folder, tab: workspace.current.id)
    }

    /// Creates the vault, then opens it, or throws what went wrong for the sheet.
    func createVault(_ request: CryptomatorVaults.Request, name: String, passphrase: String, remember: Bool) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = FileNames.problem(with: trimmed, for: request.base.cloud) { throw CloudError.refused(problem) }
        let api = try client(request.base)
        let siblings = try await api.list(parent: request.folder.id)
        guard !siblings.contains(where: { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) else {
            throw CloudError.conflict(L("Ya existe un elemento con ese nombre. Elige otro."))
        }
        let folder = try await CryptomatorVault.create(named: trimmed, in: request.folder.id, provider: api.provider, passphrase: passphrase)
        let vault = CloudFile(id: folder, name: trimmed, mime: CryptomatorProvider.folderMime, size: nil, modified: Date(), webURL: nil, isFolder: true)
        reloadAfterWrite(to: request.base)
        try await unlockVault(CryptomatorVaults.Request(base: request.base, folder: vault, tab: request.tab), passphrase: passphrase, remember: remember)
    }

    /// "Bloquear". Refused while the vault has transfers in flight, like disconnecting an account.
    func lockVault(_ id: String) {
        guard !queue.hasActive(accountID: id) else {
            error = L("Pausa o termina las transferencias de esta bóveda antes de bloquearla.")
            return
        }
        cryptomator.lock(id)
    }

    /// Leaves a vault that has just locked: its preview closes and the explorer goes back to the account that holds it.
    private func vaultDidLock(_ entry: CryptomatorVaults.Unlocked) {
        if preview.model.account?.id == entry.id { preview.close() }
        quotas.remove(entry.id)
        // Every tab inside the vault leaves it, in both panes, not only the focused one: the others were left on a
        // place that can no longer be listed.
        let moved = workspace.leave(entry.id, for: entry.base.id)
        let visible = Set(workspace.visibleTabs.map(\.id))
        for id in moved where visible.contains(id) { reload(tab: id) }
    }
}
