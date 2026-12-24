import Foundation

/// FTP as a provider. Items are addressed by their absolute path on the server, like WebDAV, and "root" is the base
/// path of the account. The protocol offers no search, no sharing links, no recycle bin and no checksums, which the
/// capability table reflects so the interface never offers them.
@MainActor
final class FTPProvider: CloudSession, CloudProvider {
    var ftpSession: FTPSession?
    override func invalidate() {
        super.invalidate()
        if let ftpSession { Task { await ftpSession.close() } }
        ftpSession = nil
    }
}

extension FTPProvider {
    /// Host, port, base path and whether the connection is wrapped in TLS, taken from the account's stored address.
    struct FTPEndpoint {
        let host: String
        let port: UInt16
        let base: String
        let security: FTPSession.Security
    }
    static func ftpEndpoint(_ server: String) throws -> FTPEndpoint {
        guard let components = URLComponents(string: server), let host = components.host, !host.isEmpty else {
            throw CloudError.message(L("Esta cuenta FTP no tiene una dirección de servidor válida. Vuelve a conectarla."))
        }
        let security = Self.ftpSecurity(scheme: components.scheme)
        guard let port = UInt16(exactly: components.port ?? (security == .implicitTLS ? 990 : 21)), port > 0 else {
            throw CloudError.message(L("El puerto FTP debe estar entre 1 y 65535."))
        }
        var base = components.path
        if base.hasSuffix("/"), base.count > 1 { base = String(base.dropLast()) }
        return FTPEndpoint(host: host, port: port, base: base.isEmpty ? "/" : base, security: security)
    }
    /// `ftp://` in the clear, `ftps://` implicit TLS on 990, `ftpes://` explicit TLS on 21: the spellings FileZilla
    /// and curl use, so an address copied from either of them means the same thing here.
    static func ftpSecurity(scheme: String?) -> FTPSession.Security {
        switch (scheme ?? "ftp").lowercased() {
        case "ftps": return .implicitTLS
        case "ftpes": return .explicitTLS
        default: return .none
        }
    }

    /// The live control connection for this account, created on first use and reused afterwards.
    func ftp() async throws -> FTPSession {
        if let ftpSession { return ftpSession }
        guard let server = account.serverURL else {
            throw CloudError.message(L("Esta cuenta FTP no tiene una dirección de servidor válida. Vuelve a conectarla."))
        }
        let endpoint = try Self.ftpEndpoint(server)
        let secret = try await token()
        guard let decoded = Data(base64Encoded: secret), let pair = String(data: decoded, encoding: .utf8),
              let separator = pair.firstIndex(of: ":") else {
            expireSession()
            throw CloudError.sessionExpired(nil)
        }
        let session = FTPSession(host: endpoint.host, port: endpoint.port,
                                 user: String(pair[pair.startIndex..<separator]),
                                 password: String(pair[pair.index(after: separator)...]),
                                 security: endpoint.security, account: account.id)
        ftpSession = session
        return session
    }
    /// Maps iCloudy's "root" alias onto the account's base path.
    func ftpPath(_ id: String) throws -> String {
        guard let server = account.serverURL else { throw CloudError.message(L("Esta cuenta FTP no tiene una dirección de servidor válida. Vuelve a conectarla.")) }
        let base = try Self.ftpEndpoint(server).base
        guard id != "root" else { return base }
        return id.hasPrefix("/") ? id : base + "/" + id
    }

