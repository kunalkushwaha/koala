import Foundation

/// L01C2: the host's executable verifier and process-identity reader. macOS
/// checks code signatures and reads `proc_pidinfo` (`ProcessIdentity.swift`).
/// Linux has neither yet (L06: SHA-256 against the package manifest, and
/// `/proc/<pid>/stat` with a pidfd), so there both refuse.
public func defaultWorkerExecutableVerifier() -> any WorkerExecutableVerifying {
    #if canImport(Darwin)
    SecurityWorkerExecutableVerifier()
    #else
    UnavailableWorkerExecutableVerifier()
    #endif
}

public func defaultWorkerProcessIdentityReader() -> any WorkerProcessIdentityReading {
    #if canImport(Darwin)
    DarwinWorkerProcessIdentityReader()
    #else
    UnavailableWorkerProcessIdentityReader()
    #endif
}

/// L01C2: why a worker cannot run on a host without worker confinement.
public let workerConfinementUnavailable = "worker confinement is not available on this host yet"

public struct UnavailableWorkerExecutableVerifier: WorkerExecutableVerifying {
    public init() {}
    public func verify(executable: URL, identifier: String) throws {
        throw RuntimeProcessError.codeIdentity("executable verification is not available on this host yet")
    }
}

public struct UnavailableWorkerProcessIdentityReader: WorkerProcessIdentityReading {
    public init() {}
    public func identity(pid: Int32) throws -> String? {
        throw RuntimeProcessError.process("process identity is not available on this host yet")
    }
}
