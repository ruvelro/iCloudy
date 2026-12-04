import XCTest
import CryptoKit
@testable import iCloudy

/// S3 resumes its pinned pieces from a queue partial, and SFTP reads a stretch at an offset for the player.
@MainActor
final class RangedProviderTests: XCTestCase {
    private var servers: [FakeSSHServer] = []
    override func tearDown() {
        for server in servers { server.stop() }
        servers = []
        StubProtocol.handler = nil
        super.tearDown()
    }
    nonisolated private func md5(_ data: Data) -> String { S3Signer.hex(Insecure.MD5.hash(data: data)) }
    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(text.utf8)); try handle.close()
    }

    func testAnS3PartialCarriesOnPinnedToItsETagAndStartsOverWhenTheObjectChanged() async throws {
        let payload = Data("0123456789".utf8)
        let etag = md5(payload)
        let account = S3Authentication.account(.custom, endpoint: URLComponents(string: "https://minio.ejemplo.com")!, region: "us-east-1", bucket: "fotos",
                                               addressing: .automatic, accessKey: "AKIDPRUEBA")
        let store = MemoryCredentials()
        store.stored[account.id] = Credential(accessToken: "AKIDPRUEBA", refreshToken: "", expires: .distantFuture, secret: "secreto")
        let api = makeStubbedClient(account, credentials: store)
        let provider = api.provider as! S3Provider
        provider.pause = { _ in }
        provider.downloadPiece = 4
        let seen = Box<[String]>([])
        StubProtocol.handler = { request in
            let range = request.value(forHTTPHeaderField: "Range") ?? "-"
            seen.value.append(range + " " + (request.value(forHTTPHeaderField: "If-Match") ?? "-"))
            if let match = request.value(forHTTPHeaderField: "If-Match"), match != "\"\(etag)\"" { return (412, [:], Data()) }
            let bounds = range.dropFirst("bytes=".count).split(separator: "-").map { Int($0)! }
            return (206, ["ETag": "\"\(etag)\""], payload.subdata(in: bounds[0]..<(bounds[1] + 1)))
        }
        let file = CloudFile(id: "fotos/n.txt", name: "n.txt", mime: "text/plain", size: 10, modified: Date(timeIntervalSince1970: 1_790_000_000),
                             webURL: nil, isFolder: false, checksum: ContentHash(algorithm: .md5, value: etag))
        let partial = try temporaryRoot().appendingPathComponent(ResumableDownload.partialName(job: UUID(), key: "."))
        // An earlier attempt got six bytes of this version and pinned its ETag.
        _ = try ResumableDownload.prepare(partial, for: file)
        try append("012345", to: partial)
        ResumableDownload.setValidator(etag, of: partial)
        let resumed = try await api.download(file: file, to: partial)
        XCTAssertEqual(resumed, .verified, "The MD5 holds over the assembled file")
        XCTAssertEqual(try Data(contentsOf: partial), payload)
        XCTAssertEqual(seen.value, ["bytes=6-9 \"\(etag)\""], "Only the rest, pinned to the same object")

        // The same partial with the ETag of an object replaced since: 412, then everything again.
        try FileManager.default.removeItem(at: partial)
        _ = try ResumableDownload.prepare(partial, for: file)
        try append("XXXXXX", to: partial)
        ResumableDownload.setValidator("viejo", of: partial)
        seen.value = []
        let restarted = try await api.download(file: file, to: partial)
        XCTAssertEqual(restarted, .verified)
        XCTAssertEqual(try Data(contentsOf: partial), payload)
        XCTAssertEqual(seen.value.first, "bytes=6-9 \"viejo\"")
        XCTAssertEqual(seen.value.dropFirst().first, "bytes=0-3 -", "After the 412, from the first byte with no pin")
    }

    func testThePreviewStreamsMediaOnlyWhereTheProviderReadsByRangesAndStillAsksAboveTheLimit() throws {
        let preview = PreviewModel(store: try PreviewStore(root: temporaryRoot()))
        let big = CloudFile(id: "v1", name: "viaje.mp4", mime: "video/mp4", size: PreviewModel.automaticLimit + 1, modified: nil, webURL: nil, isFolder: false)
        preview.open(file: big, account: stubbedAccount(.google), client: makeStubbedClient(.google))
        XCTAssertEqual(preview.phase, .confirmation, "Consent above the limit still applies")
        XCTAssertTrue(preview.streams)
        XCTAssertTrue(preview.confirmationText.contains("por partes"), preview.confirmationText)
        preview.close()

        preview.open(file: big, account: stubbedAccount(.ftp), client: makeStubbedClient(.ftp, server: "ftp://example.com"))
        XCTAssertFalse(preview.streams, "FTP downloads the file whole first")
        XCTAssertTrue(preview.confirmationText.contains("temporalmente"), preview.confirmationText)
        preview.close()

        let unknown = CloudFile(id: "v2", name: "viaje.mov", mime: "video/quicktime", size: nil, modified: nil, webURL: nil, isFolder: false)
        preview.open(file: unknown, account: stubbedAccount(.google), client: makeStubbedClient(.google))
        XCTAssertFalse(preview.streams, "Without a length there is nothing to tell the player")
        preview.close()
    }

    func testSFTPReadsAStretchAtItsOffset() async throws {
        var script = FakeSSHServer.Script(); script.sftp = true
        let server = try FakeSSHServer(script)
        servers.append(server)
        let (account, credential) = try await SFTPAuthentication().signInSFTP(server: "sftp://127.0.0.1:\(server.port)/base", username: "ana",
                                                                              password: "secreta", trustHostKey: { _ in true })
        let store = MemoryCredentials(); store.stored[account.id] = credential
        let api = CloudAPI(account: account, credentials: store)
        let data = Data((0..<(SFTPClient.blockSize * 3)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        server.files = ["/base/clip.mp4": data]
        let file = CloudFile(id: "/base/clip.mp4", name: "clip.mp4", mime: "video/mp4", size: Int64(data.count), modified: nil, webURL: nil, isFolder: false)
        let start = SFTPClient.blockSize / 2, end = SFTPClient.blockSize * 2 + 100
        let stretch = try await api.read(file: file, range: Int64(start)..<Int64(end))
        XCTAssertEqual(stretch, data.subdata(in: start..<end))
        XCTAssertTrue(server.events.contains("sftp:read \(start)"), "Reading began at the offset asked for")
        let tail = try await api.read(file: file, range: Int64(data.count - 10)..<Int64(data.count + 50))
        XCTAssertEqual(tail, data.suffix(10), "Clamped to the end of the file")
    }
}
