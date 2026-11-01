// Moved unchanged from ProductionVZWorker.swift (L01C1): the backend seam
// every platform implements.
import Foundation
import KoalaNetwork

public struct WorkerNetworkAttachment: @unchecked Sendable {
    public let fileHandle: FileHandle
    public let activated: Bool
    private let revokeHandler: @Sendable () async throws -> Void
    public init(
        fileHandle: FileHandle, activated: Bool,
        revoke: (@Sendable () async throws -> Void)? = nil
    ) {
        self.fileHandle = fileHandle; self.activated = activated
        self.revokeHandler = revoke ?? { try fileHandle.close() }
    }
    public func revoke() async throws { try await revokeHandler() }

    public init(
        opened: NetworkSessionOpenResult, activation: NetworkSessionObservation,
        provider: any NetworkSessionProvider
    ) throws {
        guard activation.handle == opened.handle, activation.phase == .active,
              activation.helperAlive else {
            throw WorkerError.invalidPlan("network session is not active")
        }
        fileHandle = opened.packetEndpoint.fileHandle; activated = true
        revokeHandler = { try await provider.closeSession(opened.handle) }
    }
}

/// C09F1: a backend whose running VM can take a new packet endpoint for its
/// network device (`VZNetworkDevice.attachment` is settable while running).
public protocol NetworkReattaching: Sendable {
    func reattachNetwork(fileHandle: FileHandle) async throws
}

/// L07G3: a backend that can tell its running machine has exited on its own
/// (Cloud Hypervisor killed or crashed: containerization's state does not
/// follow the process, so the API socket is asked).
public protocol MachineExitObserving: Sendable {
    func machineExited() async -> Bool
    /// C15: an execution whose guest wrapper exited but whose result could
    /// not be read (the guest's disk full or damaged), or nil.
    func unrecordedResult() async -> String?
}

public protocol VirtualMachineBackend: Sendable {
    func boot(
        plan: WorkerLaunchPlan, serialOutput: FileHandle,
        network: WorkerNetworkAttachment?
    ) async throws
    func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws
    func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws
    func forceStop() async throws
    func observedState() async throws -> String
}

/// C21: a backend whose last readiness check found the guest ready but
/// degraded: the failed units that aren't Koala's, or nil.
public protocol GuestReadinessNoting: Sendable {
    func readinessNote() async -> String?
}

/// L01C1: the host's virtual machine backend: VZ on macOS. Linux has none
/// until the Cloud Hypervisor backend (L07), so there every operation refuses.
public func defaultVirtualMachineBackend() -> any VirtualMachineBackend {
    #if canImport(Virtualization)
    ContainerizationBackend()
    #else
    UnavailableVirtualMachineBackend()
    #endif
}

/// L01C1: a backend for a host with no virtual machine support yet.
public struct UnavailableVirtualMachineBackend: VirtualMachineBackend {
    public static let reason = "no virtual machine backend on this host yet"

    public init() {}

    public func boot(plan: WorkerLaunchPlan, serialOutput: FileHandle, network: WorkerNetworkAttachment?) async throws {
        throw WorkerError.backend(Self.reason)
    }

    public func verifyReadiness(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        throw WorkerError.backend(Self.reason)
    }

    public func gracefulStop(profile: WorkerProfile, timeoutSeconds: Int) async throws {
        throw WorkerError.backend(Self.reason)
    }

    public func forceStop() async throws { throw WorkerError.backend(Self.reason) }

    public func observedState() async throws -> String { throw WorkerError.backend(Self.reason) }
}
