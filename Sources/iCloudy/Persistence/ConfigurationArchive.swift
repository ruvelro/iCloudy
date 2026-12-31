import Foundation
import CryptoKit

/// iCloudy's configuration in one file, to move it to another Mac or keep it aside: the accounts (who and where, and
/// how each looks in the sidebar), the mirrors, the saved jobs, the favourites, the saved searches and the settings
/// that change behaviour. Never the caches, the history or the queue.
///
/// The file is a header line, `ICLOUDY-CONFIG <version>`, then JSON. Secrets (the Keychain entries and the OAuth
/// client secrets of the accounts) are left out unless the person asks for them, and then they travel only as one
/// AES-256-GCM box whose key is derived from a passphrase with scrypt. The box's associated data is the header and
/// the identity and address of every account, so an address changed in the readable part (to send a password to
/// another server) makes the box fail to open, exactly like a wrong passphrase.
struct ConfigurationArchive: Codable {
    static let magic = "ICLOUDY-CONFIG"
    static let currentVersion = 1

    enum Failure: Error, LocalizedError, Equatable {
        case notAnArchive
        case newerVersion(Int)
        case damaged(String)
        /// A wrong passphrase and a file modified after it was written look the same to AES-GCM, on purpose.
        case wrongPassphraseOrTampered
        case unsafeParameters
        var errorDescription: String? {
            switch self {
            case .notAnArchive: return L("No es un archivo de configuración de iCloudy.")
            case .newerVersion(let version): return L("El archivo es del formato \(version), de una versión de iCloudy más nueva que esta. Actualiza iCloudy para importarlo.")
            case .damaged(let reason): return L("El archivo de configuración está dañado: \(reason)")
            case .wrongPassphraseOrTampered: return L("La contraseña no es correcta, o el archivo se ha modificado después de exportarlo.")
            case .unsafeParameters: return L("El archivo pide un cifrado con parámetros fuera de lo razonable, y no se abre.")
            }
        }
    }

    /// One account as exported: no bookmark of another Mac's sandbox is worth anything, but the one of this Mac is,
    /// so it is kept; the OAuth client secret is not, unless secrets are included.
    struct AccountEntry: Codable, Equatable {
        var account: Account
        var appearance: AccountAppearance?
    }

    /// A preference, typed as `UserDefaults` keeps it.
    struct SettingValue: Codable, Equatable {
        var bool: Bool?
        var int: Int?
        var double: Double?
        var string: String?
        var data: Data?

