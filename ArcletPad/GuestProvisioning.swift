import Foundation
import CryptoKit

/// The downloaded factory is the initial ESP32-S3 flash only. An existing flash
/// is mutable guest state, so it is never re-seeded or checked against a factory hash.
enum StudioS3GuestProvisioning {
    static let flashBytes = 16 * 1024 * 1024
    static let manifestURL = URL(string: "https://github.com/ostapyrih/Arclet/releases/latest/download/firmware-studio-s3.json")!
    static let signatureURL = URL(string: "https://github.com/ostapyrih/Arclet/releases/latest/download/firmware-studio-s3.json.sig")!
    static let projectRoot = Data([
        0x2a, 0x67, 0xf3, 0x8d, 0x44, 0xbf, 0x15, 0x89, 0x62, 0x54, 0x6f, 0xff, 0x58, 0x57, 0x4c, 0xe6,
        0xc5, 0xda, 0xf0, 0xea, 0x77, 0x8f, 0x52, 0x3f, 0xd1, 0xd4, 0xb5, 0xe3, 0xe7, 0x37, 0xd6, 0xd7,
    ])
    private static let manifestLimit = 64 * 1024
    private static let signatureLength = 200
    private static let simulatorMarker = Data("arclet-studio-simulator-sntp-fixture-v1".utf8)
    private static let releaseBase = "https://github.com/ostapyrih/Arclet/releases/download/"

    enum Stage: Sendable { case findRelease, verifyManifest, downloadFactory, verifyFactory, saveFactory }

    enum SetupError: LocalizedError {
        case networkResponse, badSignature, invalidManifest, invalidImage, existingFlash, diskWrite
        var errorDescription: String? {
            switch self {
            case .networkResponse: return "Couldn't read the Arclet OS release from GitHub."
            case .badSignature: return "Couldn't verify the Arclet OS release signature."
            case .invalidManifest: return "This signed release doesn't contain a supported Studio S3 image."
            case .invalidImage: return "The downloaded Studio S3 image is incomplete or failed verification."
            case .existingFlash: return "The existing Arclet disk couldn't be read. Your saved data wasn't changed."
            case .diskWrite: return "Couldn't save the verified Arclet OS image."
            }
        }
    }

    private struct Manifest: Decodable {
        let format: Int
        let version: String
        let images: [String: Image]
        let factory: [String: Image]
        let simulator_only: Bool?
    }

    private struct Image: Decodable {
        let url: String
        let partitions: String
        let size: Int
        let sha512: String
    }

    struct Factory {
        let version: String
        let url: URL
        let size: Int
        let sha512: String
    }

