// L06D2: the Secret Service store. Without a usable service every call
// refuses quickly; with a real GNOME Keyring (scripts/check-linux.sh runs
// these in a dbus-run-session with KOALA_SECRET_SERVICE=1) items and both
// adapters round-trip.
#if os(Linux)
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaImage
@_spi(Testing) import KoalaSecretFiles
import Testing
@_spi(Testing) @testable import KoalaSecrets

private let withKeyring = ProcessInfo.processInfo.environment["KOALA_SECRET_SERVICE"] == "1"

private func serviceFailure(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch SecretItemFailure.service(let reason) { return reason } catch { return "\(error)" }
}

@Test func aMissingLibraryRefusesWithItsName() throws {
    let items = SecretServiceItems(namespace: "test.v1", library: "libkoala-missing.so.0", seconds: 5)
    for call in [{ try items.replace(name: "x", SecretItem(metadata: Data(), secret: Data([1]))) },
                 { _ = try items.load(name: "x") }, { _ = try items.delete(name: "x") }] {
        #expect(serviceFailure(call) == "cannot load libkoala-missing.so.0")
    }
    #expect(throws: NamedSecretError.unavailable) { _ = try ItemNamedSecretStore(items: items).load(name: "x") }
    #expect(throws: CredentialStoreError.unavailable) { _ = try ItemRegistryCredentialStore(items: items).load(id: "x") }
}

/// The ordinary test run has no session bus (or no libsecret): refused, fast.
@Test(.enabled(if: !withKeyring, "runs where no Secret Service is reachable"))
func withoutAServiceEveryCallRefusesQuickly() throws {
    let items = SecretServiceItems(namespace: "test.v1")
    let started = Date()
    let reason = serviceFailure { _ = try items.load(name: "x") }
    #expect(reason != nil && !(reason ?? "").isEmpty)
    #expect(!(reason ?? "").contains("\n"))
    #expect(Date().timeIntervalSince(started) < SecretServiceItems.callSeconds)
    #expect(throws: NamedSecretError.unavailable) {
        try ItemNamedSecretStore(items: items).replace(NamedSecretValue(metadata: NamedSecretMetadata(
            name: "x", version: "00000000-0000-0000-0000-000000000001",
            updatedAt: "2026-10-21T00:00:00.000Z", byteCount: 1), value: Data([1])))
    }
}

@Suite(.serialized, .enabled(if: withKeyring, "needs a Secret Service (KOALA_SECRET_SERVICE=1)"))
struct SecretServiceKeyringTests {
    let namespace = "test-\(UUID().uuidString.prefix(8).lowercased()).v1"

    @Test func itemsRoundTripReplaceAndDelete() throws {
        let items = SecretServiceItems(namespace: namespace)
        let binary = SecretItem(metadata: Data("{\"m\":1}".utf8), secret: Data((0...255).map { UInt8($0) }))
        #expect(throws: SecretItemFailure.notFound) { _ = try items.load(name: "token") }
        #expect(try items.delete(name: "token") == false)
        try items.replace(name: "token", binary)
        #expect(try items.load(name: "token") == binary)
        let other = SecretItem(metadata: Data("{\"m\":2}".utf8), secret: Data("second".utf8))
        try items.replace(name: "token", other)
        #expect(try SecretServiceItems(namespace: namespace).load(name: "token") == other)
        // The same name in another namespace is another item.
        #expect(throws: SecretItemFailure.notFound) { _ = try SecretServiceItems(namespace: namespace + "x").load(name: "token") }
        #expect(try items.delete(name: "token") == true)
        #expect(try items.delete(name: "token") == false)
        #expect(throws: SecretItemFailure.notFound) { _ = try items.load(name: "token") }
    }

    @Test func bothAdaptersRoundTripThroughTheKeyring() async throws {
        let service = NamedSecretService(store: ItemNamedSecretStore(items: SecretServiceItems(namespace: namespace)))
        let metadata = try await service.replace(name: "api-key", value: Data("l06d2-canary".utf8))
        #expect(try await service.load(name: "api-key").value == Data("l06d2-canary".utf8))
        #expect(try await service.metadata(name: "api-key") == metadata)
        #expect(try await service.delete(name: "api-key") == true)
        await #expect(throws: NamedSecretError.notFound) { _ = try await service.load(name: "api-key") }

        let logins = ItemRegistryCredentialStore(items: SecretServiceItems(namespace: namespace + "-registry"))
        let login = RegistryCredential(id: "c163a5b7-c8fe-4ebb-b5f9-e1d9b0697199", registry: "registry.example.com",
                                       username: "me", secret: Data("hunter2".utf8))
        try logins.store(login)
        #expect(try logins.load(id: login.id) == login)
        #expect(try logins.delete(id: login.id) == true)
    }

    @Test func settingsMakeTheConfiguredStore() throws {
        let settings = SecretStoreSettings(store: .secretService)
        try settings.validate()
        let items = settings.items(namespace: namespace)
        #expect(items is SecretServiceItems)
        try items.replace(name: "via-settings", SecretItem(metadata: Data(), secret: Data([7])))
        #expect(try items.delete(name: "via-settings") == true)
    }
}
#endif

#if os(Linux)
/// A locked keyring (its unlock prompt cannot be shown) is refused as
/// locked, never read as "not found" or "nothing to delete". Found in
/// L06D2's Verify. It locks the login collection, so check-linux.sh runs it
/// alone, in its own keyring session (KOALA_SECRET_SERVICE_LOCKED=1).
@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_SECRET_SERVICE_LOCKED"] == "1",
               "needs a Secret Service it may lock (KOALA_SECRET_SERVICE_LOCKED=1)"))
func aLockedKeyringIsRefusedNotReadAsMissing() throws {
    let items = SecretServiceItems(namespace: "locked-\(UUID().uuidString.prefix(8).lowercased()).v1",
                                   library: SecretServiceItems.library, seconds: 10)
    try items.replace(name: "token", SecretItem(metadata: Data(), secret: Data("l06d2-locked".utf8)))
    let lock = Process()
    lock.executableURL = URL(fileURLWithPath: "/usr/bin/dbus-send")
    lock.arguments = ["--session", "--print-reply", "--dest=org.freedesktop.secrets", "/org/freedesktop/secrets",
                      "org.freedesktop.Secret.Service.Lock", "array:objpath:/org/freedesktop/secrets/collection/login"]
    lock.standardOutput = FileHandle.nullDevice
    try lock.run(); lock.waitUntilExit()
    #expect(lock.terminationStatus == 0)
    let locked = "the keyring is locked: unlock it (log in to the desktop session), then try again"
    let started = Date()
    #expect(throws: SecretItemFailure.service(locked)) { _ = try items.load(name: "token") }
    #expect(throws: SecretItemFailure.service(locked)) { _ = try items.delete(name: "token") }
    #expect(Date().timeIntervalSince(started) < 20)
    #expect(throws: NamedSecretError.unavailable) { _ = try ItemNamedSecretStore(items: items).load(name: "token") }
}
#endif