        init?(_ object: Any?) {
            switch object {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): bool = number.boolValue
            case let number as NSNumber where ["d", "f"].contains(String(cString: number.objCType)): double = number.doubleValue
            case let number as NSNumber: int = number.intValue
            case let text as String: string = text
            case let bytes as Data: data = bytes
            default: return nil
            }
        }
        var object: Any? {
            if let bool { return bool }
            if let int { return int }
            if let double { return double }
            if let string { return string }
            return data
        }
    }

    /// The scrypt parameters, the salt and the sealed box (nonce, ciphertext and tag).
    struct SealedSecrets: Codable, Equatable {
        var kdf = "scrypt"
        var n: Int
        var r: Int
        var p: Int
        var salt: Data
        var cipher = "AES-256-GCM"
        var box: Data
    }

    /// What the box holds, keyed by the Keychain key of each credential (an account's id, or its parent's for a
    /// shared drive) and by account id for the OAuth client secrets.
    struct Secrets: Codable {
        var credentials: [String: Credential] = [:]
        var clientSecrets: [String: String] = [:]
    }

    struct ScryptCost: Equatable {
        var n: Int, r: Int, p: Int
        /// What Cryptomator uses for its masterkeys: about a second and 32 MB here, per attempt.
        static let standard = ScryptCost(n: 1 << 15, r: 8, p: 1)
        /// Bounds for a file being opened, so a crafted one cannot ask for gigabytes.
        var isReasonable: Bool { n >= 2 && n <= 1 << 20 && n & (n - 1) == 0 && (1...32).contains(r) && (1...16).contains(p) }
    }

    var version = ConfigurationArchive.currentVersion
    var created = Date()
    var app = ""
    var accounts: [AccountEntry] = []
    var mirrors: [FolderMirror] = []
    var includesBaselines = false
    var jobs: [SavedJob] = []
    var favorites: [Favorite] = []
    var savedSearches: [SavedSearch] = []
    var settings: [String: SettingValue] = [:]
    var secrets: SealedSecrets?

    // MARK: File

    /// The header line, then the JSON. Keys sorted so two exports of the same state are the same bytes.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return Data((Self.magic + " " + String(version) + "\n").utf8) + (try encoder.encode(self))
    }

    static func decode(_ data: Data) throws -> ConfigurationArchive {
        guard let newline = data.firstIndex(of: 0x0A), let header = String(data: data[data.startIndex..<newline], encoding: .utf8) else { throw Failure.notAnArchive }
        let fields = header.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard fields.count == 2, fields[0] == magic, let version = Int(fields[1]), version >= 1 else { throw Failure.notAnArchive }
        guard version <= currentVersion else { throw Failure.newerVersion(version) }
        let archive: ConfigurationArchive
        do { archive = try JSONDecoder().decode(ConfigurationArchive.self, from: data[data.index(after: newline)...]) }
        catch { throw Failure.damaged(error.localizedDescription) }
        // The header and the body must agree, or one of them was edited.
        guard archive.version == version else { throw Failure.damaged(L("la cabecera y el contenido no son de la misma versión.")) }
        return archive
    }

    // MARK: Secrets

    /// What the box is bound to: the header and, for every account, its identity and where it connects.
    var associatedData: Data {
        var text = Self.magic + " " + String(version) + "\n"
        for entry in accounts {
            let account = entry.account
            let options = account.options.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: "\u{1F}")
            text += [account.id, account.cloud.rawValue, account.email, account.serverURL ?? "", options].joined(separator: "\u{1E}") + "\n"
        }
        return Data(text.utf8)
    }

    static func key(passphrase: String, salt: Data, cost: ScryptCost) throws -> SymmetricKey {
        guard cost.isReasonable else { throw Failure.unsafeParameters }
        return SymmetricKey(data: try Scrypt.derive(password: [UInt8](passphrase.utf8), salt: [UInt8](salt), n: cost.n, r: cost.r, p: cost.p, length: 32))
    }

    /// Seals `secrets` into the archive. Call it last: the box is bound to the accounts as they are now.
    mutating func seal(_ secrets: Secrets, passphrase: String, cost: ScryptCost = .standard) throws {
        guard !passphrase.isEmpty else { throw CloudError.message(L("Escribe una contraseña para proteger las credenciales.")) }
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw CloudError.message(L("No se pudo generar una sal aleatoria.")) }
        let key = try Self.key(passphrase: passphrase, salt: salt, cost: cost)
        let sealed = try AES.GCM.seal(try JSONEncoder().encode(secrets), using: key, authenticating: associatedData)
        guard let box = sealed.combined else { throw CloudError.message(L("No se pudieron cifrar las credenciales.")) }
        self.secrets = SealedSecrets(n: cost.n, r: cost.r, p: cost.p, salt: salt, box: box)
    }

    /// The secrets, or `wrongPassphraseOrTampered`. Nil when the file was exported without them.
    func openSecrets(passphrase: String) throws -> Secrets? {
        guard let secrets else { return nil }
        guard secrets.kdf == "scrypt", secrets.cipher == "AES-256-GCM" else { throw Failure.damaged(L("usa un cifrado que esta versión no conoce.")) }
        let key = try Self.key(passphrase: passphrase, salt: secrets.salt, cost: ScryptCost(n: secrets.n, r: secrets.r, p: secrets.p))
        let plain: Data
        do { plain = try AES.GCM.open(try AES.GCM.SealedBox(combined: secrets.box), using: key, authenticating: associatedData) }
        catch { throw Failure.wrongPassphraseOrTampered }
        do { return try JSONDecoder().decode(Secrets.self, from: plain) }
        catch { throw Failure.damaged(error.localizedDescription) }
    }
}

// MARK: - What goes out

