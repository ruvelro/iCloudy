import Foundation

@MainActor
struct FTPAuthentication {
    var session: URLSession = .shared

    /// What a sign-in connects to, checked before any connection: host, port, security, user and password, and the
    /// address stored for the account.
    struct Prepared {
        var host: String
        var port: UInt16
        var security: FTPSession.Security
        var path: String
        var username: String
        var password: String
        var base: String
    }

    /// `allowPlaintextOverInternet` is the person saying, in the form, that they know what plain FTP to a server
    /// outside their network means. WebDAV, S3 and Azure refuse `http://` out there; FTP is still the only door of
    /// many hostings, so it is not refused, but it is never the result of leaving a field as it was.
    static func prepare(server: String, username: String, password: String, allowPlaintextOverInternet: Bool = false) throws -> Prepared {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "ftp://" + trimmed
        guard var components = URLComponents(string: withScheme), let host = components.host, !host.isEmpty,
              ["ftp", "ftps", "ftpes"].contains((components.scheme ?? "").lowercased()) else {
            throw CloudError.message(L("Escribe una dirección válida, por ejemplo ftp://servidor.ejemplo.com/carpeta"))
        }
        let (username, password) = LoginAddress.credentials(embeddedIn: &components, username: username, password: password)
        guard !username.isEmpty else { throw CloudError.message(L("Introduce el usuario del servidor.")) }
        components.query = nil; components.fragment = nil
        if components.path.hasSuffix("/"), components.path.count > 1 { components.path = String(components.path.dropLast()) }
        let security = FTPProvider.ftpSecurity(scheme: components.scheme)
        if security == .none, !allowPlaintextOverInternet, !LoginAddress.isLocalNetwork(host) {
            throw CloudError.message(L("«\(host)» está fuera de tu red local y FTP sin cifrar enviaría tu contraseña y tus archivos a la vista de cualquiera en el camino. Elige FTPS o, si el servidor no lo admite, marca que aceptas conectar sin cifrar."))
        }
        guard let port = UInt16(exactly: components.port ?? (security == .implicitTLS ? 990 : 21)), port > 0 else {
            throw CloudError.message(L("El puerto FTP debe estar entre 1 y 65535."))
        }
        guard let base = components.url?.absoluteString else {
            throw CloudError.message(L("Escribe una dirección válida, por ejemplo ftp://servidor.ejemplo.com/carpeta"))
        }
        return Prepared(host: host, port: port, security: security, path: components.path, username: username, password: password, base: base)
    }

    /// The account and credential a sign-in stores once the server has accepted `prepared`.
    static func account(_ prepared: Prepared) -> (Account, Credential) {
        let account = Account(id: "ftp:" + prepared.host + ":" + String(prepared.port) + prepared.path + "#" + prepared.username, cloud: .ftp,
                              name: prepared.host, email: prepared.username + "@" + prepared.host, clientID: "", clientSecret: nil, serverURL: prepared.base)
        return (account, Credential(accessToken: Data("\(prepared.username):\(prepared.password)".utf8).base64EncodedString(),
                                    refreshToken: "", expires: .distantFuture))
    }

    /// `allowPlaintextOverInternet` as in `prepare`, which refuses before anything is sent.
    func signInFTP(server: String, username: String, password: String, allowPlaintextOverInternet: Bool = false) async throws -> (Account, Credential) {
        let prepared = try Self.prepare(server: server, username: username, password: password, allowPlaintextOverInternet: allowPlaintextOverInternet)
        let session = FTPSession(host: prepared.host, port: prepared.port, user: prepared.username, password: prepared.password, security: prepared.security)
        do {
            try await session.connect()
            // PWD proves the session is usable, not just that the socket opened.
            _ = try await session.require("PWD", L("El servidor no respondió al comprobar la sesión."))
        } catch {
            await session.close()
            throw error
        }
        await session.close()
        return Self.account(prepared)
    }
}
