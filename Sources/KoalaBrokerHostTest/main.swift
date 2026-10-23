// L08D6: koala-broker-host-test (test only, Linux; never packaged). B01A1's
// driver starts it where the Mac starts koala-broker, with the same arguments:
//
//   koala-broker-host-test --policies DIR --audit FILE --keychain PATH
//
// On Linux koala-broker reads credentials only from its own encrypted store
// and refuses to run unconfined. So this imports the file keychain's broker
// items (L08D4's Linux form: service dev.koala.broker-credential.v1, by
// account) into a new store beside it (PATH.store), through the broker's own
// BrokerCredential.store; creates the audit file if missing; confines itself
// with the broker's production profile plus this mode's policies directory and
// audit file (brokerHostTestConfinement); and execs koala-broker, beside it,
// in place: the driver's PID is the broker's, and descriptors 2 and 3 stay.
// Any failure exits 70 without running the broker, with one line on stderr.
#if os(Linux)
import Foundation
import Glibc
import KoalaBroker
@_spi(Testing) import KoalaNetwork
import KoalaSystem

func refuse(_ message: String) -> Never {
    FileHandle.standardError.write(Data("koala-broker-host-test: \(message)\n".utf8))
    exit(70)
}

var options: [String: String] = [:]
var rest = Array(CommandLine.arguments.dropFirst())
while rest.count >= 2, ["--policies", "--audit", "--keychain"].contains(rest[0]), options[rest[0]] == nil {
    options[rest[0]] = rest[1]
    rest.removeFirst(2)
}
guard rest.isEmpty, let policies = options["--policies"], let audit = options["--audit"],
      let keychain = options["--keychain"], [policies, audit, keychain].allSatisfy({ $0.hasPrefix("/") }) else {
    refuse("usage: koala-broker-host-test --policies /DIR --audit /FILE --keychain /PATH")
}
let broker = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("koala-broker").path
guard access(broker, X_OK) == 0 else { refuse("no koala-broker beside this program (\(broker))") }

/// The file keychain's items: a private JSON file (koala-broker-fixture).
func keychainItems(_ path: String) -> [(account: String, secret: [UInt8])] {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { refuse("keychain: \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == geteuid(),
          status.st_mode & 0o077 == 0, status.st_size <= 1 << 20 else { refuse("keychain is not a private file") }
    guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["version"] as? Int == 1, let items = root["items"] as? [[String: Any]] else {
        refuse("keychain is not readable")
    }
    return items.compactMap { item in
        guard item["service"] as? String == BrokerCredential.credentialService,
              let account = item["account"] as? String, let encoded = item["secret"] as? String,
              let secret = Data(base64Encoded: encoded) else { return nil }
        return (account, [UInt8](secret))
    }
}

// The store beside the keychain (made only once the keychain has been read),
// written as the broker writes it.
var items = keychainItems(keychain)
let store = keychain + ".store"
guard mkdir(store, 0o700) == 0 else { refuse("store \(store): \(String(cString: strerror(errno)))") }
let credentialRoot = store + "/credentials", keyPath = store + "/key/credential.key"
BrokerCredential.configure(root: credentialRoot, key: keyPath)
for index in items.indices {
    do { try BrokerCredential.store(name: items[index].account, value: items[index].secret, keychain: nil) } catch {
        refuse("store \(items[index].account): \(error)")
    }
    items[index].secret.withUnsafeMutableBytes { if let base = $0.baseAddress { explicit_bzero(base, $0.count) } }
}

// The audit file exists before the profile names it (Landlock opens it).
let auditFD = open(audit, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
guard auditFD >= 0 else { refuse("audit \(audit): \(String(cString: strerror(errno)))") }
close(auditFD)

let confinement = brokerHostTestConfinement(
    helper: broker, policies: policies, audit: audit,
    credentials: (root: credentialRoot, keyDirectory: (keyPath as NSString).deletingLastPathComponent))
let words = [broker, "--policies", policies, "--audit", audit,
             "--credentials", credentialRoot, "--credential-key", keyPath]
var argv = words.map { strdup($0) as UnsafeMutablePointer<CChar>? } + [nil]
var envp: [UnsafeMutablePointer<CChar>?] = []
var entry = environ
while let value = entry.pointee { envp.append(strdup(value)); entry += 1 }
envp.append(nil)
let failure = execConfined(broker, argv, envp, confinement: confinement)
refuse("koala-broker did not start: \(String(cString: strerror(failure)))")
#else
import Foundation
FileHandle.standardError.write(Data("koala-broker-host-test is Linux only\n".utf8))
exit(70)
#endif
