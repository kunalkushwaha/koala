import Foundation
import KoalaAPI
import KoalaCore
@_spi(Testing) import KoalaSecrets
#if canImport(Security)
import Security
#endif

#if !canImport(Security)
// L08A/L08B: on Linux only `check`, against the encrypted owner-only files
// the manager stores named secrets in: `check ROOT KEY NAME`, where the macOS
// form names a keychain and its password (W09A3's body passes the store's
// directory and key file in those places). Exits 0 and prints the metadata if
// the stored value is exactly stdin.
@main struct Main {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 4, arguments[0] == "check" else {
            FileHandle.standardError.write(Data("koala-secrets-fixture: usage: check ROOT KEY NAME\n".utf8))
            exit(2)
        }
        do {
            let expected = FileHandle.standardInput.readDataToEndOfFile()
            let value = try ItemNamedSecretStore(root: arguments[1], key: arguments[2]).load(name: arguments[3])
            guard value.value == expected else {
                FileHandle.standardError.write(Data("koala-secrets-fixture: the stored value differs\n".utf8))
                exit(1)
            }
            FileHandle.standardOutput.write(try JSONEncoder().encode(value.metadata))
        } catch {
            FileHandle.standardError.write(Data("koala-secrets-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
#else

private enum FixtureError: Error { case usage, keychain(OSStatus), mismatch }
private final class KeychainBox: @unchecked Sendable {
    let value: SecKeychain
    init(_ value: SecKeychain) { self.value = value }
}
private final class DeniableStore: NamedSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var denied = false
    private let base: any NamedSecretStoring

    init(_ base: any NamedSecretStoring) { self.base = base }
    func deny() { lock.withLock { denied = true } }
    private func requireAvailable() throws {
        if lock.withLock({ denied }) { throw NamedSecretError.unavailable }
    }
    func replace(_ secret: NamedSecretValue) throws {
        try requireAvailable(); try base.replace(secret)
    }
    func metadata(name: String) throws -> NamedSecretMetadata {
        try requireAvailable(); return try base.metadata(name: name)
    }
    func load(name: String) throws -> NamedSecretValue {
        try requireAvailable(); return try base.load(name: name)
    }
    func delete(name: String) throws -> Bool {
        try requireAvailable(); return try base.delete(name: name)
    }
}

private func openKeychain(path: String, password: String, create: Bool) throws -> SecKeychain {
    var reference: SecKeychain?
    let status: OSStatus
    if create {
        status = password.withCString { bytes in
            SecKeychainCreate(path, UInt32(password.utf8.count), bytes, false, nil, &reference)
        }
    } else {
        status = SecKeychainOpen(path, &reference)
    }
    guard status == errSecSuccess, let reference else { throw FixtureError.keychain(status) }
    let unlocked = password.withCString { bytes in
        SecKeychainUnlock(reference, UInt32(password.utf8.count), bytes, true)
    }
    guard unlocked == errSecSuccess else { throw FixtureError.keychain(unlocked) }
    return reference
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.count == 4, arguments[0] == "check" {
                let keychain = try openKeychain(
                    path: arguments[1], password: arguments[2], create: false)
                let expected = FileHandle.standardInput.readDataToEndOfFile()
                let value = try KeychainNamedSecretStore(keychain: keychain).load(name: arguments[3])
                guard value.value == expected else { throw FixtureError.mismatch }
                FileHandle.standardOutput.write(try JSONEncoder().encode(value.metadata))
                return
            }
            guard arguments.count == 7, arguments[0] == "serve",
                  let expectedUID = uid_t(arguments[2]),
                  ["create", "open"].contains(arguments[6]) else { throw FixtureError.usage }
            let socket = URL(fileURLWithPath: arguments[1])
            let ready = URL(fileURLWithPath: arguments[3])
            let keychain = try openKeychain(
                path: arguments[4], password: arguments[5], create: arguments[6] == "create")
            let keychainBox = KeychainBox(keychain)
            let store = DeniableStore(KeychainNamedSecretStore(keychain: keychain))
            let service = NamedSecretService(store: store)
            let stateRoot = socket.deletingLastPathComponent().appendingPathComponent("state")
            let operations = OperationService(store: try StateStore(root: stateRoot))
            let lockRoute = APIRoute(
                method: "POST", pathPattern: "/v1/test/keychain/lock",
                bodyPolicy: .json(allowedTopLevelKeys: [])
            ) { request in
                let status = SecKeychainLock(keychainBox.value)
                guard status == errSecSuccess else {
                    return .failure(
                        status: 500, code: "INTERNAL", message: "The test keychain could not be locked.",
                        retryable: false, requestID: request.requestID)
                }
                store.deny()
                return APIResponse(status: 204, headers: ["X-Request-ID": request.requestID])
            }
            let api = ControlAPI(
                operations: operations,
                system: SystemInformation(serverBuild: "w06a-fixture", maximumActiveConnections: 8),
                additionalRoutes: NamedSecretRoutes.make(service: service) + [lockRoute])
            let server = LocalAPIServer(
                socketURL: socket, expectedUID: expectedUID,
                maximumActiveConnections: 8, router: api.router)
            try server.start()
            try Data("ready\n".utf8).write(to: ready, options: .atomic)
            while true {
                _ = keychain
                try await Task.sleep(for: .seconds(60))
            }
        } catch {
            FileHandle.standardError.write(Data("koala-secrets-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
#endif
