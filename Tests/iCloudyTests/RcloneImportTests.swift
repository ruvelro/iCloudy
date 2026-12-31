import XCTest
import CommonCrypto
@testable import iCloudy

/// rclone.conf as rclone reads it, its obscured passwords, and what each kind of remote becomes in iCloudy.
@MainActor
final class RcloneImportTests: XCTestCase {
    private func remote(_ name: String, _ values: [String: String]) -> RcloneRemote { RcloneRemote(name: name, values: values) }
    private func obscured(_ password: String) -> String {
        try! RcloneObscure.obscure(password, iv: Array(repeating: 7, count: 16))
    }

    // MARK: - Parsing

    /// The expectations were checked against `rclone config dump` (rclone 1.75): goconfig strips backticks and triple
    /// quotes, keeps plain quotes, has no inline comments, and merges a section that appears twice.
    func testParsesTheFileTheWayRcloneDoes() throws {
        let text = """
        \u{FEFF}# Comentario
        ; otro comentario
        stray = fuera de sección
        [nube]
        type = webdav
        url = `https://x.example/dav # no es comentario`
        user = "con comillas"
        vendor = 'simples'
        bearer_token = \"\"\"triple\"\"\"
        pass = abc # sigue siendo valor
          spaced   =   valor con espacios
        empty =

        [con espacio]
        type=sftp
        host=h
        host=h2
        [nube]
        extra = 1
        """
        let remotes = try RcloneConfig.parse(text)
        XCTAssertEqual(remotes.map(\.name), ["nube", "con espacio"])
        let nube = remotes[0]
        XCTAssertEqual(nube.type, "webdav")
        XCTAssertEqual(nube.values["url"], "https://x.example/dav # no es comentario")
        XCTAssertEqual(nube.values["user"], "\"con comillas\"")
        XCTAssertEqual(nube.values["vendor"], "'simples'")
        XCTAssertEqual(nube.values["bearer_token"], "triple")
        XCTAssertEqual(nube.values["pass"], "abc # sigue siendo valor")
        XCTAssertEqual(nube.values["spaced"], "valor con espacios")
        XCTAssertEqual(nube.values["empty"], "")
        XCTAssertNil(nube["empty"], "Un valor vacío cuenta como ausente")
        XCTAssertEqual(nube.values["extra"], "1", "La sección repetida se une a la primera")
        XCTAssertNil(nube.values["stray"])
        XCTAssertEqual(remotes[1].values["host"], "h2", "La última clave repetida gana")
    }

    func testRefusesAnEncryptedOrEmptyFileWithAClearReason() {
        let encrypted = "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nXJlYWxseSBlbmNyeXB0ZWQ=\n"
        XCTAssertThrowsError(try RcloneConfig.parse(encrypted)) { error in
            XCTAssertEqual(error as? RcloneConfig.Failure, .encrypted)
            XCTAssertTrue(error.localizedDescription.contains("cifrado"))
        }
        XCTAssertThrowsError(try RcloneConfig.parse("# nada\n")) { XCTAssertEqual($0 as? RcloneConfig.Failure, .empty) }
    }

    // MARK: - Obscured passwords

    /// Written by `rclone obscure` (1.75.1), each with its own random IV.
    func testRevealsWhatRcloneObscured() throws {
        let vectors = [
            ("", "sI2KnuF7uc_1uV5pVJE8mQ"),
            ("a", "FtXlLtqxsBUZlaV7scUiSvg"),
            ("potato", "vOx9ao2ob5xzFR6kiQRSYFcak_AHsg"),
            ("contraseña ñ €", "YOH4cQ7r9T3b0bzlKs00j4pIm_ra7UbYnrEGG3LAFir4Hw"),
            ("this is a much longer password with 50 characters!",
             "heV764KdXEPI9T1JgqC_BnErq4VByQksm6bO0DWgpr_SyrXw9HCs76DEWKl1sPEmsDm9Fn1MYANNZesj61bw5pMI"),
        ]
        for (password, obscured) in vectors { XCTAssertEqual(try RcloneObscure.reveal(obscured), password) }
    }