@MainActor
extension ConfigurationArchive {
    /// The preferences that change how iCloudy behaves. Not the window's state, the update checker's dates, the demo
    /// or the Finder integration, which depends on how each copy of the app is signed.
    static let settingKeys: [String] = [
        Prefs.menuBar, Prefs.previewFollowsSelection, Prefs.previewConsentMB, Prefs.listingCache, Prefs.historyLimit,
        Prefs.storageStyle, Prefs.transferPlan, Prefs.thumbnails, Prefs.notifyTransfers, Prefs.dockIcon,
        Prefs.automaticUpdateChecks, Prefs.transferConcurrency, Prefs.transferPerAccount, Prefs.transferFilesPerJob,
        Prefs.linkAudit, Prefs.linkAuditOpen,
        Prefs.uploadLimitEnabled, Prefs.uploadLimitValue, Prefs.uploadLimitUnit,
        Prefs.downloadLimitEnabled, Prefs.downloadLimitValue, Prefs.downloadLimitUnit,
        Prefs.transferWindowEnabled, Prefs.transferWindowStart, Prefs.transferWindowEnd, Prefs.pauseOnCostlyNetwork,
        Prefs.accountBandwidthLimits, ExternalEditor.autoUploadKey,
        OfflineSettings.budgetKey, OfflineSettings.refreshKey, OfflineSettings.keepPreviewsKey,
        CryptomatorVaults.idlePreference, ExplorerSettings.columnsKey, ExplorerSettings.groupingKey, ExplorerSettings.searchGroupingKey,
        "viewMode",
    ]

    static func settings(from defaults: UserDefaults) -> [String: SettingValue] {
        var values: [String: SettingValue] = [:]
        for key in settingKeys { if let value = SettingValue(defaults.object(forKey: key)) { values[key] = value } }
        return values
    }

    /// A mirror as it travels: where and how, with none of the state of a run. Its baseline only when asked: without
    /// it the first sync on the other Mac compares both sides from scratch, which is what is safe for a folder that
    /// may not hold the same files there.
    static func exported(_ mirror: FolderMirror, baselines: Bool) -> FolderMirror {
        var copy = mirror
        copy.activeTransferID = nil; copy.pendingStamps = nil; copy.pendingKeys = nil; copy.pendingRemote = nil
        copy.lastError = nil; copy.changesWhilePaused = []; copy.unresolvedConflicts = []; copy.conflictDecisions = [:]
        copy.lastScheduledRun = nil; copy.lastVerified = nil; copy.lastVerification = nil
        if !baselines {
            copy.baseline = [:]; copy.stamps = [:]; copy.remoteEntries = [:]; copy.lastSync = nil; copy.lastReport = nil
        }
        return copy
    }

    /// A job as it travels: its definition, not how its last run went.
    static func exported(_ job: SavedJob) -> SavedJob {
        SavedJob(id: job.id, name: job.name, sources: job.sources, destination: job.destination, options: job.options)
    }
}

extension Account {
    /// The same account with another OAuth client secret: the field is a constant everywhere else.
    func with(clientSecret: String?) -> Account {
        Account(id: id, cloud: cloud, name: name, email: email, clientID: clientID, clientSecret: clientSecret,
                serverURL: serverURL, bookmark: bookmark, options: options)
    }
    /// Two accounts are the same identity when they have the same id, or the same provider, address and user.
    func isSameIdentity(as other: Account) -> Bool {
        id == other.id || (cloud == other.cloud && serverURL == other.serverURL && email == other.email && driveID == other.driveID)
    }
}

// MARK: - What comes in

/// What importing an archive would do, item by item, shown before anything is stored.
@MainActor
struct ConfigurationImportPlan {
    struct AccountItem: Identifiable {
        var entry: ConfigurationArchive.AccountEntry
        var credential: Credential?
        /// Already connected here (same id, or same provider, address and user): left as it is.
        var duplicate: Bool
        var id: String { entry.account.id }
        /// Comes in without a session, to be signed in again. A folder of this Mac has no session to lose.
        var needsSignIn: Bool { !duplicate && credential == nil && entry.account.credentialKey == entry.account.id && entry.account.cloud != .volume }
    }
    struct MirrorItem: Identifiable {
        var mirror: FolderMirror
        var duplicate: Bool
        /// Why it comes in paused, when it does.
        var note: String?
        var id: UUID { mirror.id }
    }

