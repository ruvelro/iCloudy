import XCTest
@testable import iCloudy

/// Exporting the configuration to a file and bringing it back, on this Mac or another.
@MainActor
final class ConfigurationArchiveTests: XCTestCase {
    /// Cheap enough for a test; the format records the cost, so opening uses whatever the file says.
    private let cost = ConfigurationArchive.ScryptCost(n: 1 << 10, r: 8, p: 1)
    private let tag = UUID().uuidString.prefix(8)

    private func account(_ name: String, cloud: Cloud = .webdav, server: String? = nil) -> Account {
        Account(id: "\(cloud.rawValue):\(name)-\(tag)", cloud: cloud, name: name, email: "\(name)@\(tag).example", clientID: cloud == .google ? "cid" : "",
                clientSecret: cloud == .google ? "client-secret" : nil, serverURL: server ?? (cloud == .webdav ? "https://\(name).example/dav" : nil))
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func mirror(_ account: Account, local: URL, paused: Bool = true) -> FolderMirror {
        var mirror = FolderMirror(accountID: account.id, remoteFolderID: "/Fotos", remoteName: account.email + " / Fotos", localURL: local)
        mirror.paused = paused
        mirror.baseline = ["a.jpg": SyncEntry(local: FileStamp(size: 1, modified: Date(timeIntervalSince1970: 1)), remoteID: "/Fotos/a.jpg",
                                              remoteSize: 1, remoteModified: nil, isFolder: false)]
        mirror.stamps = ["a.jpg": FileStamp(size: 1, modified: Date(timeIntervalSince1970: 1))]
        mirror.lastError = "viejo"; mirror.activeTransferID = UUID()
        return mirror
    }

    /// A model with two accounts (one with a stored password, one OAuth with a client secret), their look, a mirror,
    /// a job, a favourite and a saved search.
    private func populated() throws -> (AppModel, Account, Account, URL) {
        let model = AppModel()
        model.mirrors.watching = false
        let dav = account("dav"), google = account("drive", cloud: .google)
        try model.directory.adopt(dav, credential: Credential(accessToken: "dav-secret", refreshToken: "", expires: .distantFuture))
        try model.directory.adopt(google, credential: Credential(accessToken: "at", refreshToken: "rt", expires: .distantFuture))
        try model.saveAppearance(AccountAppearance(alias: "Casa", tint: .green, icon: "house.fill"), for: dav)
        let local = try folder()
        model.mirrors.insertImported(mirror(dav, local: local))
        try model.jobs.add(SavedJob(name: "Copia \(tag)", sources: [.remote(accountID: dav.id, itemID: "/Docs", name: "Docs", isFolder: true, location: "Docs")],
                                    destination: .local(local, bookmark: nil)))
        model.favoriteStore.adopt([Favorite(accountID: dav.id, file: CloudFile(id: "/Docs", name: "Docs", mime: "folder", size: nil, modified: nil, webURL: nil, isFolder: true), path: [])])
        model.savedSearches.adopt([SavedSearch(name: "PDF \(tag)", query: "factura", filters: SearchFilters())])
        return (model, dav, google, local)
    }

    /// The other Mac: nothing of this test's in it, and no credential left behind by the first model.
    private func freshModel(forgetting accounts: [Account]) throws -> AppModel {
        for account in accounts { try? Vault.delete(key: account.id) }
        let model = AppModel()
        model.mirrors.watching = false
        return model
    }

    // MARK: - Round trip

    func testRoundTripWithSecretsBringsEverythingBack() async throws {
        let (source, dav, google, local) = try populated()
        let data = try await source.exportConfiguration(ConfigurationExportOptions(includeSecrets: true, passphrase: "una frase larga"), cost: cost)
        XCTAssertTrue(String(decoding: data.prefix(20), as: UTF8.self).hasPrefix("ICLOUDY-CONFIG 1\n"))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("dav-secret") || text.contains("client-secret") || text.contains("\"rt\""), "Los secretos solo van dentro de la caja cifrada")

        let archive = try ConfigurationArchive.decode(data)
        XCTAssertNil(archive.accounts.first { $0.account.id == google.id }?.account.clientSecret)
        XCTAssertTrue(archive.mirrors[0].baseline.isEmpty, "Sin líneas base salvo que se pidan")
        XCTAssertNil(archive.mirrors[0].activeTransferID); XCTAssertNil(archive.mirrors[0].lastError)
        let secrets = try await AppModel.openSecrets(of: archive, passphrase: "una frase larga")

        let target = try freshModel(forgetting: [dav, google])
        let plan = target.configurationImportPlan(archive, secrets: secrets)
        XCTAssertFalse(plan.accounts.contains { $0.duplicate || $0.needsSignIn })
        let result = target.applyConfigurationImport(plan, settings: false)
        XCTAssertEqual(result.accounts, 2); XCTAssertEqual(result.needingSignIn, 0)
        XCTAssertEqual(target.directory.keychain.readCredential(dav.id)?.accessToken, "dav-secret")
        XCTAssertEqual(target.directory.keychain.readCredential(google.id)?.refreshToken, "rt")
        XCTAssertEqual(target.accounts.first { $0.id == google.id }?.clientSecret, "client-secret")
        XCTAssertEqual(target.appearance(for: dav).alias, "Casa")
        XCTAssertFalse(target.isExpired(dav))
        XCTAssertEqual(target.mirrors.mirrors.first { $0.accountID == dav.id }?.localURL.standardizedFileURL, local.standardizedFileURL)
        XCTAssertNotNil(target.jobs.job(named: "Copia \(tag)"))
        XCTAssertTrue(target.favoriteStore.contains(accountID: dav.id, fileID: "/Docs"))
        XCTAssertTrue(target.savedSearches.items.contains { $0.name == "PDF \(tag)" })
    }