    /// rclone's algorithm done again here with CommonCrypto's own CTR mode, independent of `AESModes`: the obscured
    /// text is base64url, unpadded, of the IV followed by AES-256-CTR of the password under the fixed key.
    func testObscuresLikeAnIndependentAESCTR() throws {
        let iv: [UInt8] = (0..<16).map { UInt8($0 * 17 & 0xFF) }
        for password in ["", "x", "dieciséis bytes!", "una contraseña bastante más larga que un bloque"] {
            let plain = [UInt8](password.utf8)
            var cryptor: CCCryptorRef?
            XCTAssertEqual(CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                                   iv, RcloneObscure.key, RcloneObscure.key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor), CCCryptorStatus(kCCSuccess))
            var cipher = [UInt8](repeating: 0, count: plain.count)
            var moved = 0
            if !plain.isEmpty { XCTAssertEqual(CCCryptorUpdate(cryptor, plain, plain.count, &cipher, cipher.count, &moved), CCCryptorStatus(kCCSuccess)) }
            CCCryptorRelease(cryptor)
            let expected = Data(iv + cipher).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            XCTAssertEqual(try RcloneObscure.obscure(password, iv: iv), expected)
            XCTAssertEqual(try RcloneObscure.reveal(expected), password)
        }
    }

    func testAValueThatIsNotObscuredIsRefused() {
        // Looks like an obscured value, but `*` is not base64url: rclone itself fails on it.
        for bogus in ["YmJiYmJiYmJiYmJiYmJiYp*gcEWbAw", "corta", "c2VjcmV0", "sI2KnuF7uc_1uV5pVJE8mQ=="] {
            XCTAssertThrowsError(try RcloneObscure.reveal(bogus), bogus) { XCTAssertEqual($0 as? RcloneObscure.Failure, .notObscured) }
        }
    }

    // MARK: - Mapping

    func testWebDAVRemotes() {
        let nextcloud = RcloneImport.map(remote("nc", ["type": "webdav", "url": "https://nube.example/remote.php/dav/files/ana", "vendor": "nextcloud", "user": "ana", "pass": obscured("s3creto")]))
        XCTAssertEqual(nextcloud.outcome, .ready(.webdav(server: "https://nube.example/remote.php/dav/files/ana", user: "ana", password: "s3creto", auth: .basic, flavor: "nextcloud")))
        let token = RcloneImport.map(remote("tok", ["type": "webdav", "url": "https://ocis.example/dav", "vendor": "infinitescale", "bearer_token": "eyJ"]))
        XCTAssertEqual(token.outcome, .ready(.webdav(server: "https://ocis.example/dav", user: "", password: "eyJ", auth: .bearer, flavor: nil)))
        XCTAssertFalse(token.notes.isEmpty, "Avisa de que el token no se renueva")
        for values in [["type": "webdav", "url": "https://sp.example", "vendor": "sharepoint", "user": "u", "pass": obscured("p")],
                       ["type": "webdav", "url": "https://x.example", "user": "u"],
                       ["type": "webdav", "url": "https://x.example", "bearer_token_command": "get-token"],
                       ["type": "webdav", "user": "u", "pass": obscured("p")],
                       ["type": "webdav", "url": "https://x.example", "user": "u", "pass": "no-ofuscada"]] {
            guard case .skipped(let reason) = RcloneImport.map(remote("x", values)).outcome else { return XCTFail("\(values) debería quedar fuera") }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testFTPRemotesKeepRclonesPortAndTLS() {
        let implicit = RcloneImport.map(remote("f", ["type": "ftp", "host": "ftp.example", "user": "ana", "pass": obscured("p"), "tls": "true"]))
        XCTAssertEqual(implicit.outcome, .ready(.ftp(server: "ftps://ftp.example:21", user: "ana", password: "p")))
        let explicit = RcloneImport.map(remote("f", ["type": "ftp", "host": "ftp.example", "port": "2121", "user": "ana", "explicit_tls": "true"]))
        XCTAssertEqual(explicit.outcome, .ready(.ftp(server: "ftpes://ftp.example:2121", user: "ana", password: "")))
        let plain = RcloneImport.map(remote("f", ["type": "ftp", "host": "::1"]))
        XCTAssertEqual(plain.signIn, .ftp(server: "ftp://[::1]:21", user: NSUserName(), password: ""), "Sin usuario, el del Mac, como hace rclone")
        if case .skipped = RcloneImport.map(remote("f", ["type": "ftp", "host": "h", "tls": "true", "explicit_tls": "true"])).outcome {} else { XCTFail("Las dos formas de TLS a la vez no valen") }
    }

    func testSFTPRemotesWithPasswordKeysAndPinnedHostKeys() {
        let blob = Data("ssh-ed25519 blob".utf8)
        let pem = RcloneImport.map(remote("s", ["type": "sftp", "host": "nas", "port": "2222", "user": "ana", "key_pem": "-----BEGIN-----\\nabc\\n-----END-----",
                                                "key_file_pass": obscured("frase"), "host_keys": "ssh-ed25519 \(blob.base64EncodedString()), ssh-rsa !!"]))
        XCTAssertEqual(pem.outcome, .ready(.sftp(server: "sftp://nas:2222", user: "ana", password: "", key: SFTPKeyMaterial(key: "-----BEGIN-----\nabc\n-----END-----", passphrase: "frase"), hostKeys: [blob])))

        let readable = RcloneImport.map(remote("s", ["type": "sftp", "host": "nas", "user": "ana", "key_file": "~/.ssh/id_ed25519"]), readFile: { $0 == "~/.ssh/id_ed25519" ? "CLAVE" : nil })
        XCTAssertEqual(readable.signIn, .sftp(server: "sftp://nas", user: "ana", password: "", key: SFTPKeyMaterial(key: "CLAVE", passphrase: ""), hostKeys: []))

        let sandboxed = RcloneImport.map(remote("s", ["type": "sftp", "host": "nas", "user": "ana", "key_file": "/k", "key_file_pass": obscured("f")]))
        guard case .needsFile(let pending) = sandboxed.outcome else { return XCTFail("Sin poder leer la clave, la pide") }
        XCTAssertEqual(pending.path, "/k")
        XCTAssertEqual(RcloneImport.resolve(pending, with: "LEIDA"),
                       .ready(.sftp(server: "sftp://nas", user: "ana", password: "", key: SFTPKeyMaterial(key: "LEIDA", passphrase: "f"), hostKeys: [])))

        XCTAssertEqual(RcloneImport.map(remote("s", ["type": "sftp", "host": "nas", "user": "ana", "pass": obscured("pw")])).signIn,
                       .sftp(server: "sftp://nas", user: "ana", password: "pw", key: nil, hostKeys: []))
        if case .skipped = RcloneImport.map(remote("s", ["type": "sftp", "host": "nas", "key_use_agent": "true"])).outcome {} else { XCTFail("Solo con agente no se puede") }
    }

    func testS3RemotesFindTheirService() {
        func form(_ values: [String: String]) -> S3SignIn? {
            if case .s3(let form) = RcloneImport.map(remote("b", values.merging(["type": "s3", "access_key_id": "AK", "secret_access_key": "SK"]) { a, _ in a })).signIn { return form }
            return nil
        }
        let aws = form(["provider": "AWS", "region": "eu-west-3"])
        XCTAssertEqual(aws?.service, .aws); XCTAssertEqual(aws?.region, "eu-west-3"); XCTAssertEqual(aws?.accessKey, "AK"); XCTAssertEqual(aws?.secretKey, "SK")
        let r2 = form(["provider": "Cloudflare", "endpoint": "https://abc123.r2.cloudflarestorage.com"])
        XCTAssertEqual(r2?.service, .cloudflare); XCTAssertEqual(r2?.accountID, "abc123")
        let wasabi = form(["provider": "Wasabi", "endpoint": "s3.eu-central-2.wasabisys.com"])
        XCTAssertEqual(wasabi?.service, .wasabi); XCTAssertEqual(wasabi?.region, "eu-central-2")
        let b2 = form(["provider": "Other", "endpoint": "s3.us-west-004.backblazeb2.com"])
        XCTAssertEqual(b2?.service, .backblaze); XCTAssertEqual(b2?.region, "us-west-004")
        let minio = form(["provider": "Minio", "endpoint": "http://192.168.1.10:9000", "force_path_style": "false"])
        XCTAssertEqual(minio?.service, .custom); XCTAssertEqual(minio?.endpoint, "http://192.168.1.10:9000"); XCTAssertEqual(minio?.addressing, .virtual)
        let moved = form(["provider": "AWS", "region": "us-east-1", "endpoint": "https://s3.example.internal"])
        XCTAssertEqual(moved?.service, .custom, "Un servicio conocido en otra dirección se trata como compatible")
        if case .skipped = RcloneImport.map(remote("b", ["type": "s3", "provider": "Ceph", "access_key_id": "a", "secret_access_key": "s"])).outcome {} else { XCTFail("Sin endpoint no hay a dónde conectar") }
    }

    func testS3WithEnvAuthTakesTheKeysOfItsAWSProfile() {
        let values = ["type": "s3", "provider": "AWS", "env_auth": "true", "profile": "trabajo", "region": "eu-south-2"]
        let credentials = "[default]\naws_access_key_id = D\naws_secret_access_key = DS\n[trabajo]\naws_access_key_id = T\naws_secret_access_key = TS\nregion = us-east-2\n"
        let direct = RcloneImport.map(remote("b", values), readFile: { $0 == "~/.aws/credentials" ? credentials : nil })
        guard case .s3(let form)? = direct.signIn else { return XCTFail("Con el archivo legible, queda lista") }
        XCTAssertEqual(form.accessKey, "T"); XCTAssertEqual(form.secretKey, "TS"); XCTAssertEqual(form.region, "eu-south-2")
        let sandboxed = RcloneImport.map(remote("b", values))
        guard case .needsFile(let pending) = sandboxed.outcome else { return XCTFail("Bajo la sandbox, pide el archivo") }
        XCTAssertEqual(RcloneImport.resolve(pending, with: credentials), direct.outcome)
        guard case .skipped = RcloneImport.resolve(pending, with: "[otro]\naws_access_key_id = x\n") else { return XCTFail("Un archivo sin el perfil no vale") }
    }

    func testAzureRemotes() {
        XCTAssertEqual(RcloneImport.map(remote("a", ["type": "azureblob", "account": "cuenta", "key": "a2V5"])).signIn,
                       .azure(AzureSignIn(accountName: "cuenta", auth: .sharedKey, secret: "a2V5")))
        XCTAssertEqual(RcloneImport.map(remote("a", ["type": "azureblob", "sas_url": "https://cuenta.blob.core.windows.net/fotos?sv=2024&sig=abc"])).signIn,
                       .azure(AzureSignIn(accountName: "cuenta", auth: .sas, secret: "sv=2024&sig=abc", container: "fotos")))
        for values in [["type": "azureblob", "account": "c", "use_msi": "true"], ["type": "azureblob", "use_emulator": "true"],
                       ["type": "azureblob", "connection_string": "x"], ["type": "azureblob", "sas_url": "https://c.blob.core.windows.net/x?sv=1"]] {
            if case .skipped = RcloneImport.map(remote("a", values)).outcome {} else { XCTFail("\(values) debería quedar fuera") }
        }
    }

    /// rclone's OAuth tokens are bound to rclone's own client id: they are never carried over, in any field.
    func testOAuthRemotesAskForAnICloudySignInAndNeverCarryTheirToken() {
        let token = #"{"access_token":"ya29.SECRETO","token_type":"Bearer","refresh_token":"1//REFRESCO","expiry":"2026-12-01T10:00:00Z"}"#
        let cases: [(String, Cloud)] = [("drive", .google), ("onedrive", .microsoft), ("dropbox", .dropbox), ("box", .box), ("pcloud", .pcloud)]
        for (type, cloud) in cases {
            let item = RcloneImport.map(remote(type, ["type": type, "token": token, "client_id": "rclone-id", "team_drive": "0AB", "drive_type": "business"]))
            XCTAssertEqual(item.outcome, .signIn(cloud), type)
            XCTAssertNil(item.signIn, "Nada que conectar sin el inicio de sesión de iCloudy")
            XCTAssertFalse(item.selectedByDefault)
            let everything = String(describing: item)
            XCTAssertFalse(everything.contains("SECRETO") || everything.contains("REFRESCO") || everything.contains("rclone-id"), type)
        }
    }

    func testUnsupportedRemotesAreSkippedWithAReason() {
        let remotes = [remote("base", ["type": "sftp", "host": "h", "pass": obscured("p")]),
                       remote("secreto", ["type": "crypt", "remote": "base:cifrado", "password": obscured("x")]),
                       remote("todo", ["type": "union", "upstreams": "a: b:"]),
                       remote("m", ["type": "mega", "user": "a@b.c", "pass": obscured("x")]),
                       remote("l", ["type": "local"]),
                       remote("raro", ["type": "quatrix"]),
                       remote("nada", [:])]
        let items = RcloneImport.plan(remotes)
        XCTAssertNotNil(items[0].signIn)
        for item in items.dropFirst() {
            guard case .skipped(let reason) = item.outcome else { return XCTFail("\(item.name) debería quedar fuera") }
            XCTAssertFalse(reason.isEmpty, item.name)
        }
        guard case .skipped(let crypt) = items[1].outcome else { return XCTFail() }
        XCTAssertTrue(crypt.contains("base"), "Dice qué remoto envuelve")
        guard case .skipped(let unknown) = items[5].outcome else { return XCTFail() }
        XCTAssertTrue(unknown.contains("quatrix"))
    }

    // MARK: - Accounts

    func testARemoteAlreadyConnectedIsFlaggedAndNotTickedByDefault() throws {
        let signIn = RcloneSignIn.ftp(server: "ftp://ftp.example:21", user: "ana", password: "p")
        let id = try RcloneImport.offlineAccountID(signIn, existing: [])
        let existing = Account(id: id, cloud: .ftp, name: "ftp.example", email: "ana@ftp.example", clientID: "", clientSecret: nil)
        let items = RcloneImport.plan([remote("f", ["type": "ftp", "host": "ftp.example", "user": "ana", "pass": obscured("p")]),
                                       remote("g", ["type": "ftp", "host": "otro.example", "user": "ana"])], existing: [existing])
        XCTAssertEqual(items[0].existingAccountID, id)
        XCTAssertFalse(items[0].selectedByDefault)
        XCTAssertTrue(items[1].selectedByDefault)
    }

    func testOfflineAccountsMatchWhatTheSignInWouldStore() async throws {
        let webdav = try await RcloneImport.offlineAccount(.webdav(server: "https://nube.example/dav/", user: "ana", password: "pw", auth: .basic, flavor: "nextcloud"), existing: [])
        XCTAssertEqual(webdav.0.id, "webdav:nube.example/dav#ana")
        XCTAssertEqual(webdav.0.flavor, "nextcloud")
        XCTAssertEqual(webdav.1.accessToken, Data("ana:pw".utf8).base64EncodedString())
        let s3 = try await RcloneImport.offlineAccount(.s3(S3SignIn(service: .aws, region: "eu-west-1", accessKey: "AK", secretKey: "SK")), existing: [])
        XCTAssertEqual(s3.0.id, "s3:s3.eu-west-1.amazonaws.com/#AK")
        XCTAssertEqual(s3.1.secret, "SK")
        do {
            _ = try await RcloneImport.offlineAccount(.sftp(server: "sftp://nas", user: "ana", password: "pw", key: nil, hostKeys: []), existing: [])
            XCTFail("Sin clave del servidor fijada no se guarda sin conectar")
        } catch {}
        let pin = Data("blob".utf8)
        let sftp = try await RcloneImport.offlineAccount(.sftp(server: "sftp://nas", user: "ana", password: "pw", key: nil, hostKeys: [pin]), existing: [])
        XCTAssertEqual(sftp.1.hostKey, pin.base64EncodedString())
        XCTAssertEqual(sftp.0.options["hostKeyFingerprint"], SSHHostKey.fingerprint(pin))
    }

    func testImportingUncheckedStoresTheAccountsAndTheirSecretsThroughTheDirectory() async throws {
        let model = AppModel()
        let host = "ftp-\(UUID().uuidString.prefix(8)).example"
        let items = RcloneImport.plan([remote("f", ["type": "ftp", "host": host, "user": "ana", "pass": obscured("clave")]),
                                       remote("d", ["type": "drive", "token": "{}"]),
                                       // Port 1 on this Mac refuses at once, without waiting on the network.
                                       remote("s", ["type": "sftp", "host": "127.0.0.1", "port": "1", "user": "ana", "pass": obscured("x")])])
        // The SFTP remote has no pinned key: even unchecked it must connect, and the refused trust stops it alone.
        // Plain FTP to a server outside the network is not imported without the acceptance the form asks for.
        let refused = await model.importRclone(items.filter { $0.name == "f" }, verify: false, trust: { _ in false })
        XCTAssertEqual(refused.added, [])
        XCTAssertNotNil(refused.failed["f"])
        XCTAssertFalse(model.accounts.contains { $0.serverURL?.contains(host) == true })
        XCTAssertEqual(items.first { $0.name == "f" }?.signIn?.sendsInTheClearOverInternet, true)
        let result = await model.importRclone(items.filter { $0.name != "d" }, verify: false, allowPlaintextFTP: true, trust: { _ in false })
        XCTAssertEqual(result.added, ["f"])
        XCTAssertEqual(result.unverified, ["f"])
        XCTAssertNotNil(result.failed["s"])
        let account = try XCTUnwrap(model.accounts.first { $0.cloud == .ftp && $0.serverURL?.contains(host) == true })
        XCTAssertEqual(model.directory.keychain.readCredential(account.id)?.accessToken, Data("ana:clave".utf8).base64EncodedString())
        XCTAssertFalse(model.accounts.contains { $0.cloud == .google }, "Un remoto OAuth nunca se convierte en cuenta por sí solo")
    }
}
