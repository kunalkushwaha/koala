import Foundation
import KoalaAPI
import KoalaCore
@_spi(Testing) import KoalaImage

private func fixtureRoutes(images: ImagePullService) -> [APIRoute] {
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
    }]
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 9, arguments[0] == "serve",
                  let expectedUID = uid_t(arguments[4]),
                  let maximumConnections = Int(arguments[5]) else {
                throw ImageError.filesystem(
                    "usage: serve STATE_ROOT IMAGE_ROOT SOCKET EXPECTED_UID MAX_CONNECTIONS READY CERT_SHA256 KEYCHAIN")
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
            let images = ImagePullService(
                http: RegistryHTTPClient(pinnedLeafSHA256: certificateSHA),
                content: content, credentials: uploads)
            let routes = ImageControlRoutes.make(
                uploads: uploads, images: images, operations: operations)
                + fixtureRoutes(images: images)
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
