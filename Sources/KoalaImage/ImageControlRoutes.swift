import Foundation
import KoalaAPI
import KoalaCore

public enum ImageControlRoutes {
    public static func make(
        uploads: CredentialUploadService, images: ImagePullService,
        operations: OperationService, preparation: ImagePreparationService? = nil
    ) -> [APIRoute] {
        var routes: [APIRoute] = [
            APIRoute(
                method: "POST", pathPattern: "/v1/registry-logins",
                bodyPolicy: .json(allowedTopLevelKeys: ["registry", "username"]),
                allowsIdempotencyKey: true
            ) { request in
                do {
                    let body = try object(request.body)
                    guard let registry = body["registry"] as? String,
                          let username = body["username"] as? String else {
                        throw ImageError.invalidReference
                    }
                    let view = try await uploads.begin(
                        registry: registry, username: username, ownerUID: request.peerUID,
                        idempotencyKey: request.headers["idempotency-key"])
                    return .json(status: 201, view, headers: [
                        "Location": "/v1/credential-uploads/\(view.uploadId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "PUT", pathPattern: "/v1/credential-uploads/{id}",
                bodyPolicy: .binary(
                    contentType: "application/octet-stream",
                    maximumBytes: CredentialUploadService.maximumCredentialBytes)
            ) { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do {
                    return .json(
                        status: 200,
                        try await uploads.upload(
                            id: id, ownerUID: request.peerUID, secret: request.body),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/credential-uploads/{id}") { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do {
                    return .json(
                        status: 200, try await uploads.status(id: id, ownerUID: request.peerUID),
                        headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(method: "DELETE", pathPattern: "/v1/registry-logins/{id}") { request in
                guard let id = request.pathParameters["id"] else { return invalid(request) }
                do {
                    _ = try await uploads.logout(id: id)
                    return APIResponse(status: 204, headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
            APIRoute(
                method: "POST", pathPattern: "/v1/images/pull",
                bodyPolicy: .json(allowedTopLevelKeys: ["reference", "registryLoginId"]),
                allowsIdempotencyKey: true
            ) { request in
                do {
                    let body = try object(request.body)
                    guard let reference = body["reference"] as? String else {
                        throw ImageError.invalidReference
                    }
                    let login = body["registryLoginId"] as? String
                    _ = try OCIReference.parse(reference)
                    let receipt = try await operations.accept(
                        kind: "image.pull", scope: "POST /v1/images/pull",
                        request: request, resourceID: OCIReference.parse(reference).normalized)
                    if !receipt.replayed {
                        Task {
                            do {
                                let result = try await images.pull(
                                    reference: reference, registryLoginID: login,
                                    operationID: receipt.operationId)
                                let data = try JSONEncoder.sorted.encode(result)
                                try await operations.complete(
                                    id: receipt.operationId, state: .succeeded,
                                    checkpoint: "content-verified", resultJSON: data)
                            } catch {
                                try? await operations.complete(
                                    id: receipt.operationId, state: .failed,
                                    checkpoint: "pull-failed", resultJSON: failure(error),
                                    errorCode: errorCode(error))
                            }
                        }
                    }
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            },
            APIRoute(method: "GET", pathPattern: "/v1/images") { request in
                do {
                    return .jsonObject(status: 200, [
                        "items": try await images.cachedImages().map { try encodedObject($0) },
                        "nextCursor": NSNull(),
                    ], headers: ["X-Request-ID": request.requestID])
                } catch { return map(error, request) }
            },
        ]
        if let preparation {
            routes.append(APIRoute(
                method: "POST", pathPattern: "/v1/images/prune",
                bodyPolicy: .json(allowedTopLevelKeys: []), allowsIdempotencyKey: true
            ) { request in
                do {
                    let receipt = try await operations.accept(
                        kind: "image.prune", scope: "POST /v1/images/prune", request: request)
                    if !receipt.replayed {
                        Task {
                            do {
                                let result = try await preparation.prune()
                                try await operations.complete(
                                    id: receipt.operationId, state: .succeeded,
                                    checkpoint: "prune-complete",
                                    resultJSON: try JSONEncoder.sorted.encode(result))
                            } catch {
                                try? await operations.complete(
                                    id: receipt.operationId, state: .failed,
                                    checkpoint: "prune-failed", errorCode: errorCode(error))
                            }
                        }
                    }
                    return .json(status: 202, receipt, headers: [
                        "Location": "/v1/operations/\(receipt.operationId)",
                        "X-Request-ID": request.requestID,
                    ])
                } catch { return map(error, request) }
            })
        }
        return routes
    }

    /// S04A2B1: at startup, before anything is served. A pull or a prune runs
    /// in a task that a manager crash ends, and nothing resumes it, so it
    /// fails with a reason instead of staying pending (a keyed retry would
    /// get the stuck receipt back). Returns how many it failed.
    public static func recover(operations: OperationService, state: StateStore) async throws -> Int {
        let interrupted = try await state.nonterminalOperations(kinds: ["image.pull", "image.prune"])
        for operation in interrupted {
            let pull = operation.kind == "image.pull"
            try await operations.complete(
                id: operation.id, state: .failed, checkpoint: "interrupted",
                resultJSON: reason("the manager restarted during the \(pull ? "pull" : "prune"); "
                                   + "run the command again"),
                errorCode: pull ? "IMAGE_PULL_INTERRUPTED" : "IMAGE_PRUNE_INTERRUPTED")
        }
        return interrupted.count
    }

    /// S04A2B1: why a pull failed, when the code alone doesn't say what to do
    /// (W10B's `result.reason`, which `--wait` prints after the code).
    static func failure(_ error: Error) -> Data? {
        guard case .extractorFailed(let how)? = error as? ImageError else { return nil }
        return reason("the image helper failed (\(how)); run the command again")
    }

    private static func reason(_ text: String) -> Data? {
        try? JSONEncoder.sorted.encode(["reason": text])
    }

    public static func errorCode(_ error: Error) -> String {
        if error is URLError { return "REGISTRY_ERROR" }
        #if !canImport(Darwin)
        // L06C: the Linux transport's failures are macOS's URLError cases.
        if error is RegistryTransportError { return "REGISTRY_ERROR" }
        #endif
        if error is StrictJSONError || error is DecodingError { return "IMAGE_INCOMPATIBLE" }
        if let credential = error as? CredentialStoreError {
            switch credential {
            case .approvalPending: return "KEYCHAIN_APPROVAL_PENDING"
            case .accessDenied: return "KEYCHAIN_ACCESS_DENIED"
            // A registry login that does not exist (or was logged out) is not
            // an internal fault (found in W09B4).
            case .notFound: return "NOT_FOUND"
            case .keychain, .invalidMetadata, .unavailable: return "INTERNAL"
            }
        }
        guard let image = error as? ImageError else { return "INTERNAL" }
        switch image {
        case .unsupportedArchitecture: return "UNSUPPORTED_ARCHITECTURE"
        case .unsupportedMediaType, .invalidDescriptor, .digestMismatch, .sizeMismatch:
            return "IMAGE_INCOMPATIBLE"
        case .diffIDMismatch, .extractionRejected: return "IMAGE_INCOMPATIBLE"
        case .unauthorized, .credentialOwnerMismatch: return "UNAUTHORIZED"
        case .responseTooLarge, .imageTooLarge, .tooManyLayers, .credentialTooLarge,
             .expansionLimit:
            return "RESOURCE_EXHAUSTED"
        case .credentialUploadNotFound, .contentUnavailable: return "NOT_FOUND"
        case .credentialUploadExpired: return "UPLOAD_EXPIRED"
        case .credentialUploadConsumed: return "CONFLICT"
        case .insecureRedirect: return "INSECURE_REDIRECT"
        case .httpStatus: return "REGISTRY_ERROR"
        case .invalidChallenge: return "REGISTRY_AUTH_INVALID"
        case .invalidReference: return "INVALID_ARGUMENT"
        case .filesystem: return "INTERNAL"
        case .preparationTimeout: return "PREPARATION_TIMEOUT"
        case .extractorFailed: return "IMAGE_PREPARATION_FAILED"
        case .unsupportedCapability: return "UNSUPPORTED_CAPABILITY"
        }
    }

    private static func map(_ error: Error, _ request: APIRequest) -> APIResponse {
        if !(error is ImageError) && !(error is CredentialStoreError) {
            return ControlAPI.map(error, request: request)
        }
        let code = errorCode(error)
        let status: Int
        switch code {
        case "NOT_FOUND": status = 404
        case "CONFLICT": status = 409
        case "UNAUTHORIZED", "KEYCHAIN_ACCESS_DENIED": status = 403
        case "KEYCHAIN_APPROVAL_PENDING": status = 503
        case "RESOURCE_EXHAUSTED": status = 413
        case "UPLOAD_EXPIRED": status = 410
        case "INTERNAL": status = 500
        case "UNSUPPORTED_CAPABILITY": status = 501
        default: status = 400
        }
        return .failure(
            status: status, code: code, message: "The image request could not be completed.",
            retryable: code == "REGISTRY_ERROR" || code == "KEYCHAIN_APPROVAL_PENDING",
            requestID: request.requestID)
    }

    private static func invalid(_ request: APIRequest) -> APIResponse {
        .failure(status: 400, code: "INVALID_ARGUMENT", message: "The request is invalid.",
                 retryable: false, requestID: request.requestID)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try BoundedJSON.object(data) as? [String: Any] else {
            throw ImageError.invalidDescriptor
        }
        return value
    }

    private static func encodedObject<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder.sorted.encode(value))
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
