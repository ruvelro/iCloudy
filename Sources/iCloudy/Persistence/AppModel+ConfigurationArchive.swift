import Foundation

/// What the export sheet lets the person choose.
struct ConfigurationExportOptions: Equatable {
    var includeSecrets = false
    var passphrase = ""
    var includeBaselines = false
    var includeSettings = true
}

/// What an import did, for the sheet's last word.
struct ConfigurationImportResult: Equatable {
    var accounts = 0
    var needingSignIn = 0
    var mirrors = 0
    var pausedMirrors = 0
    var jobs = 0
    var favorites = 0
    var savedSearches = 0
    var settings = 0
    var failures: [String] = []
}

extension AppModel {
    /// The configuration as it is now. Secrets are read from the Keychain only when asked for, and sealed at once.
    func exportConfiguration(_ options: ConfigurationExportOptions, cost: ConfigurationArchive.ScryptCost = .standard) async throws -> Data {
        var archive = ConfigurationArchive()
        archive.app = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        // The demo is local and comes back by itself; a vault's account lives in the vaults' own list.
        let exportable = accounts.filter { !$0.isDemo && !$0.isCryptomatorVault }
        var secrets = ConfigurationArchive.Secrets()
        archive.accounts = exportable.map { account in
            if options.includeSecrets {
                if account.credentialKey == account.id, let credential = directory.keychain.readCredential(account.id) { secrets.credentials[account.id] = credential }
                if let secret = account.clientSecret { secrets.clientSecrets[account.id] = secret }
            }
            return ConfigurationArchive.AccountEntry(account: account.with(clientSecret: nil), appearance: appearances[account.id])
        }
        archive.includesBaselines = options.includeBaselines
        // What belongs to the demo stays here with it.
        archive.mirrors = mirrors.mirrors.filter { !$0.accountID.hasPrefix("demo:") }.map { ConfigurationArchive.exported($0, baselines: options.includeBaselines) }
        archive.jobs = jobs.jobs.map(ConfigurationArchive.exported)
        archive.favorites = favorites.filter { !$0.accountID.hasPrefix("demo:") }
        archive.savedSearches = savedSearches.items
        if options.includeSettings { archive.settings = ConfigurationArchive.settings(from: Prefs.defaults) }
        if options.includeSecrets {
            // scrypt is slow on purpose; it runs off the main thread, on a copy that crosses over as bytes.
            let raw = try archive.encoded(), payload = try JSONEncoder().encode(secrets), passphrase = options.passphrase
            return try await blockingIO {
                var copy = try ConfigurationArchive.decode(raw)
                try copy.seal(try JSONDecoder().decode(ConfigurationArchive.Secrets.self, from: payload), passphrase: passphrase, cost: cost)
                return try copy.encoded()
            }
        }
        return try archive.encoded()
    }

    /// Opens the box off the main thread. Nil when the file carries no secrets.
    nonisolated static func openSecrets(of archive: ConfigurationArchive, passphrase: String) async throws -> ConfigurationArchive.Secrets? {
        let data = try archive.encoded()
        let payload = try await blockingIO { try ConfigurationArchive.decode(data).openSecrets(passphrase: passphrase).map { try JSONEncoder().encode($0) } }
        return try payload.map { try JSONDecoder().decode(ConfigurationArchive.Secrets.self, from: $0) }
    }

    func configurationImportPlan(_ archive: ConfigurationArchive, secrets: ConfigurationArchive.Secrets?) -> ConfigurationImportPlan {
        ConfigurationImportPlan.make(archive, secrets: secrets, accounts: accounts, mirrors: mirrors.mirrors, jobs: jobs.jobs,
                                     favorites: favorites, searches: savedSearches.items, defaults: Prefs.defaults,
                                     folderExists: { url in
                                         var folder: ObjCBool = false
                                         return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
                                     })
    }

    /// Adds what the plan marks as new; nothing that exists here is replaced. Accounts go first, through the
    /// directory and with their secret in the Keychain, so the mirrors and jobs that name them find them.
    @discardableResult
    func applyConfigurationImport(_ plan: ConfigurationImportPlan, settings applySettings: Bool) -> ConfigurationImportResult {
        var result = ConfigurationImportResult()
        for item in plan.newAccounts {
            let account = item.entry.account
            do {
                try directory.adopt(account, credential: item.credential)
                result.accounts += 1
                if let appearance = item.entry.appearance, appearances[account.id] == nil { try? saveAppearance(appearance, for: account) }
                // A shared drive borrows its parent's session, and is as signed in as the parent is.
                let parent = account.credentialKey
                if item.needsSignIn || (parent != account.id && directory.isExpired(parent)) {
                    directory.markExpired(account.id, reason: L("Importada sin credenciales: vuelve a iniciar sesión."))
                    result.needingSignIn += 1
                }
            } catch { result.failures.append(L("«\(account.name)»: \(error.localizedDescription)")) }
        }
        for item in plan.newMirrors {
            mirrors.insertImported(item.mirror)
            result.mirrors += 1
            if item.mirror.paused { result.pausedMirrors += 1 }
        }
        for (job, duplicate) in plan.jobs where !duplicate {
            do { try jobs.add(job); result.jobs += 1 }
            catch { result.failures.append(L("Trabajo «\(job.name)»: \(error.localizedDescription)")) }
        }
        result.favorites = favoriteStore.adopt(plan.favorites.filter { !$0.duplicate }.map(\.favorite))
        result.savedSearches = savedSearches.adopt(plan.savedSearches.filter { !$0.duplicate }.map(\.search))
        if applySettings {
            for (key, value) in plan.settings { Prefs.defaults.set(value.object, forKey: key); result.settings += 1 }
        }
        if selectedAccountID == nil, let first = plan.newAccounts.first { select(first.id) }
        return result
    }
}
