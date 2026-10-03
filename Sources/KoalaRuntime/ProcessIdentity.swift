import Darwin
import Foundation
import Security

public struct DarwinWorkerProcessIdentityReader: WorkerProcessIdentityReading {
    public init() {}

    public func identity(pid: Int32) throws -> String? {
        guard pid > 0 else { return nil }
        var information = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        errno = 0
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, Int32(size))
        if read == size {
            return "\(information.pbi_start_tvsec):\(information.pbi_start_tvusec)"
        }
        if kill(pid, 0) != 0 && errno == ESRCH { return nil }
        throw RuntimeProcessError.process("process identity unavailable")
    }
}

public struct SecurityWorkerExecutableVerifier: WorkerExecutableVerifying {
    public init() {}

    public func verify(executable: URL, identifier: String) throws {
        guard !identifier.isEmpty, executable.path.hasPrefix("/") else {
            throw RuntimeProcessError.codeIdentity("identifier or path")
        }
        let descriptor = open(executable.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.codeIdentity("open errno \(errno)")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IXUSR != 0,
              executable.resolvingSymlinksInPath().path == executable.standardizedFileURL.path else {
            throw RuntimeProcessError.codeIdentity("unsafe executable")
        }
        var code: SecStaticCode?
        let create = SecStaticCodeCreateWithPath(
            executable as CFURL, SecCSFlags(), &code)
        guard create == errSecSuccess, let code else {
            throw RuntimeProcessError.codeIdentity("create status \(create)")
        }
        let validity = SecStaticCodeCheckValidity(
            code, SecCSFlags(rawValue: kSecCSStrictValidate), nil)
        guard validity == errSecSuccess else {
            throw RuntimeProcessError.codeIdentity("validity status \(validity)")
        }
        var information: CFDictionary?
        let copy = SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard copy == errSecSuccess,
              let values = information as? [String: Any],
              values[kSecCodeInfoIdentifier as String] as? String == identifier else {
            throw RuntimeProcessError.codeIdentity("identifier mismatch")
        }
    }
}
