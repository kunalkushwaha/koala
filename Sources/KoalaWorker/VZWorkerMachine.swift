// L07D: the VZ half of ContainerizationBackend (moved unchanged from
// ContainerizationVZBackend, L01C1): the VM manager with the balloon device
// and the full profile's kernel command line, the file-handle network device,
// the network reattach on the VM's queue, and VZ's disk attachment check.
// macOS only; excluded on Linux.
import Containerization
import ContainerizationExtras
import Foundation
import KoalaNetwork
@preconcurrency import Virtualization

/// The name macOS callers use: the backend with the VZ machine.
public typealias ContainerizationVZBackend = ContainerizationBackend

extension ContainerizationBackend {
    public init() { self.init(machine: VZWorkerMachine()) }
}

struct VZWorkerMachine: WorkerMachine {
    func validate(plan: WorkerLaunchPlan) throws {
        for disk in plan.diskAttachments {
            do {
                _ = try VZDiskImageStorageDeviceAttachment(
                    url: URL(fileURLWithPath: disk.path), readOnly: disk.readOnly)
            } catch { throw WorkerError.invalidPlan("disk attachment: \(error)") }
        }
    }

    func containerID() -> String { "koala-\(UUID().uuidString.lowercased())" }

    func manager(plan: WorkerLaunchPlan, initialFilesystem: Containerization.Mount) throws -> any VirtualMachineManager {
        WorkerVMM(kernel: URL(fileURLWithPath: plan.kernelPath), initialFilesystem: initialFilesystem,
                  full: plan.profile == .full,
                  // R05B2 on the Mac (MAC09): the runtime's guest protocol says
                  // whether it has koala-init, as CHWorkerMachine reads it.
                  koalaInit: plan.guestProtocolMaximum.major == 1
                      && plan.guestProtocolMaximum.minor >= WorkerBackendChecks.koalaInitProtocolMinor)
    }

    func bootLog(serialOutput: FileHandle) throws -> BootLog { .fileHandle(serialOutput) }

    func interface(network: WorkerNetworkAttachment) throws -> any Interface {
        try WorkerInterface(handle: network.fileHandle)
    }

    /// C09F1: the VM's network device gets the new packet endpoint, with
    /// the boot MTU, on the VM's queue. The old endpoint's peer is gone.
    func reattachNetwork(_ instance: any VirtualMachineInstance, fileHandle: FileHandle) async throws {
        guard let instance = instance as? VZVirtualMachineInstance else {
            throw WorkerError.backend("network reattach: no running VM")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            instance.vmQueue.async {
                guard instance.vzVirtualMachine.state == .running,
                      let device = instance.vzVirtualMachine.networkDevices.first else {
                    continuation.resume(throwing: WorkerError.backend("network reattach: no network device"))
                    return
                }
                let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
                attachment.maximumTransmissionUnit = 1500
                device.attachment = attachment
                continuation.resume()
            }
        }
    }

    func stopped() async {}

    func guestPoweredOff() async -> Bool { false }
}

/// A balloon device; for the full profile systemd's command line; with a
/// runtime that has it, koala-init first (R05B2, MAC09). The command line is
/// WorkerBackendChecks.kernelCommandLine's, shared with Cloud Hypervisor.
private struct WorkerDeviceExtension: VZInstanceExtension {
    let full: Bool
    let koalaInit: Bool

    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>, storageDeviceCount: Int,
        mountsByID: [String: [Containerization.Mount]]
    ) throws {
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        if full || koalaInit {
            guard let loader = config.bootLoader as? VZLinuxBootLoader else {
                throw WorkerError.backend("expected Linux direct boot")
            }
            loader.commandLine = WorkerBackendChecks.kernelCommandLine(
                loader.commandLine, full: full, koalaInit: koalaInit) ?? loader.commandLine
        }
        try config.validate()
    }
}

private struct WorkerVMM: VirtualMachineManager {
    let base: VZVirtualMachineManager
    let full: Bool
    let koalaInit: Bool

    init(kernel: URL, initialFilesystem: Containerization.Mount, full: Bool, koalaInit: Bool) {
        base = VZVirtualMachineManager(
            kernel: Kernel(path: kernel, platform: .linuxArm),
            initialFilesystem: initialFilesystem)
        self.full = full
        self.koalaInit = koalaInit
    }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(WorkerDeviceExtension(full: full, koalaInit: koalaInit))
        return try base.create(config: StandardVMConfig(configuration: configuration))
    }
}

private final class WorkerInterface: Interface, VZInterface, @unchecked Sendable {
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address?
    let ipv6Address: CIDRv6? = nil
    let ipv6Gateway: IPv6Address? = nil
    let macAddress: MACAddress?
    let mtu: UInt32 = 1500
    private let handle: FileHandle

    init(handle: FileHandle) throws {
        self.handle = handle
        ipv4Address = try CIDRv4("192.168.127.2/24")
        ipv4Gateway = try IPv4Address("192.168.127.1")
        macAddress = try MACAddress("5a:94:ef:e4:0c:ee")
    }

    func device() throws -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        guard let address = VZMACAddress(string: "5a:94:ef:e4:0c:ee") else {
            throw WorkerError.backend("invalid static guest MAC")
        }
        device.macAddress = address
        let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: handle)
        attachment.maximumTransmissionUnit = Int(mtu); device.attachment = attachment
        return device
    }
}
