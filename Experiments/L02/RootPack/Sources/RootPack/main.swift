// L02C2 (ADR 0006): packs the full root on Linux with F08's calls.
//
// (No extract-agent: EXT4Reader.readFile in 0.47.0 drops the holes of sparse
// files, and upstream's initfs stores vminitd sparse; build-full-root.sh uses
// debugfs and checks the result against L02A's build. L02C3 finding.)
//   RootPack pack ROOT_TAR OUT_EXT4 MIB LOCK_OUT
//       an ext4 of at least MIB MiB from the tar (pax, uncompressed), then the
//       image's /usr/share/koala-package-lock.txt read back into LOCK_OUT
// L05C (the Linux runtime build), as F02 makes the lean files:
//   RootPack layers OUT_EXT4 MIB LAYER_TAR_GZ...
//       an ext4 of at least MIB MiB from gzip OCI layers in order (the lean base)
//   RootPack empty OUT_EXT4 MIB
//       an empty ext4 of at least MIB MiB (the writable template)
import ContainerizationEXT4
import Foundation
import SystemPackage

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("RootPack: \(message)\n".utf8))
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "pack" where args.count == 5:
        guard let mib = UInt64(args[3]) else { fail("MIB must be a number") }
        let formatter = try EXT4.Formatter(FilePath(args[2]), minDiskSize: mib * 1024 * 1024, journal: .default)
        try await formatter.unpack(source: URL(fileURLWithPath: args[1]), format: .paxRestricted, compression: .none)
        // C23 (#284): `docker export` leaves /.dockerenv, and the guest's
        // systemd then skips its shutdown sync as a container's would.
        try formatter.unlink(path: FilePath("/.dockerenv"))
        try formatter.close()
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(args[2]))
        if reader.exists(FilePath("/.dockerenv")) { fail("/.dockerenv is still in the root") }
        let lock = try reader.readFile(at: FilePath("/usr/share/koala-package-lock.txt"))
        guard !lock.isEmpty else { fail("empty /usr/share/koala-package-lock.txt") }
        try lock.write(to: URL(fileURLWithPath: args[4]), options: .atomic)
    case "layers" where args.count >= 4:
        guard let mib = UInt64(args[2]) else { fail("MIB must be a number") }
        let formatter = try EXT4.Formatter(FilePath(args[1]), minDiskSize: mib * 1024 * 1024, journal: .default)
        for layer in args[3...] {
            try await formatter.unpack(source: URL(fileURLWithPath: layer), format: .paxRestricted, compression: .gzip)
        }
        try formatter.close()
    case "empty" where args.count == 3:
        guard let mib = UInt64(args[2]) else { fail("MIB must be a number") }
        let formatter = try EXT4.Formatter(FilePath(args[1]), minDiskSize: mib * 1024 * 1024, journal: .default)
        try formatter.close()
    default:
        fail("usage: RootPack pack ROOT_TAR OUT_EXT4 MIB LOCK_OUT | layers OUT_EXT4 MIB LAYER_TAR_GZ... | empty OUT_EXT4 MIB")
    }
} catch {
    fail("\(error)")
}
