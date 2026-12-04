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

    static func prepare(server: String, username: String, password: String) throws -> Prepared {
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

    func signInFTP(server: String, username: String, password: String) async throws -> (Account, Credential) {
        let prepared = try Self.prepare(server: server, username: username, password: password)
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
