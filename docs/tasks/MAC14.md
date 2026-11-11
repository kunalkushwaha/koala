# MAC14: build and package on Xcode 27.2 / Swift 6.4.2

Status: Complete (Mac); Linux told the pin is the Mac's (#414)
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

- [x] AC1: `swift build --build-system native` builds every product on Xcode
  27.2, and `Package.resolved` doesn't change.
- [x] AC2: `swift test --build-system native --no-parallel` passes on Xcode
  27.2.
- [x] AC3: `scripts/package-release.sh` produces a release archive (RESULT:
  PASS) on Xcode 27.2. The packaged build installs, and a lean VM is created,
  runs one `koala exec`, stops and is removed.
- [x] AC4: the release `koala-broker` is no larger than rc.2's (about 1.2 MB)
  and has no `KoalaSecretFiles` or SwiftNIO symbols. Packaging's guard refuses
  a broker built with `swiftbuild` (mutation check).
- [x] AC5: `validate_f01.py --installed-tools` passes on this Mac against the
  new pin.
- [x] AC6: no shared runtime code changes (`Package.swift` and `Sources/`
  except one test fixture are as on main). Linux is told the pin is the
  Mac's.

## Test

Mac, macOS 27.2.1, Apple M5 Pro, Xcode 27.2 (27B52), Swift 6.4.2
(`swiftlang-6.4.2.1.9`), at `d9a7560`.

- **AC1:** `swift build --build-system native` builds every product. `Package.swift`
  and `Package.resolved` are as on `eb4298f`.
- **AC2:** `swift test --build-system native --no-parallel`: **963 passed**, no
  failures.
- **AC5:** `validate_f01.py --installed-tools`: `F01 configuration validation
  passed`.
- **The fixture:** its six string literals are the same, in the same order, as on
  `eb4298f` (compared by script), so the JSON is unchanged. On `eb4298f` this
  Xcode refuses the expression ("unable to type-check this expression in
  reasonable time").

## Verify

Packaged `0.1.0-mac14.665c941` (`RESULT: PASS (6 passed, 0 failed)`; `PASS
koala-broker: no unused SwiftNIO (1161744 bytes)`).

- **AC3:** installed over rc.2, then restored.
  - A lean `busybox:1.36` VM was created and started.
  - `koala exec … -- uname -m` printed `aarch64`, exit 0.
  - The VM stopped and was removed.
  - `system install` reported "Every broker policy loaded".
- **AC4:** the shipped binaries against rc.2's (built with Xcode 26.6):

| binary | rc.2 bytes | MAC14 bytes | `KoalaSecretFiles` / SwiftNIO symbols in MAC14 |
|---|---|---|---|
| `koala` | 23,306,432 | 23,054,880 | as before |
| `koala-transfer` | 89,824 | 71,824 | 0 / 0 |
| `koala-manager` | 64,979,888 | 64,767,200 | as before |
| `koala-broker` | 1,195,552 | 1,161,744 | **0 / 0** |

  **Mutation check:** packaging's guard run under the script's own `set -euo
  pipefail` against a broker built with `swiftbuild` (10,792,960 bytes):
  `FAIL koala-broker: links SwiftNIO, which it doesn't use`, exit 1. Against
  MAC14's: PASS.
- **AC6:** no runtime source changes (`git diff eb4298f -- Package.swift
  Sources/` touches only the test fixture). `toolchains.json`'s Swift and Xcode
  pins are the Mac's, so Linux's build image doesn't change. Linux is told on
  #414.

Evidence (Mac): `.artifacts/mac14/` (test2.out, package3.log, smoke.txt,
guard-test.sh).

## Review

Self-review: no separate reviewer was assigned.

- **F1 (design, fixed):** the first design made `KoalaBroker`'s dependency on
  `KoalaSecretFiles` unconditional. That linked, but it grew the sandboxed
  broker from 1.2 MB to 10.5 MB, because `KoalaSecretFiles` brings `KoalaAPI`,
  `KoalaCore` and SwiftNIO.
  - Found in Verify, by comparing the binaries with rc.2's.
  - The user: "I dont want to increase size of helper".
  - The design now uses the `native` build system, and `Package.swift` doesn't
    change.
- **F2 (fixed):** the guard was first written as `nm … | grep -q NIOCore`.
  Under the script's `pipefail`, `grep -q` ends the pipe early, `nm` gets
  SIGPIPE, and the `if` reads that as false, so a broker with SwiftNIO passed.
  Reproduced, then fixed: `nm` runs on its own and `grep -c` reads all of it.
  Re-tested both ways (Verify).
- **F3 (fixed):** the developer guide's new bullet had taken the next line from
  the pin bullet.
- **Open, out of scope (findings):**
  - SwiftPM will remove `native`. Before then, the broker's Linux-only
    dependency needs a shape that `swiftbuild` links, and links leanly; that
    is a task of its own.
  - About 120 per-task harnesses call `swift build`/`swift test` without
    `--build-system native`. Each gets it when next run on the Mac.
- **Security:** no runtime code changed. The sandboxed broker is the same size
  as before or smaller, and packaging now refuses one that grows with unused
  modules.
