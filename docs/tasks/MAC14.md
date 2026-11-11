# MAC14: build and package on Xcode 27.2 / Swift 6.4.2

Status: Design
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-11. #445. The user: the Mac fixes it, and the
Mac pin moves to Xcode 27.2 / Swift 6.4.2.
Dependencies: [F01](F01.md), [R02A](R02A.md)
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

Xcode on the Mac updated from 26.6 to 27.2 (Swift 6.3.3 → 6.4.2, macOS SDK
27.2). `main` `eb4298f` doesn't build with it (#445):

1. **`koala` doesn't link** under SwiftPM 6.4's default build system,
   `swiftbuild`. The `KoalaSecretFiles` symbols that `KoalaImage` uses are
   missing.
   - `KoalaImage` depends on `KoalaSecretFiles` on every platform.
     `KoalaBroker` depends on it only on Linux
     (`.target(name: "KoalaSecretFiles", condition: .when(platforms: [.linux]))`).
   - Under `swiftbuild`, the CLI's link then leaves the module out on macOS. The
     `native` build system links it, but SwiftPM says that system is deprecated
     and will be removed.
2. **A test fixture no longer type-checks in time.**
   `KoalaRuntimeResolverFixture`'s `spec(profile:digest:)` joins six
   interpolated literals with `+` inside `Data((…).utf8)`.
3. **`package-release.sh` reads the products from
   `$BUILD/arm64-apple-macosx/release`.** `swiftbuild` writes them to
   `$BUILD/out/Products/Release`, so packaging would fail after the build.
4. **The pin is gone.** `config/toolchains.json` pins Xcode 26.6 (17F113) /
   Swift 6.3.3, and `validate_f01.py` checks it. Xcode 26.6 was replaced in
   place.

## Design

- **`Package.swift`:** `KoalaBroker` depends on `KoalaSecretFiles` on every
  platform.
  - Linux: no change, since it already depended on it there.
  - macOS: the broker's sources still import it only under `#if os(Linux)`, so
    nothing in the broker uses it. Verify checks that the release
    `koala-broker` gains no `KoalaSecretFiles` symbol (dead-stripped).
- **The fixture:** the same JSON, built from three `let`s. It is test code
  only, and the output is byte-identical.
- **`package-release.sh`:** the products' directory comes from
  `swift build … -c release --show-bin-path`, which is right under either build
  system. There is no other change to the script.
- **The pin:** `config/toolchains.json` becomes Swift 6.4.2, Xcode 27.2, build
  27B52.
  - `CONTRIBUTING.md` and `docs/developer-guide.md` say the Mac builds with it.
  - Linux keeps its pinned Swift 6.3.3 image (by digest, in its own scripts).
  - The macOS deployment target stays 26.
- **Out of scope, recorded as a finding:** about 120 per-task harnesses under
  `scripts/` read `.build/arm64-apple-macosx/{debug,release}` directly.
  - `swiftbuild` keeps the `.build/debug` and `.build/release` links, but not
    the triple directory.
  - Each harness is fixed when it is next run on the Mac. None of them is on
    the release path.

## Acceptance criteria

- [ ] AC1: `swift build` (the default `swiftbuild`) builds every product of
  `main` with Xcode 27.2, and `Package.resolved` doesn't change.
- [ ] AC2: `swift test --no-parallel` passes on Xcode 27.2.
- [ ] AC3: `scripts/package-release.sh` produces a release archive (RESULT:
  PASS) on Xcode 27.2. The packaged build installs, and a lean VM is created,
  runs one `koala exec`, stops and is removed.
- [ ] AC4: the release `koala-broker` has no `KoalaSecretFiles` symbol, as
  before the dependency change.
- [ ] AC5: `validate_f01.py` passes on this Mac against the new pin.
- [ ] AC6: shared code (`Package.swift`): Linux evidence requested (its
  pinned 6.3.3 build and `check-linux`).