    func testWithoutSecretsAccountsComeInNeedingSignIn() async throws {
        let (source, dav, google, _) = try populated()
        var volume = account("disco", cloud: .volume, server: "/Volumes/Disco")
        volume = Account(id: volume.id, cloud: .volume, name: "Disco", email: "/Volumes/Disco", clientID: "", clientSecret: nil, serverURL: "/Volumes/Disco")
        try source.directory.adopt(volume, credential: nil)
        let data = try await source.exportConfiguration(ConfigurationExportOptions(includeBaselines: true))
        let archive = try ConfigurationArchive.decode(data)
        XCTAssertNil(archive.secrets)
        XCTAssertFalse(archive.mirrors[0].baseline.isEmpty, "Con las líneas base si se piden")
        XCTAssertNil(try archive.openSecrets(passphrase: "lo que sea"))

        let target = try freshModel(forgetting: [dav, google, volume])
        let plan = target.configurationImportPlan(archive, secrets: nil)
        XCTAssertEqual(Set(plan.accounts.filter(\.needsSignIn).map(\.id)), [dav.id, google.id], "Una carpeta del Mac no tiene sesión que perder")
        let result = target.applyConfigurationImport(plan, settings: false)
        XCTAssertEqual(result.needingSignIn, 2)
        XCTAssertTrue(target.isExpired(dav)); XCTAssertTrue(target.isExpired(google)); XCTAssertFalse(target.isExpired(volume))
        XCTAssertNil(target.directory.keychain.readCredential(dav.id))
    }

    // MARK: - Refusals

