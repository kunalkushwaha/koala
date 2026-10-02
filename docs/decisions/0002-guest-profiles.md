# ADR 0002 Linux init and Docker compatibility

## Status

Accepted by the user on 2026-10-02: ship both a lean workload profile and a full Linux environment profile with systemd and Docker Engine support in v0.1. Maintain separate compatibility tests and performance measurements. The earlier lean-only Ubuntu interpretation is superseded.

## Options considered

| Option | Behavior | Cost and consequence |
| --- | --- | --- |
| **Selected: lean and full profiles** | Lean jobs/services use direct process supervision; full environments use systemd and support a tested Docker Engine | Preserves a low-overhead path while supporting conventional developer environments; two guest compatibility matrices |
| Lean only initially | Koala init is PID 1; processes start through Koala; `systemctl` and Docker Engine are unsupported | Smaller initial release; Linux userspace catalog must clearly state the limitation |
| Full profile only | systemd and tested Docker support for all environments | Simplifies profile count but raises baseline boot/memory/storage overhead for small jobs |

Mode and profile are different: `job`, `service`, and `environment` describe lifecycle; a runtime profile describes init, kernel and capabilities. Avoid inferring full-system behavior merely from an OCI Ubuntu tag. A signed catalog manifest binds a supported profile to compatible filesystem/runtime artifacts. Existing VMs cannot switch profile through an ordinary kernel update unless a reviewed compatibility path exists.

Expose `profile: "lean" | "full"` in the API/configuration and `--profile` in the CLI. Raw OCI images default to lean; the curated Ubuntu environment defaults to full through its catalog manifest. An explicit profile must be supported by that artifact. Reject an unsupported pairing rather than treating an arbitrary OCI image as a bootable full environment. Profile is immutable for an existing VM in v0.1; kernel updates stay within its compatibility family.

## Full-profile design

Boot the Koala-supplied kernel into the curated root with systemd as PID 1. Run a separate Koala guest-control service with the protocol required by the worker; mounting/setup must finish before systemd starts ordinary services. Do not make `vminitd` PID 1 and then advertise systemd support. Profile build and agent integration need a separate phase-1 boot proof.

Pin the kernel configuration and Docker release. Validate namespaces, cgroup v2 controllers, seccomp, veth, bridge networking, netfilter/NAT/conntrack, OverlayFS and filesystem prerequisites against the selected engine. Docker containers share the guest kernel; this does not require nested hardware virtualization. Host grants and egress policy still apply to all container traffic. The upstream [Moby kernel checker](https://github.com/moby/moby/blob/master/contrib/check-config.sh) provides a feature inventory, not a substitute for workload tests.

Provide ext4-backed directories for Docker and its containerd state on the VM's writable disk, outside its OverlayFS upper/work directories. Bind these directories into the configured data-root locations before starting their services. This keeps default engine data inside the VM's `diskMiB` capacity and lifecycle while avoiding the layered root as its storage backing. Pin the engine's store/driver and configure both data roots accordingly. Explicit named-volume overrides use existing attachment rules and survive VM deletion. Validate the complete mount/driver combination in phase 1. [Docker storage selection](https://docs.docker.com/engine/storage/drivers/select-storage-driver/), [containerd image store](https://docs.docker.com/engine/storage/containerd/)

Acceptance exercises `systemctl start`/stop/status for a sample service, clean guest shutdown, persisted package/service state, Docker pull/run/build, bridge networking, container limits and named/bind volumes. A Docker build inside the guest is distinct from the deferred Koala-native Dockerfile build API. Performance reports separate full-profile overhead from lean-job overhead. Default RAM/disk sizes are selected from measurements, not inherited blindly from the lean 512 MiB/1 GiB defaults.

The curated profile must document which Docker use cases are tested; a generic OCI filesystem may still omit systemd, the daemon or required packages. Privileged guest containers increase authority within the VM but never authorize a host Docker socket or host directory by implication.
