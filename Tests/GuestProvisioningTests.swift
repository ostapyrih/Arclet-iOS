import CryptoKit
import Foundation

@main enum GuestProvisioningTests {
    private static let image = Data("Studio S3 test image".utf8)
    private static let origin = "https://github.com/ostapyrih/Arclet/releases/download/v0.2.10/"
    private static let factory = URL(string: origin + "factory-studio-s3.bin")!
    private static let rootKey = Curve25519.Signing.PrivateKey()
    private static let productRoot = rootKey.publicKey.rawRepresentation
    private enum FixtureError: Error { case unexpectedNetwork }

    private static func signedManifest(factoryURL: String = factory.absoluteString,
                                       otaURL: String = origin + "firmware-studio-s3.bin",
                                       purpose: String = "system", marker: Bool? = nil,
                                       signer: Curve25519.Signing.PrivateKey = rootKey) throws -> (Data, Data) {
        let publisher = Curve25519.Signing.PrivateKey()
        let root = signer.publicKey.rawRepresentation
        let pub = publisher.publicKey.rawRepresentation
        let sha = SHA512.hash(data: image).map { String(format: "%02x", $0) }.joined()
        let row: [String: Any] = ["url": factoryURL, "size": image.count, "sha512": sha, "partitions": "arclet_16mb_fs"]
        var ota = row
        ota["url"] = otaURL
        var doc: [String: Any] = ["format": 0, "version": "0.2.10", "factory": ["studio-s3": row], "images": ["studio-s3": ota]]
        if let marker { doc["simulator_only"] = marker }
        let bytes = try JSONSerialization.data(withJSONObject: doc)
        var cert = Data([0x41, 0x52, 0x43, 0x43])
        cert.append(root.prefix(4))
        cert.append(pub)
        cert.append(contentsOf: purpose.utf8)
        cert.append(Data(repeating: 0, count: 24 - purpose.utf8.count))
        let certSignature = try signer.signature(for: cert)
        cert.append(certSignature)
        cert.append(contentsOf: [0x41, 0x52, 0x53, 0x47])
        cert.append(pub.prefix(4))
        cert.append(try publisher.signature(for: bytes))
        precondition(cert.count == 200)
        return (bytes, cert)
    }

    private static func fixtureFetch(_ manifest: Data, _ signature: Data, body: Data = image) -> StudioS3GuestProvisioning.Fetch {
        { url, limit in
            if url == StudioS3GuestProvisioning.manifestURL { precondition(limit == 65536); return manifest }
            if url == StudioS3GuestProvisioning.signatureURL { precondition(limit == 200); return signature }
            if url == factory { precondition(limit == image.count); return body }
            throw FixtureError.unexpectedNetwork
        }
    }

    private static func fails(_ flash: URL, _ fetch: @escaping StudioS3GuestProvisioning.Fetch) async throws {
        do {
            _ = try await StudioS3GuestProvisioning.provisionFlash(at: flash, root: productRoot, fetch: fetch) { _ in }
            fatalError("invalid provision succeeded")
        } catch { precondition(!FileManager.default.fileExists(atPath: flash.path)) }
    }

