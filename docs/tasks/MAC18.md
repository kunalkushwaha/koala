# MAC18: the broker channel's loss test on Darwin (#491)

Status: Mac and Linux PASS (#511); waiting for the merge
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-18. #491, planned for rc.4 on #414.
Dependencies: none
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

`TestBrokerChannelLossRefusesAtOnce` failed now and then on the Mac: `the channel never noticed the broker's end closing`, after its 20 s wait (#491). It looked like a timing flake.

**Cause: it isn't timing.** On Darwin the broker channel is a datagram socketpair (there are no sequenced-packet Unix sockets). A read that starts after the peer has closed fails at once with `connection reset by peer`. A read that is already blocked is never woken by the peer's close: a standalone probe shows Go's blocked read and a plain blocking `recvmsg` both still waiting after 1 s. The test closed the broker's end straight after starting the channel, so it passed when the reader hadn't reached its first read yet, and failed when it had. The comment on `BrokerChannelSocketType` for Darwin said the opposite.

**What it means for koala-net on the Mac:** a lost channel still refuses at once. The next `Connect`'s send fails with `connection reset by peer`, which closes the channel. A connection already waiting for its ack when the broker's end closes waits out `BrokerAckTimeout` (5 s). The manager holds the broker's end (B01A2b), so it closes only when the manager does.

## Design

- **The test makes the case that failed happen every time.** `readerBlocked` has the broker ack a waiter the test registers, waits for the reader to release it, then gives the reader 50 ms to block again. Then the broker's end closes.
  - **Linux** (sequenced packets, EOF on a blocked read): the channel notices the loss, as before.
  - **Both:** two `Connect`s each refuse within 1 s, and the channel is closed after each.
- **A second test covers the loss before the first read:** the channel notices it on either platform.
- **The Darwin comment says what the kernel does,** and what that means for a lost channel and an in-flight connection.
- **Not changed:** koala-net's code. Finding the loss by sending to the broker is how it works today. Waking a blocked reader on Darwin would need a periodic probe of the channel, which is more than rc.4's scope.

## Acceptance criteria

- [x] AC1: with the old assertion (wait until the channel notices) and the reader blocked first, the test fails on the Mac every time, with #491's message.
- [x] AC2: the new tests pass 20 times in a row, and 30 times with every core busy; the whole `internal/session` package passes 3 times under that load.
- [x] AC3: the in-flight case is as the comment says: measured, not assumed.
- [x] AC4: `check-portable.sh` passes.
- [x] AC5: shared code (a test both platforms run): draft PR labelled `shared` and `needs-linux-check`. Linux runs the sequenced-packet branch. Linux PASS on `b33bed1`: 80 of 80 broker-channel runs, the channel notices the loss by itself; Darwin vet clean (#511).

## Evidence

Mac, 2026-11-18, on `origin/main` `1de6ad7`:
- **Probe** (a scratch Go program, not committed): close before the read gives `recvmsg: connection reset by peer`. Close while blocked: no return in 2 s, three times out of three. A later send from the blocked side gives `sendmsg: connection reset by peer`, but the read stays blocked. A plain blocking `syscall.Recvmsg` stays blocked too.
- **AC1:** the new test with its Linux-only wait forced on for Darwin: `broker_test.go:163: the channel never noticed the broker's end closing`, FAIL after 20.4 s.
- **AC2:** `go test ./internal/session -run TestBrokerChannelLoss -count=20`: ok. With twice as many `yes` processes as cores: `-run TestBrokerChannel -count=30` ok, and `go test ./internal/session -count=3` ok (59 s).
- **AC3:** a scratch test with `BrokerAckTimeout` at 1 s: a `Connect` waiting for its ack when the broker's end closes returns after 1.000 s, and the channel is still open; the next `Connect` closes it, as AC2 shows.
- **AC4:** `check-portable.sh`: `Portable checks passed`.

## Review

Self-review:
- The test registers its waiter with ID 1000, beyond any ID `Connect` gives in the test, and the reader deletes it when it acks, so the channel's state afterwards is the same as before.
- The 50 ms pause can't make the test fail: if the reader hasn't blocked yet, its next read fails at once, and the channel notices the loss earlier. Then the `Connect` checks still hold. So the test passes on both paths and exercises the blocked one nearly always (AC1 shows that path on every run).
- No product code changed; the comment change is Darwin-only.
- No findings left.