    private static func validVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && version != "0.0.0" && parts.allSatisfy {
            let digits = $0.utf8
            return (1...3).contains(digits.count) && digits.allSatisfy { (48...57).contains($0) }
                && (digits.count == 1 || digits.first != 48) && (Int($0) ?? 256) <= 255
        }
    }

    private static func validImage(_ image: Image, version: String, name: String) -> Bool {
        let digest = image.sha512.utf8
        return image.url == releaseBase + "v" + version + "/" + name
            && image.partitions == "arclet_16mb_fs"
            && (1...flashBytes).contains(image.size)
            && digest.count == 128
            && digest.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    /// Same producer format and trust decisions as tools/stage-studio-factory.py.
    /// No public keys from the application bundle or the network replace the root.
    static func factoryDescriptor(manifest: Data, envelope: Data, root: Data = projectRoot) throws -> Factory {
        guard (1...manifestLimit).contains(manifest.count), envelope.count == signatureLength, root.count == 32 else {
            throw SetupError.badSignature
        }
        let bytes = Data(envelope)
        var purpose = Data("system".utf8)
        purpose.append(Data(repeating: 0, count: 18))
        let publisher = bytes.subdata(in: 8..<40)
        guard bytes.subdata(in: 0..<4) == Data([0x41, 0x52, 0x43, 0x43]),
              bytes.subdata(in: 4..<8) == Data(root.prefix(4)),
              bytes.subdata(in: 40..<64) == purpose,
              bytes.subdata(in: 128..<132) == Data([0x41, 0x52, 0x53, 0x47]),
              bytes.subdata(in: 132..<136) == Data(publisher.prefix(4)),
              let rootKey = try? Curve25519.Signing.PublicKey(rawRepresentation: root),
              rootKey.isValidSignature(bytes.subdata(in: 64..<128), for: bytes.subdata(in: 0..<64)),
              let publisherKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publisher),
              publisherKey.isValidSignature(bytes.subdata(in: 136..<200), for: manifest) else {
            throw SetupError.badSignature
        }

        guard let decoded = try? JSONDecoder().decode(Manifest.self, from: manifest),
              decoded.format == 0, decoded.simulator_only == nil, validVersion(decoded.version),
              Set(decoded.images.keys) == ["studio-s3"], Set(decoded.factory.keys) == ["studio-s3"],
              let ota = decoded.images["studio-s3"], let factory = decoded.factory["studio-s3"],
              validImage(ota, version: decoded.version, name: "firmware-studio-s3.bin"),
              validImage(factory, version: decoded.version, name: "factory-studio-s3.bin"),
              let url = URL(string: factory.url) else {
            throw SetupError.invalidManifest
        }
        return Factory(version: decoded.version, url: url, size: factory.size, sha512: factory.sha512.lowercased())
    }

    typealias Fetch = (URL, Int) async throws -> Data
    static func provisionFlash(at flash: URL, root: Data = projectRoot,
                               fetch: Fetch? = nil, stage: (Stage) -> Void) async throws -> String? {
        let fs = FileManager.default
        if fs.fileExists(atPath: flash.path) {
            try checkExistingFlash(at: flash)
            return nil
        }
        let download: Fetch = fetch ?? Self.fetchHTTPS
        stage(.findRelease)
        let manifest = try await download(manifestURL, manifestLimit)
        let envelope = try await download(signatureURL, signatureLength)
        stage(.verifyManifest)
        let factory = try factoryDescriptor(manifest: manifest, envelope: envelope, root: root)
        stage(.downloadFactory)
        var bytes = try await download(factory.url, factory.size)
        stage(.verifyFactory)
        guard bytes.count == factory.size, bytes.range(of: simulatorMarker) == nil,
              SHA512.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == factory.sha512 else {
            throw SetupError.invalidImage
        }
        try Task.checkCancellation()
        stage(.saveFactory)
        // Install atomically AND only if absent. Using a staging file in the
        // destination directory ensures the hard-link operation uses one filesystem.
        let staged = flash.deletingLastPathComponent().appendingPathComponent(".flash-seed-" + UUID().uuidString)
        defer { try? fs.removeItem(at: staged) }
        do {
            bytes.append(Data(repeating: 0xff, count: flashBytes - bytes.count))
            try bytes.write(to: staged, options: .atomic)
            try Task.checkCancellation()
            do {
                try fs.linkItem(at: staged, to: flash)
            } catch {
                if fs.fileExists(atPath: flash.path) {
                    try checkExistingFlash(at: flash)
                    return nil
                }
                throw error
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SetupError {
            throw error
        } catch {
            throw SetupError.diskWrite
        }
        return factory.version
    }

    static func checkExistingFlash(at file: URL) throws {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false, values.fileSize == flashBytes else {
            throw SetupError.existingFlash
        }
    }

    static func approvedTransportURL(_ url: URL, requestedAsset: String) -> Bool {
        guard url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host else { return false }
        if host == "github.com" {
            let components = url.path.split(separator: "/").map(String.init)
            return components.count == 6 && components.prefix(4).elementsEqual(["ostapyrih", "Arclet", "releases", "download"])
                && components[4].hasPrefix("v") && validVersion(String(components[4].dropFirst()))
                && components[5] == requestedAsset && url.query == nil && url.fragment == nil
        }
        return ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
            && url.path.hasPrefix("/github-production-release-asset")
    }

    private final class RedirectFilter: NSObject, URLSessionTaskDelegate {
        let asset: String
        init(_ asset: String) { self.asset = asset }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            if let url = request.url, StudioS3GuestProvisioning.approvedTransportURL(url, requestedAsset: asset) {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private static func fetchHTTPS(_ url: URL, limit: Int) async throws -> Data {
        guard (1...flashBytes).contains(limit),
              url == manifestURL || url == signatureURL || approvedTransportURL(url, requestedAsset: "factory-studio-s3.bin") else {
            throw SetupError.networkResponse
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let asset = url.lastPathComponent
        let (body, response) = try await session.bytes(for: request, delegate: RedirectFilter(asset))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url,
              (finalURL == url || approvedTransportURL(finalURL, requestedAsset: asset)),
              http.expectedContentLength < 0 || http.expectedContentLength <= Int64(limit) else {
            throw SetupError.networkResponse
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in body {
            guard data.count < limit else { throw SetupError.networkResponse }
            data.append(byte)
        }
        guard !data.isEmpty else { throw SetupError.networkResponse }
        return data
    }
}
