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

Revised in Implement (see Review, F1): the first design made `KoalaBroker`'s
dependency on `KoalaSecretFiles` unconditional, and that grew the sandboxed
broker ninefold. The user: "I dont want to increase size of helper".

- **Build with SwiftPM's `native` build system on the Mac.**
  - `package-release.sh` passes `--build-system native` to each `swift build`.
  - `native` is deprecated in SwiftPM 6.4 but still there. Measured on Xcode
    27.2:

| build | release `koala-broker` |
|---|---|
| rc.2 (Xcode 26.6, native) | 1,195,552 bytes |
| Xcode 27.2, `native`, `Package.swift` as on main | 1,166,560 |
| Xcode 27.2, `swiftbuild`, as on main | 10,792,960, and `koala` fails to link |
| Xcode 27.2, either system, the dependency unconditional | 10.5 to 10.9 MB |

  - `swiftbuild` links modules a product never uses (SwiftNIO, `KoalaCore`, …
    into the broker).
  - A direct dependency on `KoalaSecretFiles` from `KoalaCLI` doesn't fix its
    link either.
- **`Package.swift` doesn't change.**
- **A guard in packaging:** `package-release.sh` refuses a `koala-broker` that
  contains SwiftNIO, which it never uses. That way a later switch of build
  system can't grow the broker without anyone noticing.
- **The fixture:** the same JSON, built from three `let`s. It is test code
  only, and the output is byte-identical.
- **The pin:** `config/toolchains.json` becomes Swift 6.4.2, Xcode 27.2, build
  27B52.
  - `CONTRIBUTING.md` and `docs/developer-guide.md` say so, and tell Mac
    developers to pass `--build-system native`.
  - Linux keeps its pinned Swift 6.3.3 image (by digest, in its own scripts).
  - The macOS deployment target stays 26.
- **Out of scope, recorded as findings:**
  - Before SwiftPM removes `native`, the broker's dependencies need a
    restructure that `swiftbuild` links correctly and leanly. That is its own
    task.
  - About 120 per-task harnesses under `scripts/` call `swift build`/`swift
    test` without the flag. With `native` they keep their
    `.build/arm64-apple-macosx/…` paths. Each gets the flag when it is next run
    on the Mac. None is on the release path.

## Acceptance criteria

- [ ] AC1: `swift build --build-system native` builds every product on Xcode
  27.2, and `Package.resolved` doesn't change.
- [ ] AC2: `swift test --build-system native --no-parallel` passes on Xcode
  27.2.
- [ ] AC3: `scripts/package-release.sh` produces a release archive (RESULT:
  PASS) on Xcode 27.2. The packaged build installs, and a lean VM is created,
  runs one `koala exec`, stops and is removed.
- [ ] AC4: the release `koala-broker` is no larger than rc.2's (about 1.2 MB)
  and has no `KoalaSecretFiles` or SwiftNIO symbols. Packaging's guard refuses
  a broker built with `swiftbuild` (mutation check).
- [ ] AC5: `validate_f01.py --installed-tools` passes on this Mac against the
  new pin.
- [ ] AC6: no shared runtime code changes (`Package.swift` and `Sources/`
  except one test fixture are as on main). Linux is told the pin is the
  Mac's.
