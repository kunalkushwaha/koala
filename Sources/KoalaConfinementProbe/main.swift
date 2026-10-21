// L04B1: a test fixture for KoalaSystemTests. Runs verifyConfined(probe:)
// on its first argument and exits 0 if this process is confined, or prints the
// reason and exits 70. Not installed.
import KoalaSystem

#if os(Linux)
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    print("usage: KoalaConfinementProbe PROBE_PATH")
    exit(2)
}
do {
    try verifyConfined(probe: arguments[1])
    print("confined")
    exit(0)
} catch {
    print("refused: \(error)")
    exit(70)
}
#else
print("KoalaConfinementProbe is Linux only")
exit(2)
#endif
