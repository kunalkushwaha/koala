// L08E3: koala-extractor-host-test (test only, Linux; never packaged). S04's
// driver starts the image extractor itself for its orphan check
// (`koala-image-extractor inspect PLAN_FD RESULT_FD`, from a parent that then
// exits); on Linux the extractor refuses to run unconfined. This program,
// given the extractor's arguments, confines itself with the extractor's
// production profile (ExtractorConfinement, no output disk) and execs
// koala-image-extractor, beside it, in place: the same PID, the same parent,
// the inherited plan and result descriptors. Any failure exits 70 without
// running the extractor, with one line on stderr.
#if os(Linux)
import Foundation
import Glibc
@_spi(Testing) import KoalaImage
import KoalaSystem

func refuse(_ message: String) -> Never {
    FileHandle.standardError.write(Data("koala-extractor-host-test: \(message)\n".utf8))
    exit(70)
}

let extractor = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("koala-image-extractor").path
guard access(extractor, X_OK) == 0 else { refuse("no koala-image-extractor beside this program (\(extractor))") }
let words = [extractor] + CommandLine.arguments.dropFirst()
let argv = words.map { strdup($0) as UnsafeMutablePointer<CChar>? } + [nil]
var envp: [UnsafeMutablePointer<CChar>?] = []
var entry = environ
while let value = entry.pointee { envp.append(strdup(value)); entry += 1 }
envp.append(nil)
let failure = execConfined(extractor, argv, envp, confinement: extractorHostTestConfinement(executable: extractor))
refuse("koala-image-extractor did not start: \(String(cString: strerror(failure)))")
#else
import Foundation
FileHandle.standardError.write(Data("koala-extractor-host-test is Linux only\n".utf8))
exit(70)
#endif