    func testAWrongPassphraseOpensNothing() async throws {
        let (source, _, _, _) = try populated()
        let archive = try ConfigurationArchive.decode(try await source.exportConfiguration(ConfigurationExportOptions(includeSecrets: true, passphrase: "correcta-123"), cost: cost))
        XCTAssertThrowsError(try archive.openSecrets(passphrase: "incorrecta")) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .wrongPassphraseOrTampered) }
    }

    func testATamperedFileIsRefused() async throws {
        let (source, dav, _, _) = try populated()
        let data = try await source.exportConfiguration(ConfigurationExportOptions(includeSecrets: true, passphrase: "correcta-123"), cost: cost)

        // The box itself, one byte flipped.
        var flipped = try ConfigurationArchive.decode(data)
        var box = flipped.secrets!.box
        box[box.count - 1] ^= 0x01
        flipped.secrets!.box = box
        XCTAssertThrowsError(try flipped.openSecrets(passphrase: "correcta-123")) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .wrongPassphraseOrTampered) }

        // The readable part: an account pointed at another server, so its password would go there.
        let redirected = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "https:\\/\\/dav.example\\/dav", with: "https:\\/\\/evil.example\\/dav")
        XCTAssertNotEqual(redirected, String(decoding: data, as: UTF8.self), "La dirección está en el archivo tal cual")
        let moved = try ConfigurationArchive.decode(Data(redirected.utf8))
        XCTAssertEqual(moved.accounts.first { $0.account.id == dav.id }?.account.serverURL, "https://evil.example/dav")
        XCTAssertThrowsError(try moved.openSecrets(passphrase: "correcta-123")) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .wrongPassphraseOrTampered) }

        // Not an archive at all, or one cut in half.
        XCTAssertThrowsError(try ConfigurationArchive.decode(Data("{\"accounts\": []}".utf8))) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .notAnArchive) }
        guard case .damaged? = catching({ try ConfigurationArchive.decode(data.prefix(data.count / 2)) }) else { return XCTFail("Un archivo cortado está dañado") }

        // Parameters that would ask for gigabytes are refused before deriving anything.
        var greedy = try ConfigurationArchive.decode(data)
        greedy.secrets!.n = 1 << 24
        XCTAssertThrowsError(try greedy.openSecrets(passphrase: "correcta-123")) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .unsafeParameters) }
    }

    private func catching(_ work: () throws -> ConfigurationArchive) -> ConfigurationArchive.Failure? {
        do { _ = try work(); return nil } catch { return error as? ConfigurationArchive.Failure }
    }

    func testAFileFromANewerVersionIsRefusedAndAMismatchedOneIsDamaged() throws {
        let body = try ConfigurationArchive().encoded().split(separator: 0x0A, maxSplits: 1)[1]
        XCTAssertThrowsError(try ConfigurationArchive.decode(Data("ICLOUDY-CONFIG 2\n".utf8) + body)) {
            XCTAssertEqual($0 as? ConfigurationArchive.Failure, .newerVersion(2))
            XCTAssertTrue($0.localizedDescription.contains("más nueva"))
        }
        XCTAssertThrowsError(try ConfigurationArchive.decode(Data("ICLOUDY-CONFIG 0\n".utf8) + body)) { XCTAssertEqual($0 as? ConfigurationArchive.Failure, .notAnArchive) }
        var later = ConfigurationArchive(); later.version = 2
        let mismatched = Data("ICLOUDY-CONFIG 1\n".utf8) + (try later.encoded().split(separator: 0x0A, maxSplits: 1)[1])
        guard case .damaged? = catching({ try ConfigurationArchive.decode(mismatched) }) else { return XCTFail("Cabecera y cuerpo de versiones distintas") }
    }

    // MARK: - Merging

    func testWhatIsAlreadyHereIsLeftAlone() async throws {
        let (source, dav, _, local) = try populated()
        let archive = try ConfigurationArchive.decode(try await source.exportConfiguration(ConfigurationExportOptions()))
        // Importing into the same model: every item is a duplicate, and the stored password is untouched.
        let plan = source.configurationImportPlan(archive, secrets: nil)
        XCTAssertTrue(plan.accounts.allSatisfy(\.duplicate))
        XCTAssertTrue(plan.mirrors.allSatisfy(\.duplicate))
        XCTAssertTrue(plan.jobs.allSatisfy(\.duplicate)); XCTAssertTrue(plan.favorites.allSatisfy(\.duplicate)); XCTAssertTrue(plan.savedSearches.allSatisfy(\.duplicate))
        XCTAssertTrue(plan.isEmpty)
        let before = (source.accounts.count, source.mirrors.mirrors.count, source.jobs.jobs.count, source.favorites.count, source.savedSearches.items.count)
        let result = source.applyConfigurationImport(plan, settings: true)
        XCTAssertEqual(result, ConfigurationImportResult())
        XCTAssertTrue(before == (source.accounts.count, source.mirrors.mirrors.count, source.jobs.jobs.count, source.favorites.count, source.savedSearches.items.count))
        XCTAssertEqual(source.directory.keychain.readCredential(dav.id)?.accessToken, "dav-secret")
        XCTAssertFalse(source.isExpired(dav))
        XCTAssertEqual(source.mirrors.mirrors.filter { $0.localURL.standardizedFileURL == local.standardizedFileURL }.count, 1)

        // The same server and user under another id is the same identity too.
        let twin = Account(id: "webdav:otro-\(tag)", cloud: .webdav, name: "dav", email: dav.email, clientID: "", clientSecret: nil, serverURL: dav.serverURL)
        XCTAssertTrue(twin.isSameIdentity(as: dav))
    }

    func testMirrorsWhoseFolderIsMissingComeInPaused() throws {
        let dav = account("dav")
        let here = try folder()
        var archive = ConfigurationArchive()
        archive.accounts = [ConfigurationArchive.AccountEntry(account: dav)]
        archive.mirrors = [ConfigurationArchive.exported(mirror(dav, local: here, paused: false), baselines: false),
                           ConfigurationArchive.exported(mirror(dav, local: URL(fileURLWithPath: "/Users/otra-persona/No existe \(tag)"), paused: false), baselines: false),
                           ConfigurationArchive.exported(mirror(account("ausente"), local: try folder(), paused: false), baselines: false)]
        let target = try freshModel(forgetting: [dav])
        let plan = target.configurationImportPlan(archive, secrets: nil)
        XCTAssertNil(plan.mirrors[0].note); XCTAssertFalse(plan.mirrors[0].mirror.paused)
        XCTAssertTrue(plan.mirrors[1].mirror.paused)
        XCTAssertTrue(plan.mirrors[1].note?.contains("no existe en este Mac") == true)
        XCTAssertTrue(plan.mirrors[2].mirror.paused, "Un reflejo de una cuenta que no llega ni está aquí espera")
        XCTAssertEqual(plan.mirrors[1].mirror.lastError, plan.mirrors[1].note, "El motivo queda a la vista en el reflejo")
        // Inserted paused it is persisted and never planned; the one whose folder exists is left out here so the test
        // does not start a sync against a server that is not there.
        let result = target.applyConfigurationImport(ConfigurationImportPlan(accounts: plan.accounts, mirrors: Array(plan.mirrors.dropFirst())), settings: false)
        XCTAssertEqual(result.mirrors, 2); XCTAssertEqual(result.pausedMirrors, 2)
        XCTAssertTrue(target.mirrors.mirrors.allSatisfy(\.paused))
    }

    func testSettingsOnlyDifferencesAndOnlyWhenAsked() throws {
        Prefs.defaults.set(true, forKey: Prefs.thumbnails)
        Prefs.defaults.set(4, forKey: Prefs.transferConcurrency)
        var archive = ConfigurationArchive()
        archive.settings = ConfigurationArchive.settings(from: Prefs.defaults)
        XCTAssertEqual(archive.settings[Prefs.thumbnails], ConfigurationArchive.SettingValue(true))
        XCTAssertEqual(archive.settings[Prefs.transferConcurrency]?.int, 4)
        archive.settings[Prefs.thumbnails] = ConfigurationArchive.SettingValue(false)
        archive.settings["unaClaveCualquiera"] = ConfigurationArchive.SettingValue("x")
        let model = try freshModel(forgetting: [])
        let plan = model.configurationImportPlan(archive, secrets: nil)
        XCTAssertEqual(Array(plan.settings.keys), [Prefs.thumbnails], "Solo lo distinto, y solo claves conocidas")
        model.applyConfigurationImport(plan, settings: false)
        XCTAssertTrue(Prefs.defaults.bool(forKey: Prefs.thumbnails))
        XCTAssertEqual(model.applyConfigurationImport(plan, settings: true).settings, 1)
        XCTAssertFalse(Prefs.defaults.bool(forKey: Prefs.thumbnails))
        XCTAssertNil(Prefs.defaults.object(forKey: "unaClaveCualquiera"))
    }
}
