import Darwin
import Foundation
import KoalaCore
import KoalaStorage

private let capacity: Int64 = 128 * 1024 * 1024
private let timestamp = "2026-10-03T00:00:00.000Z"

private struct Inspection: Codable {
    let disks: [DiskSnapshot]
    let volumes: VolumeList
    let files: [String]
}

private struct LeaseReport: Codable {
    let directLeaseHeld: Bool
    let hardlinkRejected: Bool
    let symlinkRejected: Bool
    let identity: String
}

private struct Action {
    let checkpoint: StorageCheckpoint?
    let fault: StorageFaultPoint?

    init(_ value: String) throws {
        if value == "none" { checkpoint = nil; fault = nil; return }
        if value.hasPrefix("crash:"),
           let parsed = StorageCheckpoint(rawValue: String(value.dropFirst(6))) {
            checkpoint = parsed; fault = nil; return
        }
        if value.hasPrefix("fault:"),
           let parsed = StorageFaultPoint(rawValue: String(value.dropFirst(6))) {
            checkpoint = nil; fault = parsed; return
        }
        throw StorageError.filesystem("invalid fixture action")
    }
}

@main struct Main {
    static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            let payload = ["error": String(describing: error),
                           "type": String(reflecting: type(of: error))]
            if let value = try? JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys]) {
                FileHandle.standardOutput.write(value + Data([0x0a]))
            }
            FileHandle.standardError.write(Data("koala-storage-fixture: \(error)\n".utf8))
            if case StorageError.hostSpaceExhausted = error { exit(75) }
            if case StorageError.diskBusy = error { exit(73) }
            exit(70)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first else { usage() }
        switch command {
        case "create":
            guard arguments.count == 8, let bytes = Int64(arguments[5]) else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            try await ensureOperation(store, id: arguments[6], kind: "volume-create")
            let service = try makeService(
                root: arguments[2], state: store, action: Action(arguments[7]))
            try writeJSON(try await service.createVolume(
                id: arguments[3], name: arguments[4], capacityBytes: bytes,
                operationID: arguments[6]))
        case "delete":
            guard arguments.count == 6 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            try await ensureOperation(store, id: arguments[4], kind: "volume-delete")
            let service = try makeService(
                root: arguments[2], state: store, action: Action(arguments[5]))
            try await service.deleteVolume(id: arguments[3], operationID: arguments[4])
            try writeJSON(try await store.disk(id: arguments[3]))
        case "recover":
            guard arguments.count == 3 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            let service = try DiskStorageService(
                root: URL(fileURLWithPath: arguments[2]), state: store)
            try await service.reconcile()
            try await inspect(store: store, service: service)
        case "inspect":
            guard arguments.count == 3 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            let service = try DiskStorageService(
                root: URL(fileURLWithPath: arguments[2]), state: store)
            try await inspect(store: store, service: service)
        case "seed-vm":
            guard arguments.count == 4 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            try await seedVM(store, vmID: arguments[2], operationID: arguments[3])
            try writeJSON(try await store.vm(id: arguments[2]))
        case "create-writable":
            guard arguments.count == 7 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            try await ensureOperation(store, id: arguments[5], kind: "writable-create")
            let service = try makeService(
                root: arguments[2], state: store, action: Action(arguments[6]))
            try writeJSON(try await service.createWritableDisk(
                id: arguments[3], vmID: arguments[4], capacityBytes: capacity,
                operationID: arguments[5]))
        case "delete-writable":
            guard arguments.count == 6 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            try await ensureOperation(store, id: arguments[4], kind: "writable-delete")
            let service = try makeService(
                root: arguments[2], state: store, action: Action(arguments[5]))
            try await service.deleteWritableDisk(id: arguments[3], operationID: arguments[4])
            try writeJSON(try await store.disk(id: arguments[3]))
        case "attach":
            guard arguments.count == 6 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            let service = try DiskStorageService(
                root: URL(fileURLWithPath: arguments[2]), state: store)
            try await service.attachVolume(
                id: arguments[3], vmID: arguments[4], destination: arguments[5], readOnly: false)
            try writeJSON(try await store.disk(id: arguments[3]))
        case "detach":
            guard arguments.count == 5 else { usage() }
            let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
            let service = try DiskStorageService(
                root: URL(fileURLWithPath: arguments[2]), state: store)
            try await service.detachVolume(id: arguments[3], vmID: arguments[4])
            try writeJSON(try await store.disk(id: arguments[3]))
        case "lease-test":
            guard arguments.count == 5 else { usage() }
            try await leaseTest(state: arguments[1], storage: arguments[2],
                                diskID: arguments[3], aliases: arguments[4])
        case "hold-lock":
            guard arguments.count == 4 else { usage() }
            let disk = URL(fileURLWithPath: arguments[1])
                .appendingPathComponent("volumes/\(arguments[2])/data.ext4")
            let descriptor = open(disk.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw StorageError.diskBusy(arguments[2])
            }
            try Data("ready\n".utf8).write(
                to: URL(fileURLWithPath: arguments[3]), options: .atomic)
            while true { pause() }
        default: usage()
        }
    }

    private static func makeService(
        root: String, state: StateStore, action: Action
    ) throws -> DiskStorageService {
        try DiskStorageService(
            root: URL(fileURLWithPath: root), state: state,
            checkpointHandler: { checkpoint in
                if checkpoint == action.checkpoint { Darwin._exit(86) }
            }, faultHandler: { point in
                if point == action.fault {
                    throw StorageError.filesystem("injected \(point.rawValue) failure")
                }
            })
    }

    private static func ensureOperation(_ store: StateStore, id: String, kind: String) async throws {
        do { _ = try await store.operation(id: id) }
        catch {
            _ = try await store.acceptOperation(OperationAcceptance(
                id: id, kind: kind, createdAt: timestamp))
        }
    }

    private static func seedVM(_ store: StateStore, vmID: String, operationID: String) async throws {
        _ = try await store.createVM(VMCreation(
            id: vmID, name: "fixture-\(vmID.prefix(8))", mode: .environment,
            cleanupPolicy: .retain, normalizedSpec: Data("{}".utf8),
            imageDigest: "sha256:" + String(repeating: "1", count: 64),
            runtimeDigest: "sha256:" + String(repeating: "2", count: 64),
            profileID: "lean", operationID: operationID, createdAt: timestamp))
        try await store.markVMStopped(vmID)
    }

    private static func inspect(store: StateStore, service: DiskStorageService) async throws {
        let root = await service.root
        let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var files: [String] = []
        while let item = enumerator?.nextObject() as? URL {
            var info = stat()
            if lstat(item.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                files.append(String(item.path.dropFirst(root.path.count + 1)))
            }
        }
        try writeJSON(Inspection(
            disks: try await store.disks(includeDeleted: true),
            volumes: try await service.volumesView(), files: files.sorted()))
    }

    private static func leaseTest(
        state: String, storage: String, diskID: String, aliases: String
    ) async throws {
        let store = try StateStore(root: URL(fileURLWithPath: state))
        let service = try DiskStorageService(root: URL(fileURLWithPath: storage), state: store)
        let snapshot = try await store.disk(id: diskID)
        let lease = try await service.acquireFileLease(diskID: diskID)
        let aliasRoot = URL(fileURLWithPath: aliases)
        try FileManager.default.createDirectory(at: aliasRoot, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: storage).appendingPathComponent(snapshot.relativePath)
        let hard = aliasRoot.appendingPathComponent("hard.ext4")
        let symbolic = aliasRoot.appendingPathComponent("symbolic.ext4")
        try? FileManager.default.removeItem(at: hard); try? FileManager.default.removeItem(at: symbolic)
        guard link(source.path, hard.path) == 0, symlink(source.path, symbolic.path) == 0 else {
            throw StorageError.filesystem("create aliases")
        }
        let hardFD = open(hard.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        let hardRejected = hardFD >= 0 && flock(hardFD, LOCK_EX | LOCK_NB) != 0
        if hardFD >= 0 { close(hardFD) }
        let symbolicFD = open(symbolic.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if symbolicFD >= 0 { close(symbolicFD) }
        _ = lease
        try writeJSON(LeaseReport(
            directLeaseHeld: true, hardlinkRejected: hardRejected,
            symlinkRejected: symbolicFD < 0, identity: snapshot.fileIdentity ?? ""))
    }

    private static func writeJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value) + Data([0x0a]))
    }

    private static func usage() -> Never {
        FileHandle.standardError.write(Data("koala-storage-fixture: invalid command\n".utf8))
        exit(64)
    }
}
