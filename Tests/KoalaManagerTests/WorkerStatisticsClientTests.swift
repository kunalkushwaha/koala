import Foundation
import KoalaWorker
import Testing
@testable import KoalaManager

// W17B: the manager never fails a stats request because of a worker.

@Test func anUnreachableWorkerGivesUnavailableGuestFigures() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("w17b-\(UUID().uuidString)")
    let handle = ManagedWorkerHandle(
        runID: "run-1", workerInstanceID: "worker-1", pid: getpid(), processStartIdentity: "test",
        controlSocket: root.appendingPathComponent("control.sock"), journal: root.appendingPathComponent("journal"),
        reconnectSecret: Data(repeating: 4, count: 32))
    let answer = await UnixWorkerControlClient().statistics(handle)
    #expect(answer == .unavailable(
        "the VM's worker did not answer (restart the VM if Koala was upgraded while it ran)"))
}

@Test func theWorkersFiguresAreCheckedAgain() {
    let fine = GuestStatistics.reported(memoryBytes: 9, memoryLimitBytes: 99, cpuMicroseconds: 1, processes: 2)
    #expect(UnixWorkerControlClient.checked(fine) == fine)
    let decoded = try! JSONDecoder().decode(GuestStatistics.self, from: Data(
        #"{"available":true,"memoryBytes":-5,"cpuMicroseconds":1,"processes":1}"#.utf8))
    #expect(UnixWorkerControlClient.checked(decoded) == .unavailable("the guest reported an impossible value"))
    let partial = try! JSONDecoder().decode(GuestStatistics.self, from: Data(#"{"available":true}"#.utf8))
    #expect(!UnixWorkerControlClient.checked(partial).available)
    let long = try! JSONDecoder().decode(GuestStatistics.self, from: Data(
        ("{\"available\":false,\"reason\":\"" + String(repeating: "x", count: 500) + "\"}").utf8))
    #expect(UnixWorkerControlClient.checked(long).reason?.count == 120)
}