    var accounts: [AccountItem] = []
    var mirrors: [MirrorItem] = []
    var jobs: [(job: SavedJob, duplicate: Bool)] = []
    var favorites: [(favorite: Favorite, duplicate: Bool)] = []
    var savedSearches: [(search: SavedSearch, duplicate: Bool)] = []
    /// Only the settings whose value differs from this Mac's.
    var settings: [String: ConfigurationArchive.SettingValue] = [:]

    var newAccounts: [AccountItem] { accounts.filter { !$0.duplicate } }
    var newMirrors: [MirrorItem] { mirrors.filter { !$0.duplicate } }
    var isEmpty: Bool {
        newAccounts.isEmpty && newMirrors.isEmpty && !jobs.contains { !$0.duplicate } && !favorites.contains { !$0.duplicate }
            && !savedSearches.contains { !$0.duplicate } && settings.isEmpty
    }

    /// Compares the archive with what is here. `secrets` is what the box held, if it was opened; `folderExists` says
    /// whether a local path is on this Mac.
    static func make(_ archive: ConfigurationArchive, secrets: ConfigurationArchive.Secrets?,
                     accounts existing: [Account], mirrors existingMirrors: [FolderMirror], jobs existingJobs: [SavedJob],
                     favorites existingFavorites: [Favorite], searches existingSearches: [SavedSearch], defaults: UserDefaults,
                     folderExists: (URL) -> Bool) -> ConfigurationImportPlan {
        var plan = ConfigurationImportPlan()
        for entry in archive.accounts {
            var account = entry.account
            if let secret = secrets?.clientSecrets[account.id] { account = account.with(clientSecret: secret) }
            let credential = account.credentialKey == account.id ? secrets?.credentials[account.id] : nil
            plan.accounts.append(AccountItem(entry: ConfigurationArchive.AccountEntry(account: account, appearance: entry.appearance), credential: credential,
                                             duplicate: existing.contains { $0.isSameIdentity(as: account) }))
        }
        let known = Set(existing.map(\.id)).union(archive.accounts.map(\.account.id))
        var claimedFolders = Set(existingMirrors.map { $0.localURL.standardizedFileURL })
        var usedIDs = Set(existingMirrors.map(\.id))
        for incoming in archive.mirrors {
            var mirror = incoming
            let folder = mirror.localURL.standardizedFileURL
            // The same folder mirrored twice would run two syncs over it; the manager refuses it when added by hand.
            let duplicate = claimedFolders.contains(folder) && mirror.mode != .cloudPair
            if usedIDs.contains(mirror.id) { mirror.id = UUID() }
            var note: String?
            if !duplicate {
                claimedFolders.insert(folder); usedIDs.insert(mirror.id)
                if mirror.mode != .cloudPair, !folderExists(folder) {
                    note = L("La carpeta «\(folder.path)» no existe en este Mac. Créala o mueve aquí la de origen, y reanuda el reflejo.")
                } else if !known.contains(mirror.accountID) || mirror.peerAccountID.map({ !known.contains($0) }) == true {
                    note = L("La cuenta de este reflejo no está conectada en este Mac. Conéctala y reanuda el reflejo.")
                }
                if let note { mirror.paused = true; mirror.lastError = note }
            }
            plan.mirrors.append(MirrorItem(mirror: mirror, duplicate: duplicate, note: note))
        }
        for incoming in archive.jobs {
            var job = ConfigurationArchive.exported(incoming)
            let duplicate = existingJobs.contains { $0.name.compare(job.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            if existingJobs.contains(where: { $0.id == job.id }) { job.id = UUID() }
            plan.jobs.append((job, duplicate))
        }
        let favoriteIDs = Set(existingFavorites.map(\.id))
        plan.favorites = archive.favorites.map { ($0, favoriteIDs.contains($0.id)) }
        plan.savedSearches = archive.savedSearches.map { search in
            (search, existingSearches.contains { $0.name.localizedCaseInsensitiveCompare(search.name) == .orderedSame })
        }
        for (key, value) in archive.settings where ConfigurationArchive.settingKeys.contains(key) {
            if ConfigurationArchive.SettingValue(defaults.object(forKey: key)) != value { plan.settings[key] = value }
        }
        return plan
    }
}