    static func main() async throws {
        let fs = FileManager.default
        let temporary = fs.temporaryDirectory.appendingPathComponent("arclet-guest-tests-" + UUID().uuidString)
        try fs.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: temporary) }
        let flash = temporary.appendingPathComponent("flash.bin")
        let (manifest, signature) = try signedManifest()
        var fetched = [URL]()
        let fetch = fixtureFetch(manifest, signature)
        let version = try await StudioS3GuestProvisioning.provisionFlash(at: flash, root: productRoot, fetch: { url, n in
            fetched.append(url)
            return try await fetch(url, n)
        }) { _ in }
        precondition(version == "0.2.10")
        precondition(fetched == [StudioS3GuestProvisioning.manifestURL, StudioS3GuestProvisioning.signatureURL, factory])
        var saved = try Data(contentsOf: flash)
        precondition(saved.count == StudioS3GuestProvisioning.flashBytes)
        precondition(saved.prefix(image.count) == image)
        precondition(saved.dropFirst(image.count).allSatisfy { $0 == 0xff })
        saved[saved.count - 1] = 0x5a
        try saved.write(to: flash)
        let cached = try await StudioS3GuestProvisioning.provisionFlash(at: flash, root: productRoot,
            fetch: { _, _ in throw FixtureError.unexpectedNetwork }) { _ in fatalError("cache made network request") }
        precondition(cached == nil)
        let stillSaved = try Data(contentsOf: flash)
        precondition(stillSaved == saved)
        try fs.removeItem(at: flash)

        let (wrongRootM, wrongRootS) = try signedManifest(signer: Curve25519.Signing.PrivateKey())
        try await fails(flash, fixtureFetch(wrongRootM, wrongRootS))
        let (wrongPurposeM, wrongPurposeS) = try signedManifest(purpose: "store")
        try await fails(flash, fixtureFetch(wrongPurposeM, wrongPurposeS))
        let (wrongFactoryM, wrongFactoryS) = try signedManifest(factoryURL: "https://example.net/factory-studio-s3.bin")
        try await fails(flash, fixtureFetch(wrongFactoryM, wrongFactoryS))
        let (wrongOTAM, wrongOTAS) = try signedManifest(otaURL: origin + "firmware-kodeck-v05.bin")
        try await fails(flash, fixtureFetch(wrongOTAM, wrongOTAS))
        let (labM, labS) = try signedManifest(marker: true)
        try await fails(flash, fixtureFetch(labM, labS))
        try await fails(flash, fixtureFetch(manifest + Data([0x20]), signature))
        try await fails(flash, fixtureFetch(manifest, Data(signature.dropLast())))
        try await fails(flash, fixtureFetch(manifest, signature, body: Data(image.dropLast())))
        var corrupted = image
        corrupted[corrupted.startIndex] ^= 0x01
        try await fails(flash, fixtureFetch(manifest, signature, body: corrupted))
        try await fails(flash, { url, n in
            if url == factory { throw URLError(.networkConnectionLost) }
            return try await fetch(url, n)
        })
        try await fails(flash, { url, n in
            if url == factory { throw CancellationError() }
            return try await fetch(url, n)
        })

        // A second provisioning attempt cannot replace the first attempt's data.
        let raced = try await StudioS3GuestProvisioning.provisionFlash(at: flash, root: productRoot,
            fetch: { url, n in
                if url == factory { try saved.write(to: flash) }
                return try await fetch(url, n)
            }) { _ in }
        precondition(raced == nil)
        let raceSaved = try Data(contentsOf: flash)
        precondition(raceSaved == saved)
        try fs.removeItem(at: flash)
        let staging = try fs.contentsOfDirectory(atPath: temporary.path)
        precondition(staging.isEmpty)

        precondition(StudioS3GuestProvisioning.approvedTransportURL(factory, requestedAsset: "factory-studio-s3.bin"))
        for bad in ["http://github.com/ostapyrih/Arclet/releases/download/v0.2.10/factory-studio-s3.bin",
                    "https://github.com.evil.example/ostapyrih/Arclet/releases/download/v0.2.10/factory-studio-s3.bin",
                    "https://github.com/another/Arclet/releases/download/v0.2.10/factory-studio-s3.bin",
                    "https://evil@github.com/ostapyrih/Arclet/releases/download/v0.2.10/factory-studio-s3.bin"] {
            precondition(!StudioS3GuestProvisioning.approvedTransportURL(URL(string: bad)!, requestedAsset: "factory-studio-s3.bin"))
        }

        print("Studio S3 setup: first install, saved flash offline, signature/role/URL/fixture rejection, digest/truncation/retry and no-overwrite passed")
        if CommandLine.arguments.contains("--live") {
            let version = try await StudioS3GuestProvisioning.provisionFlash(at: flash) { _ in }
            guard let version else { fatalError("live official release did not provision new flash") }
            let offline = try await StudioS3GuestProvisioning.provisionFlash(at: flash,
                fetch: { _, _ in throw FixtureError.unexpectedNetwork }) { _ in fatalError("offline boot tried to fetch") }
            precondition(offline == nil)
            print("Live GitHub release v\(version): verified official signature and image; subsequent setup offline passed")
        }
    }
}
