import Foundation

/// L01C2, L06B: the host's executable verifier and process-identity reader.
/// macOS checks code signatures and reads `proc_pidinfo`
/// (`ProcessIdentity.swift`); Linux checks the executable's SHA-256 and reads
/// `/proc/<pid>/stat` with the boot ID (`LinuxProcessChecks.swift`).
public func defaultWorkerExecutableVerifier() -> any WorkerExecutableVerifying {
    #if canImport(Darwin)
    SecurityWorkerExecutableVerifier()
    #else
    DigestWorkerExecutableVerifier()
    #endif
}

public func defaultWorkerProcessIdentityReader() -> any WorkerProcessIdentityReading {
    #if canImport(Darwin)
    DarwinWorkerProcessIdentityReader()
    #else
    LinuxWorkerProcessIdentityReader()
    #endif
}

/// L01C2: why a worker cannot run on a host without worker confinement.
public let workerConfinementUnavailable = "worker confinement is not available on this host yet"