    func ftpList(parent: String, onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        let files = try await ftp().list(path: try ftpPath(parent))
        return Self.sorted(files)
    }
    func ftpCreateFolder(name: String, parent: String) async throws -> String {
        let path = FTPListing.join(try ftpPath(parent), name)
        try await ftp().require("MKD " + path, L("No se pudo crear la carpeta."))
        return path
    }
    func ftpRename(file: CloudFile, name: String) async throws {
        let parent = CloudSession.dropboxParent(file.id)
        try await ftpMove(file: file, toPath: FTPListing.join(parent.isEmpty ? "/" : parent, name))
    }
    func ftpMove(file: CloudFile, to destination: String) async throws {
        try await ftpMove(file: file, toPath: FTPListing.join(try ftpPath(destination), file.name))
    }
    private func ftpMove(file: CloudFile, toPath: String) async throws {
        let session = try await ftp()
        // RNTO onto a name that is taken replaces it without a word on most servers (vsftpd, ProFTPD, Pure-FTPd), and
        // FTP has no bin to take it back from. Renaming, moving and undoing either one all come through here.
        if toPath != file.id {
            let folder = CloudSession.dropboxParent(toPath)
            if try await session.list(path: folder.isEmpty ? "/" : folder).contains(where: { $0.id == toPath }) {
                throw CloudError.message(L("Ya existe un elemento con ese nombre en el destino."))
            }
        }
        try await session.rename(from: file.id, to: toPath)
    }
    /// FTP deletes for good, and an empty directory is a precondition for RMD, so folders are emptied depth first.
    func ftpDelete(file: CloudFile) async throws {
        // Deleting here is final and a deep folder is many round trips, so cancelling has to actually stop it.
        try Task.checkCancellation()
        let session = try await ftp()
        guard file.isFolder else {
            try await session.require("DELE " + file.id, L("No se pudo eliminar el archivo."))
            return
        }
        for child in try await session.list(path: file.id) { try await ftpDelete(file: child) }
        try await session.require("RMD " + file.id, L("No se pudo eliminar la carpeta."))
    }
    func ftpDownload(file: CloudFile, to destination: URL, maxBytes: Int64? = nil, progress: @escaping (Int64, Int64) -> Void) async throws {
        let total = file.size ?? 0
        // The session reports from its own actor; the callback only ever runs back here, on the main actor.
        let relay: @MainActor @Sendable (Int64) -> Void = { sent in progress(sent, total) }
        try await ftp().retrieve(path: file.id, to: destination, maxBytes: maxBytes) { sent in
            Task { @MainActor in relay(sent) }
        }
    }
    /// A plain STOR from start to finish: FTP has no session that survives a broken connection, so a retry starts over.
    /// It goes to a hidden name and is renamed at the end, so a dropped connection never leaves a truncated file
    /// under the real name.
    func ftpUpload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                   save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let total = cursor.total
        let path = try replacing ?? FTPListing.join(ftpPath(parent), name)
        let temporary = FTPListing.partialName(for: path)
        cursor.offset = 0; try save(cursor)
        let relay: @MainActor @Sendable (Int64) -> Void = { sent in progress(min(sent, total), total) }
        let session = try await ftp()
        do {
            try await session.store(local, to: temporary) { sent in
                Task { @MainActor in relay(sent) }
            }
        } catch let uncertain as FTPSession.OutcomeUncertain {
            // The bytes may all be there, under the hidden name; the real file is untouched either way.
            throw uncertain
        } catch {
            _ = try? await session.require("DELE " + temporary, "")
            throw error
        }
        do { try await session.rename(from: temporary, to: path) }
        catch where replacing != nil {
            // Some servers (IIS among them) refuse RNTO onto an existing file. The old one goes only now, when the
            // new one is complete.
            // It is set aside rather than deleted, and put back if the second rename fails as well: the file is never
            // left without either version under its name.
            let aside = FTPListing.partialName(for: path) + "-old"
            try await session.rename(from: path, to: aside)
            do { try await session.rename(from: temporary, to: path) }
            catch {
                _ = try? await session.rename(from: aside, to: path)
                _ = try? await session.require("DELE " + temporary, "")
                throw error
            }
            _ = try? await session.require("DELE " + aside, "")
        } catch {
            _ = try? await session.require("DELE " + temporary, "")
            throw error
        }
        cursor.offset = total; cursor.complete = true; try save(cursor); progress(total, total)
        // Nothing to compare against: the protocol reports no checksum for the stored file.
        return UploadReceipt(remoteID: path, verification: .unavailable)
    }
    /// Breadcrumbs come from the path, as with WebDAV and Dropbox.
    func ftpTrail(id: String) throws -> [CloudFile] {
        // The root has no crumbs of its own. Reading the alias as a path produced a phantom folder called "root",
        // which is where "Ir a la carpeta" landed for anything uploaded to the top of the account.
        guard id != "root" else { return [] }
        let base = try ftpPath("root")
        var relative = id
        if base != "/", relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
        let parts = relative.split(separator: "/").map(String.init)
        return parts.indices.map { index in
            let path = FTPListing.join(base, parts[0...index].joined(separator: "/"))
            return CloudFile(id: path, name: parts[index], mime: "application/vnd.google-apps.folder",
                             size: nil, modified: nil, webURL: nil, isFolder: true)
        }
    }
}

extension FTPProvider {
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        return try await ftpList(parent: parent, onPage: onPage)
    }

    func createFolder(name: String, parent: String) async throws -> String {
        return try await ftpCreateFolder(name: name, parent: parent)
    }

    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        // None of them fetches with a plain request; `download` branches before reaching here.
                    throw CloudError.message(L("Este proveedor no usa peticiones HTTP."))
    }

    func rename(file: CloudFile, name: String) async throws {
        try await ftpRename(file: file, name: name)
    }

    func move(file: CloudFile, to destination: String) async throws {
        try await ftpMove(file: file, to: destination); return
    }

    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        throw CloudError.message(L("FTP no puede copiar en el servidor. Descarga el archivo y vuelve a subirlo."))
    }

    func trash(file: CloudFile) async throws {
        try await ftpDelete(file: file); return
    }

    func publicLink(for file: CloudFile) async throws -> URL {
        throw CloudError.message(L("FTP no tiene enlaces públicos."))
    }

    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        // No search of its own: the tree is walked and names are matched here.
        try await walkSearch(term: term, cursor: cursor)
    }

    func folderTrail(id: String) async throws -> [CloudFile] {
        return try ftpTrail(id: id)
    }

    func storageQuota() async throws -> StorageQuota {
        throw CloudError.message(L("FTP no informa del espacio disponible."))
    }
    func uploadFile(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        return try await ftpUpload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
    }
    func download(file: CloudFile, to destination: URL, exportMime: String?, maxBytes: Int64?, progress: @escaping (Int64, Int64) -> Void) async throws {
        try await ftpDownload(file: file, to: destination, maxBytes: maxBytes, progress: progress)
    }
}

extension FTPProvider {
    func identityChange(file: CloudFile, name: String, destination: String?) throws -> RemoteIdentityChange {
        let newID: String

                newID = FTPListing.join(try destination.map(ftpPath) ?? (file.id as NSString).deletingLastPathComponent, name)
        return RemoteIdentityChange(oldID: file.id, newID: newID, name: name, descendants: file.isFolder)
    }
}
