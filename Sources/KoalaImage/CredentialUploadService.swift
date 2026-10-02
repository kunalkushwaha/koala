import CryptoKit
import Foundation

public enum CredentialUploadState: String, Codable, Sendable {
    case pending, completed, expired
}

public struct CredentialUploadView: Codable, Equatable, Sendable {
    public let uploadId: String
    public let registryId: String
    public let registry: String
    public let username: String
    public let state: CredentialUploadState
    public let expiresAt: String
}

public actor CredentialUploadService {
    public static let expirySeconds: TimeInterval = 60
    public static let maximumCredentialBytes = 64 * 1024

    private struct Upload {
        let id: String
        let registryID: String
        let registry: String
        let username: String
        let ownerUID: UInt32
        let expiresAt: Date
        var state: CredentialUploadState
    }

    private struct Idempotency {
        let digest: String
        let uploadID: String
    }

    private let store: any RegistryCredentialStore
    private var uploads: [String: Upload] = [:]
    private var idempotency: [String: Idempotency] = [:]

    public init(store: any RegistryCredentialStore) { self.store = store }

    public func begin(
        registry: String, username: String, ownerUID: UInt32,
        idempotencyKey: String? = nil, now: Date = Date()
    ) throws -> CredentialUploadView {
        try purge(now: now)
        let normalized = try normalizeRegistry(registry)
        guard !username.isEmpty, username.utf8.count <= 1024 else {
            throw ImageError.invalidReference
        }
        let digest = metadataDigest(registry: normalized, username: username)
        if let idempotencyKey, let existing = idempotency[idempotencyKey] {
            guard existing.digest == digest else { throw ImageError.invalidDescriptor }
            guard let upload = uploads[existing.uploadID], upload.ownerUID == ownerUID else {
                throw ImageError.credentialOwnerMismatch
            }
            return view(upload, now: now)
        }
        let uploadID = UUID().uuidString.lowercased()
        let registryID = UUID().uuidString.lowercased()
        let upload = Upload(
            id: uploadID, registryID: registryID, registry: normalized,
            username: username, ownerUID: ownerUID,
            expiresAt: now.addingTimeInterval(Self.expirySeconds), state: .pending)
        uploads[uploadID] = upload
        if let idempotencyKey {
            guard !idempotencyKey.isEmpty, idempotencyKey.utf8.count <= 255 else {
                throw ImageError.invalidDescriptor
            }
            idempotency[idempotencyKey] = Idempotency(digest: digest, uploadID: uploadID)
        }
        return view(upload, now: now)
    }

    public func upload(
        id: String, ownerUID: UInt32, secret: Data, now: Date = Date()
    ) throws -> CredentialUploadView {
        guard !secret.isEmpty, secret.count <= Self.maximumCredentialBytes else {
            throw ImageError.credentialTooLarge
        }
        guard var upload = uploads[id] else { throw ImageError.credentialUploadNotFound }
        guard upload.ownerUID == ownerUID else { throw ImageError.credentialOwnerMismatch }
        guard now < upload.expiresAt else {
            upload.state = .expired
            uploads[id] = upload
            throw ImageError.credentialUploadExpired
        }
        guard upload.state == .pending else { throw ImageError.credentialUploadConsumed }
        try store.store(RegistryCredential(
            id: upload.registryID, registry: upload.registry,
            username: upload.username, secret: secret))
        upload.state = .completed
        uploads[id] = upload
        return view(upload, now: now)
    }

    public func status(
        id: String, ownerUID: UInt32, now: Date = Date()
    ) throws -> CredentialUploadView {
        guard var upload = uploads[id] else { throw ImageError.credentialUploadNotFound }
        guard upload.ownerUID == ownerUID else { throw ImageError.credentialOwnerMismatch }
        if upload.state == .pending && now >= upload.expiresAt {
            upload.state = .expired
            uploads[id] = upload
        }
        return view(upload, now: now)
    }

    public func credential(id: String) throws -> RegistryCredential {
        try store.load(id: id)
    }

    @discardableResult
    public func logout(id: String) throws -> Bool { try store.delete(id: id) }

    private func purge(now: Date) throws {
        for (id, var upload) in uploads where upload.state == .pending && now >= upload.expiresAt {
            upload.state = .expired
            uploads[id] = upload
        }
        let retained = Set(uploads.values.filter { $0.state != .expired }.map(\.id))
        idempotency = idempotency.filter { retained.contains($0.value.uploadID) }
    }

    private func normalizeRegistry(_ raw: String) throws -> String {
        guard !raw.isEmpty, !raw.contains("://"), !raw.contains("/"),
              !raw.contains("?"), !raw.contains("#") else {
            throw ImageError.invalidReference
        }
        let value = raw.lowercased()
        _ = try OCIReference.parse("\(value)/koala/credential-check:latest")
        return value == "docker.io" ? "registry-1.docker.io" : value
    }

    private func metadataDigest(registry: String, username: String) -> String {
        SHA256.hash(data: Data("\(registry)\u{0}\(username)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func view(_ upload: Upload, now: Date) -> CredentialUploadView {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let state: CredentialUploadState = upload.state == .pending && now >= upload.expiresAt
            ? .expired : upload.state
        return CredentialUploadView(
            uploadId: upload.id, registryId: upload.registryID,
            registry: upload.registry, username: upload.username, state: state,
            expiresAt: formatter.string(from: upload.expiresAt))
    }
}
