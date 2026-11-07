import Foundation
import Testing
import KoalaRuntimeBundle
@testable import KoalaRuntime

// C35 (#320): a runtime file that fails its check is named, instead of
// "runtime operation failed".
@Test func aRuntimeFileThatFailsItsCheckIsNamedWithTheFix() {
    #expect(ProductionWorkerRuntime.stableReason(RuntimeBundleError.corrupt)
            == "a file of the VM's runtime is damaged (it no longer matches its digest); nothing was started. "
            + "Fix: koala system install")
    #expect(ProductionWorkerRuntime.stableReason(RuntimeBundleError.notFound).hasSuffix("nothing was started"))
    #expect(ProductionWorkerRuntime.stableReason(RuntimeBundleError.untrusted).contains("key koala trusts"))
    for error: Error in [RuntimeBundleError.corrupt, RuntimeBundleError.notFound, RuntimeBundleError.untrusted] {
        #expect(ProductionWorkerRuntime.stableReason(error).utf8.count <= 250)
    }
    #expect(ProductionWorkerRuntime.stableReason(CocoaError(.fileReadUnknown)) == "runtime operation failed")
}
