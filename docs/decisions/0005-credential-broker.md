# ADR 0005 Policy-driven credential broker

## Status

Accepted by the user on 2026-10-09. The broker is **built into Koala**.
OpenAI-compatible and Anthropic templates come first, then GitHub. Minted
tokens **may be refreshed while the VM runs**, and all policy and
configuration files are **JSON**.

**Timing (user, 2026-10-09: "build it now").** The broker is built now,
on an agent track (M1–M6 in [B01](../tasks/B01.md)), ahead of S04, R03 and
R04. The v0.1 security claims and gates are unchanged. The detailed design is
in [B01](../tasks/B01.md).

## Context

- **Koala secrets (Tier 1)** deliver values into the VM, where any code inside
  can read them.
- **[S03](../tasks/S03.md)** proved the broker pattern (Tier 2): credentials
  stay on the host, and the VM may only request fixed operations. Its
  reference broker has one made-up protocol, so each new service would need
  new code. Its loopback endpoints also don't authenticate the macOS user.
- **What scales.** Most services an agent uses are HTTPS APIs with
  header-based authentication. The number of authentication schemes is
  small, while the number of services is not.

## Decision

1. **Ship `koala-broker`.** One process per user, supervised by the manager,
   App-Sandboxed, and the only reader of a separate Keychain service for
   broker credentials.
2. **Add a `broker` grant kind** to VM network specs. `koala-net` relays the
   guest's connections over a private per-VM channel that the manager creates
   and tags with the VM and run identity. There is no host listener, and no
   identity in the request.
3. **Policies are data:**
   - one HTTPS origin;
   - allowlisted methods, templated paths with constrained segments, query
     parameters and headers;
   - body limits and pinned fields;
   - streaming limits;
   - optional usage metering;
   - per-VM budgets that a grant may only tighten.

   Credential echoes are refused, including within streams.
4. **Non-header schemes** are a closed set of built-in plugins: OAuth
   refresh, GitHub App, SigV4 and mTLS, plus an SSH-agent bridge after a
   feasibility study. No external plugin code is loaded.
5. **Minted short-lived, narrowly scoped tokens** may be delivered through
   Tier 1, for apps that can't change their base URL. They are refreshed in
   the running VM before they expire, by atomically replacing the tmpfs file,
   with no restart.
6. **Policies, templates and broker configuration are JSON**, validated
   strictly like VM specs.

## Alternatives considered

- **One broker per service, in code (S03 style).** Rejected: it doesn't
  scale, and every broker reimplements the same security checks.
- **A generic forward proxy adding credentials to any destination.**
  Rejected: it's an open tunnel, and design.md forbids it.
- **TLS interception in the guest, with a Koala certificate authority, for
  apps with hard-coded origins.** Rejected: it's fragile, and expands what the
  guest must trust.
- **Keep brokers outside Koala** (documentation only). Possible, but it leaves
  the loopback identity gap, and every user repeats the setup.

## Consequences

- **A new trusted process** holds credentials and parses guest traffic. Its
  sandbox, the closed plugin set and strict policy parsing are design-gate
  requirements.
- **Broker grants follow ADR 0003's stopped-VM rule.** Disabling a policy on
  the broker side is still immediate.
- **Refreshing a minted token in a running VM** adds the first
  host-to-guest update of a delivered secret file. This changes secret
  *values* only, not network grants, so ADR 0003 is unaffected.
- **Apps must allow a base URL override** (most AI SDKs and agents do).
  Others can use minted short-lived secrets, or stay on Tier 1.
- **Abuse of allowed operations within budgets, and data sent to the
  upstream, remain accepted risks.**
