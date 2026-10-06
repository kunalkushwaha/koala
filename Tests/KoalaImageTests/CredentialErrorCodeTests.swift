import Testing
@testable import KoalaImage

/// W06D/W09B4: credential-store failures have specific API codes; a missing
/// (logged-out) registry login is NOT_FOUND, not INTERNAL.
@Test func credentialStoreErrorsHaveSpecificCodes() {
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.notFound) == "NOT_FOUND")
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.approvalPending) == "KEYCHAIN_APPROVAL_PENDING")
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.accessDenied) == "KEYCHAIN_ACCESS_DENIED")
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.keychain(-1)) == "INTERNAL")
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.invalidMetadata) == "INTERNAL")
}
