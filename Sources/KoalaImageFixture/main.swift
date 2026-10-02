import Foundation
import KoalaAPI
import KoalaCore
@_spi(Testing) import KoalaImage

private func fixtureRoutes(images: ImagePullService, state: StateStore) -> [APIRoute] {
    [APIRoute(
        method: "POST", pathPattern: "/v1/test/images/resolve-offline",
        bodyPolicy: .json(allowedTopLevelKeys: ["reference"])
    ) { request in
        do {
            guard let object = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let reference = object["reference"] as? String else {
                throw ImageError.invalidReference
            }
            return .json(status: 200, try await images.resolveOffline(reference: reference))
        } catch {
            return .failure(
                status: 404, code: ImageControlRoutes.errorCode(error),
                message: "The cached image is unavailable.", retryable: false,
                requestID: request.requestID)
        }
    }, APIRoute(
        method: "POST", pathPattern: "/v1/test/images/pull-sync",
        bodyPolicy: .json(allowedTopLevelKeys: ["reference"])
    ) { request in
        do {
            guard let object = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let reference = object["reference"] as? String else {
                throw ImageError.invalidReference
            }
            return .json(status: 200, try await images.pull(reference: reference))
        } catch {
            return .jsonObject(status: 400, [
                "errorCode": ImageControlRoutes.errorCode(error),
                "message": String(describing: error),
            ])
        }
    }, APIRoute(
        method: "POST", pathPattern: "/v1/test/artifact-refs/{action}",
        bodyPolicy: .json(allowedTopLevelKeys: ["artifactDigest", "ownerKind", "ownerId"])
    ) { request in
        do {
            guard let object = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let digest = object["artifactDigest"] as? String,
                  let rawOwnerKind = object["ownerKind"] as? String,
                  let ownerKind = ArtifactOwnerKind(rawValue: rawOwnerKind),
                  let ownerID = object["ownerId"] as? String,
                  let action = request.pathParameters["action"],
                  ["add", "release"].contains(action) else {
                throw ImageError.invalidDescriptor
            }
            if action == "add" {
                try await state.addArtifactReference(
                    digest: digest, ownerKind: ownerKind, ownerID: ownerID)
            } else {
                _ = try await state.removeArtifactReference(
                    digest: digest, ownerKind: ownerKind, ownerID: ownerID)
            }
            return APIResponse(status: 204)
        } catch {
            return .failure(
                status: 400, code: ImageControlRoutes.errorCode(error),
                message: "The test reference could not be released.", retryable: false,
                requestID: request.requestID)
        }
    }]
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.count == 3, arguments[0] == "export" {
                try PreparedImageInspection.export(
                    image: URL(fileURLWithPath: arguments[1]),
                    to: URL(fileURLWithPath: arguments[2]))
                return
            }
            if arguments.count == 2, arguments[0] == "validate-archive" {
                let report = try LayerExtractor.validateArchiveForTesting(
                    url: URL(fileURLWithPath: arguments[1]))
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                FileHandle.standardOutput.write(try encoder.encode(report))
                return
            }
            guard (arguments.count == 9 || arguments.count == 10), arguments[0] == "serve",
                  let expectedUID = uid_t(arguments[4]),
                  let maximumConnections = Int(arguments[5]) else {
                throw ImageError.filesystem(
                    "usage: serve STATE_ROOT IMAGE_ROOT SOCKET EXPECTED_UID MAX_CONNECTIONS READY CERT_SHA256 KEYCHAIN [EXTRACTOR]")
            }
            let stateRoot = URL(fileURLWithPath: arguments[1])
            let imageRoot = URL(fileURLWithPath: arguments[2])
            let socket = URL(fileURLWithPath: arguments[3])
            let ready = URL(fileURLWithPath: arguments[6])
            let certificateSHA = arguments[7]
            let keychainURL = URL(fileURLWithPath: arguments[8])

            let state = try StateStore(root: stateRoot, managerID: "image-fixture")
            let operations = OperationService(store: state)
            let keychain = try TemporaryKeychain(url: keychainURL, password: "koala-c03-fixture")
            let credentials = KeychainCredentialStore(keychain: keychain.reference)
            let uploads = CredentialUploadService(store: credentials)
            let content = try ContentStore(root: imageRoot, state: state)
            let preparation = try arguments.count == 10 ? ImagePreparationService(
                imageRoot: imageRoot, state: state, content: content,
                extractorExecutable: URL(fileURLWithPath: arguments[9]),
                limits: ExtractionLimits(maximumExpandedBytes: 1024 * 1024)) : nil
            let images = ImagePullService(
                http: RegistryHTTPClient(pinnedLeafSHA256: certificateSHA),
                content: content, credentials: uploads, preparer: preparation)
            let routes = ImageControlRoutes.make(
                uploads: uploads, images: images, operations: operations,
                preparation: preparation)
                + fixtureRoutes(images: images, state: state)
            let api = ControlAPI(
                operations: operations,
                system: SystemInformation(
                    serverBuild: "c03-fixture", maximumActiveConnections: maximumConnections),
                additionalRoutes: routes)
            let server = LocalAPIServer(
                socketURL: socket, expectedUID: expectedUID,
                maximumActiveConnections: maximumConnections, router: api.router)
            try server.start()
            try Data("ready\n".utf8).write(to: ready, options: .atomic)
            while true {
                _ = keychain
                try await Task.sleep(for: .seconds(60))
            }
        } catch {
            FileHandle.standardError.write(Data("koala-image-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
