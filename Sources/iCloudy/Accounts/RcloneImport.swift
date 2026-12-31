import Foundation

/// The sign-in an rclone remote turns into, with the same fields the connection forms collect. Nothing here has been
/// sent anywhere or stored: the import sheet shows it, and the person decides.
enum RcloneSignIn: Equatable {
    case webdav(server: String, user: String, password: String, auth: WebDAVAuth, flavor: String?)
    case ftp(server: String, user: String, password: String)
    /// `hostKeys` are the keys the remote pins (`host_keys`), as SSH wire blobs: a server showing one of them is
    /// trusted without asking, and they let the account be stored without connecting.
    case sftp(server: String, user: String, password: String, key: SFTPKeyMaterial?, hostKeys: [Data])
    case s3(S3SignIn)
    case azure(AzureSignIn)

    var cloud: Cloud {
        switch self {
        case .webdav: return .webdav
        case .ftp: return .ftp
        case .sftp: return .sftp
        case .s3: return .s3
        case .azure: return .azure
        }
    }
    /// Plain FTP to a server outside the local network: the password and the files would travel in the clear, so it
    /// takes the same explicit acceptance as in the FTP form.
    var sendsInTheClearOverInternet: Bool {
        guard case .ftp(let server, _, _) = self, let components = URLComponents(string: server), let host = components.host else { return false }
        return components.scheme?.lowercased() == "ftp" && !LoginAddress.isLocalNetwork(host)
    }
    /// Where it connects, for the review sheet. Never a secret.
    var summary: String {
        switch self {
        case .webdav(let server, let user, _, let auth, let flavor):
            return [server, auth == .bearer ? L("token") : user, flavor == "nextcloud" ? "Nextcloud" : nil].compactMap { $0 }.joined(separator: " · ")
        case .ftp(let server, let user, _): return server + " · " + user
        case .sftp(let server, let user, _, let key, _): return server + " · " + user + (key == nil ? "" : " · " + L("clave SSH"))
        case .s3(let form):
            return [form.service.title, form.service.typesEndpoint ? form.endpoint : (form.region.isEmpty ? nil : form.region)].compactMap { $0 }.joined(separator: " · ")
        case .azure(let form): return [form.accountName, form.container.isEmpty ? nil : form.container].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// One remote of the file and what the import would make of it.
struct RcloneImportItem: Identifiable, Equatable {
    enum Outcome: Equatable {
        /// Can be connected as it is.
        case ready(RcloneSignIn)
        /// Needs a file the sandbox cannot read unless the person picks it: an SSH key or the AWS credentials file.
        case needsFile(Pending)
        /// An OAuth provider: rclone's tokens belong to rclone's own client id and are never reused. iCloudy's own
        /// sign-in is offered instead.
        case signIn(Cloud)
        case skipped(String)
    }
    enum Pending: Equatable {
        /// `base` is the SFTP sign-in without its key; the passphrase is already revealed.
        case sshKey(base: RcloneSignIn, path: String, passphrase: String)
        case awsProfile(base: S3SignIn, profile: String)
        var path: String {
            switch self {
            case .sshKey(_, let path, _): return path
            case .awsProfile: return "~/.aws/credentials"
            }
        }
    }

    let name: String
    let type: String
    var outcome: Outcome
    /// What the person should know: options iCloudy ignores, what will be asked, what is already connected.
    var notes: [String] = []
    /// The id of an account this remote would land on that already exists. Importing it replaces its credential.
    var existingAccountID: String?
    var id: String { name }

    var signIn: RcloneSignIn? { if case .ready(let signIn) = outcome { return signIn } else { return nil } }
    /// Ready and not a copy of something already connected: what the sheet ticks by default.
    var selectedByDefault: Bool { signIn != nil && existingAccountID == nil }
}

/// rclone remotes mapped onto iCloudy's providers. Pure: reading files goes through `readFile`, which the app gives
/// the file system (and the sandbox may refuse) and the tests a dictionary.
@MainActor
enum RcloneImport {
    /// rclone's OAuth backends and the provider iCloudy signs in to instead.
    static let oauthClouds: [String: Cloud] = ["drive": .google, "onedrive": .microsoft, "dropbox": .dropbox, "box": .box, "pcloud": .pcloud]

    static func plan(_ remotes: [RcloneRemote], existing: [Account] = [], readFile: (String) -> String? = { _ in nil }) -> [RcloneImportItem] {
        let byName = Dictionary(remotes.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })
        return remotes.map { remote in
            var item = map(remote, remotes: byName, readFile: readFile)
            item.existingAccountID = existingID(for: item, existing: existing)
            if item.existingAccountID != nil { item.notes.append(L("Ya está conectada en iCloudy: importarla sustituye su contraseña.")) }
            return item
        }
    }

    /// The account an item would become, when it is already in `existing`.
    static func existingID(for item: RcloneImportItem, existing: [Account]) -> String? {
        guard let signIn = item.signIn, let id = try? offlineAccountID(signIn, existing: existing) else { return nil }
        return existing.contains { $0.id == id } ? id : nil
    }

    // MARK: Mapping

    static func map(_ remote: RcloneRemote, remotes: [String: RcloneRemote] = [:], readFile: (String) -> String? = { _ in nil }) -> RcloneImportItem {
        var item = RcloneImportItem(name: remote.name, type: remote.type, outcome: .skipped(""))
        do {
            switch remote.type {
            case "webdav": item.outcome = try webdav(remote, notes: &item.notes)
            case "ftp": item.outcome = try ftp(remote, notes: &item.notes)
            case "sftp": item.outcome = try sftp(remote, notes: &item.notes, readFile: readFile)
            case "s3": item.outcome = try s3(remote, notes: &item.notes, readFile: readFile)
            case "azureblob": item.outcome = try azure(remote, notes: &item.notes)
            case let type where oauthClouds[type] != nil:
                let cloud = oauthClouds[type]!
                item.outcome = .signIn(cloud)
                item.notes.append(L("Sus tokens son del cliente de rclone y no se reutilizan: inicia sesión con iCloudy."))
                if type == "drive", remote["team_drive"] != nil {
                    item.notes.append(L("rclone abre una unidad compartida: añádela después desde «Unidad compartida o biblioteca»."))
                }
                if type == "onedrive", ["business", "documentLibrary"].contains(remote["drive_type"] ?? "") {
                    item.notes.append(L("Es una cuenta de empresa o una biblioteca de SharePoint: inicia sesión con esa cuenta de Microsoft."))
                }
            default:
                item.outcome = .skipped(skipReason(remote, remotes: remotes))
            }
        } catch {
            item.outcome = .skipped(error.localizedDescription)
        }
        return item
    }

    /// Why a remote is left out, in a sentence that says what to do instead where there is something to do.
    static func skipReason(_ remote: RcloneRemote, remotes: [String: RcloneRemote]) -> String {
        switch remote.type {
        case "crypt":
            let wrapped = (remote["remote"] ?? "").split(separator: ":").first.map(String.init) ?? ""
            let inner = remotes[wrapped].map { " " + L("Envuelve «\($0.name)» (\($0.type)), que se importa por su cuenta.") } ?? ""
            return L("Es el cifrado propio de rclone, que iCloudy no lee: sus archivos se verían cifrados. Las bóvedas de iCloudy usan el formato de Cryptomator.") + inner
        case "union", "combine", "alias", "chunker", "hasher", "compress", "cache":
            return L("Combina o transforma otros remotos; iCloudy importa los remotos de debajo, no la combinación.")
        case "mega":
            return L("Mega tiene su propio inicio de sesión, con su cifrado y su verificación en dos pasos: conéctala desde «Añadir cuenta».")
        case "local":
            return L("Es una carpeta de este Mac: conéctala como volumen desde «Añadir cuenta».")
        case "smb":
            return L("Monta el recurso en el Finder (⌘K) y conéctalo como volumen desde «Añadir cuenta».")
        case "b2":
            return L("Usa la API propia de Backblaze. Conecta el bucket como S3 (Backblaze B2) con una clave de aplicación.")
        case "":
            return L("El remoto no dice de qué tipo es.")
        default:
            return L("iCloudy no tiene un proveedor para el tipo «\(remote.type)».")
        }
    }

    /// An obscured option, revealed. A value rclone did not obscure stops the import of that remote, with the reason.
    static func revealed(_ remote: RcloneRemote, _ key: String) throws -> String {
        guard let value = remote[key] else { return "" }
        do { return try RcloneObscure.reveal(value) }
        catch { throw CloudError.message(L("«\(key)» no está ofuscada como la deja rclone.")) }
    }

    static func webdav(_ remote: RcloneRemote, notes: inout [String]) throws -> RcloneImportItem.Outcome {
        guard let url = remote["url"] else { return .skipped(L("No tiene dirección («url»).")) }
        let vendor = (remote["vendor"] ?? "other").lowercased()
        if vendor.hasPrefix("sharepoint") {
            return .skipped(L("SharePoint por WebDAV usa el inicio de sesión de Microsoft: conecta la biblioteca desde una cuenta de OneDrive."))
        }
        if remote["bearer_token_command"] != nil, remote["bearer_token"] == nil {
            return .skipped(L("Obtiene el token con un programa («bearer_token_command»), y iCloudy no ejecuta programas."))
        }
        if remote["headers"] != nil { notes.append(L("Las cabeceras propias («headers») no se importan.")) }
        if let token = remote["bearer_token"] {
            notes.append(L("Con token: iCloudy no lo renueva, y cuando caduque pedirá uno nuevo."))
            return .ready(.webdav(server: url, user: remote["user"] ?? "", password: token, auth: .bearer, flavor: vendor == "nextcloud" ? "nextcloud" : nil))
        }
        guard let user = remote["user"] else { return .skipped(L("No tiene usuario: iCloudy no se conecta a WebDAV de forma anónima.")) }
        let password = try revealed(remote, "pass")
        guard !password.isEmpty else { return .skipped(L("No tiene contraseña guardada («pass»); rclone la pediría al usarlo.")) }
        return .ready(.webdav(server: url, user: user, password: password, auth: .basic, flavor: vendor == "nextcloud" ? "nextcloud" : nil))
    }

    /// rclone uses the name of the user running it when a remote has none.
    static var defaultUser: String { NSUserName() }

    static func ftp(_ remote: RcloneRemote, notes: inout [String]) throws -> RcloneImportItem.Outcome {
        guard let host = remote["host"] else { return .skipped(L("No tiene servidor («host»).")) }
        guard !(remote.flag("tls") && remote.flag("explicit_tls")) else { return .skipped(L("Pide TLS implícito y explícito a la vez, y rclone tampoco lo acepta.")) }
        let scheme = remote.flag("tls") ? "ftps" : remote.flag("explicit_tls") ? "ftpes" : "ftp"
        // rclone's port is 21 unless set, even with implicit TLS; the address says it so iCloudy does not pick 990.
        let port = remote["port"] ?? "21"
        if remote.flag("no_check_certificate") { notes.append(L("rclone no comprobaba el certificado; iCloudy sí lo comprueba.")) }
        if scheme == "ftp" { notes.append(L("Sin cifrado: la contraseña viaja en claro.")) }
        return .ready(.ftp(server: scheme + "://" + bracketed(host) + ":" + port, user: remote["user"] ?? defaultUser, password: try revealed(remote, "pass")))
    }

    /// An IPv6 literal goes in brackets inside an address.
    static func bracketed(_ host: String) -> String { host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host }

    /// `host_keys`: comma-separated "algorithm base64" pairs, as in the middle of a known_hosts line.
    static func hostKeys(_ value: String?) -> [Data] {
        (value ?? "").split(separator: ",").compactMap { entry in
            let fields = entry.split(separator: " ", omittingEmptySubsequences: true)
            return fields.count >= 2 ? Data(base64Encoded: String(fields[1])) : nil
        }
    }

    static func sftp(_ remote: RcloneRemote, notes: inout [String], readFile: (String) -> String?) throws -> RcloneImportItem.Outcome {
        guard let host = remote["host"] else { return .skipped(L("No tiene servidor («host»).")) }
        let server = "sftp://" + bracketed(host) + (remote["port"].map { ":" + $0 } ?? "")
        let user = remote["user"] ?? defaultUser
        let password = try revealed(remote, "pass")
        let passphrase = try revealed(remote, "key_file_pass")
        let pins = hostKeys(remote["host_keys"])
        if remote["known_hosts_file"] != nil, pins.isEmpty {
            notes.append(L("La clave del servidor se comprueba al conectar, no con el archivo known_hosts de rclone."))
        }
        if remote.flag("key_use_agent") { notes.append(L("iCloudy no usa el agente SSH: hace falta la contraseña o el archivo de la clave.")) }
        if remote.flag("use_insecure_cipher") { notes.append(L("rclone permitía cifrados antiguos; iCloudy no.")) }
        if let pem = remote["key_pem"] {
            let key = SFTPKeyMaterial(key: pem.replacingOccurrences(of: "\\n", with: "\n"), passphrase: passphrase)
            return .ready(.sftp(server: server, user: user, password: password, key: key, hostKeys: pins))
        }
        let base = RcloneSignIn.sftp(server: server, user: user, password: password, key: nil, hostKeys: pins)
        if let path = remote["key_file"] {
            if let text = readFile(path) {
                return .ready(.sftp(server: server, user: user, password: password, key: SFTPKeyMaterial(key: text, passphrase: passphrase), hostKeys: pins))
            }
            return .needsFile(.sshKey(base: base, path: path, passphrase: passphrase))
        }
        guard !password.isEmpty else {
            return .skipped(remote.flag("key_use_agent") ? L("Solo entra con el agente SSH, que iCloudy no usa.")
                                                         : L("No tiene contraseña guardada ni clave; rclone la pediría al usarlo."))
        }
        return .ready(base)
    }

    static func s3(_ remote: RcloneRemote, notes: inout [String], readFile: (String) -> String?) throws -> RcloneImportItem.Outcome {
        var form = S3SignIn()
        let provider = (remote["provider"] ?? "Other").lowercased()
        let endpoint = remote["endpoint"].map { $0.contains("://") ? $0 : "https://" + $0 }
        let host = endpoint.flatMap { URLComponents(string: $0)?.host?.lowercased() } ?? ""
        let region = remote["region"] ?? ""
        switch provider {
        case "aws": form.service = .aws; form.region = region.isEmpty ? "us-east-1" : region
        case "wasabi":
            form.service = .wasabi
            // s3.<region>.wasabisys.com, and plain s3.wasabisys.com for us-east-1.
            let labels = host.split(separator: ".")
            form.region = !region.isEmpty ? region : labels.count == 4 && labels[0] == "s3" ? String(labels[1]) : "us-east-1"
        case "scaleway": form.service = .scaleway; form.region = region.isEmpty ? S3Service.scaleway.defaultRegion : region
        case "digitalocean":
            form.service = .digitalocean
            form.region = host.hasSuffix(".digitaloceanspaces.com") ? String(host.split(separator: ".")[0]) : region
        case "cloudflare":
            form.service = .cloudflare; form.region = "auto"
            if host.hasSuffix(".r2.cloudflarestorage.com") { form.accountID = String(host.split(separator: ".")[0]) }
        case "storj": form.service = .storj
        case "idrive": form.service = .idrive; form.endpoint = endpoint ?? ""; form.region = region
        default:
            if host.hasSuffix(".backblazeb2.com"), host.hasPrefix("s3.") {
                form.service = .backblaze; form.region = String(host.split(separator: ".")[1])
            } else {
                form.service = .custom; form.endpoint = endpoint ?? ""; form.region = region
            }
        }
        // A named service whose usual address is not the one rclone was given is spoken to at that address instead.
        if let endpoint, !form.service.typesEndpoint,
           (try? S3Authentication.endpoint(for: form, region: form.region.isEmpty ? form.service.defaultRegion : form.region))?.host?.lowercased() != host {
            form.service = .custom; form.endpoint = endpoint
        }
        if form.service.typesEndpoint, form.endpoint.isEmpty { return .skipped(L("No tiene dirección del servicio («endpoint»).")) }
        if let style = remote.values["force_path_style"] { form.addressing = ["1", "t", "true"].contains(style.lowercased()) ? .path : .virtual }
        form.sessionToken = remote["session_token"] ?? ""
        if let key = remote["access_key_id"], let secret = remote["secret_access_key"] {
            form.accessKey = key; form.secretKey = secret
            return .ready(.s3(form))
        }
        guard remote.flag("env_auth") else { return .skipped(L("No tiene clave de acceso ni usa las credenciales del entorno.")) }
        // env_auth reads the environment, the instance metadata or ~/.aws; of those, iCloudy can only read the file.
        let profile = remote["profile"] ?? "default"
        notes.append(L("Toma las claves del perfil «\(profile)» de ~/.aws/credentials; las variables de entorno y los roles de instancia no se importan."))
        if let text = remote["shared_credentials_file"].flatMap(readFile) ?? readFile("~/.aws/credentials"),
           let outcome = s3(form, profile: profile, credentials: text, notes: &notes) { return outcome }
        return .needsFile(.awsProfile(base: form, profile: profile))
    }

    /// The form with the keys of `profile`, or a reason it has none. Nil when the file does not name the profile.
    static func s3(_ form: S3SignIn, profile: String, credentials: String, notes: inout [String]) -> RcloneImportItem.Outcome? {
        guard let found = AWSProfiles.parse(credentials).first(where: { $0.name == profile }) else { return nil }
        guard found.hasKeys else { return .skipped(L("El perfil «\(profile)» no tiene claves: \(found.indirection ?? L("no hay clave de acceso"))")) }
        var filled = form
        let region = filled.region
        filled.adopt(found)
        // The region rclone was told wins over the profile's: it is the one the remote was working with.
        if !region.isEmpty { filled.region = region }
        return .ready(.s3(filled))
    }

    static func azure(_ remote: RcloneRemote, notes: inout [String]) throws -> RcloneImportItem.Outcome {
        if let sas = remote["sas_url"] {
            guard let components = URLComponents(string: sas), let host = components.host, let query = components.query, query.contains("sig=") else {
                return .skipped(L("La dirección SAS («sas_url») no es válida."))
            }
            var form = AzureSignIn(auth: .sas, secret: query)
            form.container = components.path.split(separator: "/").first.map(String.init) ?? ""
            if host.hasSuffix(".blob.core.windows.net") { form.accountName = String(host.split(separator: ".")[0]) }
            else { form.endpoint = (components.scheme ?? "https") + "://" + host + (components.port.map { ":" + String($0) } ?? "") }
            return .ready(.azure(form))
        }
        if remote.flag("use_emulator") { return .skipped(L("Usa el emulador local de Azure: conéctalo a mano con su dirección.")) }
        guard let account = remote["account"], let key = remote["key"] else {
            if remote["connection_string"] != nil { return .skipped(L("Usa una cadena de conexión: conecta la cuenta con su nombre y su clave.")) }
            return .skipped(L("Entra con Microsoft Entra ID, una identidad administrada o el entorno, que iCloudy no usa: conecta la cuenta con su clave o con un token SAS."))
        }
        var form = AzureSignIn(accountName: account, auth: .sharedKey, secret: key)
        if let endpoint = remote["endpoint"] { form.endpoint = endpoint }
        return .ready(.azure(form))
    }

    /// The item once the file it was waiting for has been read: the SSH key, or the AWS credentials.
    static func resolve(_ pending: RcloneImportItem.Pending, with text: String) -> RcloneImportItem.Outcome {
        switch pending {
        case .sshKey(.sftp(let server, let user, let password, _, let pins), _, let passphrase):
            return .ready(.sftp(server: server, user: user, password: password, key: SFTPKeyMaterial(key: text, passphrase: passphrase), hostKeys: pins))
        case .sshKey:
            return .needsFile(pending)
        case .awsProfile(let form, let profile):
            var notes: [String] = []
            return s3(form, profile: profile, credentials: text, notes: &notes)
                ?? .skipped(L("El archivo no tiene el perfil «\(profile)»."))
        }
    }

    // MARK: Accounts without connecting

    /// The id the account would have, worked out without connecting. For duplicates and for importing unchecked.
    static func offlineAccountID(_ signIn: RcloneSignIn, existing: [Account]) throws -> String {
        switch signIn {
        case .webdav(let server, let user, let password, let auth, _):
            return WebDAVAuthentication.account(try WebDAVAuthentication.prepare(server: server, username: user, password: password, auth: auth),
                                                auth: auth, existing: existing).0.id
        case .ftp(let server, let user, let password):
            // Only an id is worked out here: nothing connects and nothing is stored.
            return FTPAuthentication.account(try FTPAuthentication.prepare(server: server, username: user, password: password, allowPlaintextOverInternet: true)).0.id
        case .sftp(let server, let user, let password, let key, _):
            return SFTPAuthentication.account(try SFTPAuthentication.prepare(server: server, username: user, password: password, hasKey: key != nil),
                                              key: key, keyFingerprint: nil, hostKey: Data()).0.id
        case .s3(let form):
            return try offlineS3(form).0.id
        case .azure(let form):
            return try offlineAzure(form).0.id
        }
    }

    /// The account and credential exactly as the sign-in would store them, without the request that proves them.
    /// SFTP needs a pinned key for this: a session that cannot check the server's key is refused, so without
    /// `host_keys` the remote has to be connected.
    static func offlineAccount(_ signIn: RcloneSignIn, existing: [Account], allowPlaintextFTP: Bool = false) async throws -> (Account, Credential) {
        switch signIn {
        case .webdav(let server, let user, let password, let auth, let flavor):
            var (account, credential) = WebDAVAuthentication.account(try WebDAVAuthentication.prepare(server: server, username: user, password: password, auth: auth),
                                                                     auth: auth, existing: existing)
            if let flavor { account.options["flavor"] = flavor }
            return (account, credential)
        case .ftp(let server, let user, let password):
            return FTPAuthentication.account(try FTPAuthentication.prepare(server: server, username: user, password: password, allowPlaintextOverInternet: allowPlaintextFTP))
        case .sftp(let server, let user, let password, let key, let pins):
            guard let pin = pins.first else {
                throw CloudError.message(L("Hay que conectarse una vez para comprobar la clave del servidor SSH."))
            }
            let prepared = try SFTPAuthentication.prepare(server: server, username: user, password: password, hasKey: key != nil)
            let fingerprint = try await key?.open().fingerprint
            return SFTPAuthentication.account(prepared, key: key, keyFingerprint: fingerprint, hostKey: pin)
        case .s3(let form):
            return try offlineS3(form)
        case .azure(let form):
            return try offlineAzure(form)
        }
    }

    static func offlineS3(_ form: S3SignIn) throws -> (Account, Credential) {
        let accessKey = form.accessKey.trimmingCharacters(in: .whitespacesAndNewlines), secretKey = form.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessKey.isEmpty, !secretKey.isEmpty else { throw CloudError.message(L("Introduce el ID de clave de acceso y la clave secreta.")) }
        var region = form.region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if region.isEmpty { region = form.service.defaultRegion }
        let endpoint = try S3Authentication.endpoint(for: form, region: region)
        let token = form.sessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = S3Authentication.account(form.service, endpoint: endpoint, region: region, bucket: form.bucket, addressing: form.addressing, accessKey: accessKey)
        return (account, Credential(accessToken: accessKey, refreshToken: "", expires: token.isEmpty ? .distantFuture : (form.sessionExpires ?? .distantFuture),
                                    secret: secretKey, sessionToken: token.isEmpty ? nil : token))
    }

    static func offlineAzure(_ form: AzureSignIn) throws -> (Account, Credential) {
        let (name, endpoint) = try AzureAuthentication.endpoint(for: form)
        var secret = form.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if form.auth == .sas, secret.hasPrefix("?") { secret.removeFirst() }
        return (AzureAuthentication.account(form, name: name, endpoint: endpoint), Credential(accessToken: name, refreshToken: "", expires: .distantFuture, secret: secret))
    }
}

extension AppModel {
    /// What came of each remote the person chose: nil when it was added, or why it was not.
    struct RcloneImportResult: Equatable {
        var added: [String] = []
        var unverified: [String] = []
        var failed: [String: String] = [:]
    }

    /// Connects the chosen remotes one after another, through the same sign-in as the forms (or, when `verify` is
    /// off, by building the same account without connecting), and stores each through the directory, which puts the
    /// secret in the Keychain exactly as a manual sign-in does. A remote that fails leaves the others alone.
    /// `allowPlaintextFTP` is the same acceptance the FTP form asks for: without it, a remote with plain FTP to a server
    /// outside the local network is refused, with the reason.
    func importRclone(_ items: [RcloneImportItem], verify: Bool, allowPlaintextFTP: Bool = false,
                      trust: @escaping @Sendable (LoginPrompts.HostKeyQuestion) async -> Bool = { await LoginPrompts.shared.trust($0) }) async -> RcloneImportResult {
        var result = RcloneImportResult()
        var adopted: [Account.ID] = []
        for item in items {
            guard let signIn = item.signIn else { continue }
            do {
                let (account, credential): (Account, Credential)
                var checked = verify
                if case .sftp(_, _, _, _, let pins) = signIn, pins.isEmpty { checked = true }
                if checked { (account, credential) = try await connectedAccount(signIn, allowPlaintextFTP: allowPlaintextFTP, trust: trust) }
                else { (account, credential) = try await RcloneImport.offlineAccount(signIn, existing: accounts, allowPlaintextFTP: allowPlaintextFTP) }
                try directory.adopt(account, credential: credential)
                result.added.append(item.name); adopted.append(account.id)
                if !checked { result.unverified.append(item.name) }
            } catch is CancellationError {
                result.failed[item.name] = L("Cancelado.")
            } catch {
                result.failed[item.name] = error.localizedDescription
            }
        }
        if selectedAccountID == nil, let first = adopted.first { select(first) }
        return result
    }

    /// The sign-in of each provider, as its form runs it.
    private func connectedAccount(_ signIn: RcloneSignIn, allowPlaintextFTP: Bool, trust: @escaping @Sendable (LoginPrompts.HostKeyQuestion) async -> Bool) async throws -> (Account, Credential) {
        switch signIn {
        case .webdav(let server, let user, let password, let auth, let flavor):
            var (account, credential) = try await WebDAVAuthentication().signInWebDAV(server: server, username: user, password: password, auth: auth, existing: accounts)
            if let flavor { account.options["flavor"] = flavor }
            return (account, credential)
        case .ftp(let server, let user, let password):
            return try await FTPAuthentication().signInFTP(server: server, username: user, password: password, allowPlaintextOverInternet: allowPlaintextFTP)
        case .sftp(let server, let user, let password, let key, let pins):
            // A key rclone already pinned is trusted without asking; any other is shown to the person.
            let known = Set(pins.map(SSHHostKey.fingerprint))
            return try await SFTPAuthentication().signInSFTP(server: server, username: user, password: password, key: key,
                                                             trustHostKey: { question in known.contains(question.fingerprint) ? true : await trust(question) })
        case .s3(let form):
            return try await S3Authentication().signIn(form)
        case .azure(let form):
            return try await AzureAuthentication().signIn(form)
        }
    }
}
