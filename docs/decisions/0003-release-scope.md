# ADR 0003 Network mutation and first-release scope

## Status

Accepted by the user on 2026-10-02: defer live user-policy replacement and VM-to-VM grants beyond v0.1. Keep host/LAN restrictions, the internet toggle and explicit host services/publication. The requirements baseline incorporates this release adjustment.

## Decision

All network policy changes use stopped-VM spec replacement and become active on the next boot, like file grants. Omit the separate live network endpoint. Revoking access immediately means stopping the VM, changing the spec, and restarting explicitly. Document this operational consequence; do not call a pending stopped-only edit an immediate revocation.

Reject VM-service grants as unsupported and keep peer destinations blocked. A future channel uses destination UUID identity, an explicit capability and the existing session-provider interface. Host-service grants still support a developer's credential broker. Deferring peer channels does not allow implicit access through published host ports; host-owned addresses remain denied without host-service grants.

Host route/VPN changes remain in v0.1 because the default isolation rule depends on current address classification. Freeze new flows on uncertainty and close flows newly classified as denied. This environmental revalidation cannot grant a new user permission and is independent of live user-policy editing.

## Other complexity

Keep one bounded WebSocket stream implementation for execution/file I/O and a small SSE event adapter over the same event journal. Event cursors express resumability and explicit gaps. List cursors use stable keyset order and bounded page sizes, without snapshot-consistent pagination across arbitrary concurrent mutations. These are contracts to implement incrementally, not separate general-purpose frameworks.

Idempotency is optional, and lifecycle ETags are optional. The CLI supplies keys for retry safety. Keep a bounded 24-hour terminal record window; no pending-key eviction and admission refusal when the metadata budget is exhausted. Raw credential uploads use single-use upload IDs and no secret request digests, removing a keyed-hash subsystem. Hardened host-helper sandboxing remains a phase-1 feasibility gate because guest-facing parsers are part of the threat model.

Future live policy replacement must use the same spec-generation history and require acknowledgement plus flow closure. Future peer access requires authenticated per-session channels. Neither deferred feature changes the independent network-helper placement benchmark in ADR 0001.
