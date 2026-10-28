# Configuration contract

Status: frozen v0.1 contract. The
[configuration schema](contracts/schemas/configuration.schema.json) and fixtures
are the F10 implementation baseline. No production parser is implemented yet.
Public API, configuration-file, database, worker and guest protocol versions
evolve independently.

## VM files

Use UTF-8 JSON, with a required `apiVersion: "koala.dev/v1alpha1"`, `kind: "VirtualMachine"`, and `spec` matching the [API VM specification](api.md#vm-specification). JSON avoids implicit YAML typing and additional parsers in the security-sensitive configuration path. Reject duplicate keys, unknown fields, invalid types, and unsupported versions before side effects. Errors include a JSON pointer such as `/spec/network/allow/0/ports`.

```json
{
  "apiVersion": "koala.dev/v1alpha1",
  "kind": "VirtualMachine",
  "spec": {
    "name": "build",
    "mode": "job",
    "profile": "lean",
    "image": {
      "kind": "oci",
      "reference": "docker.io/library/alpine:3",
      "platform": "linux/arm64"
    },
    "resources": {"vcpus": 2, "memoryMiB": 512, "diskMiB": 1024},
    "process": {
      "entrypoint": ["/bin/sh"],
      "arguments": ["-c", "echo hello"],
      "environment": {},
      "terminal": false,
      "timeoutSeconds": 60
    },
    "network": {"internet": false, "allow": [], "publish": []},
    "shares": [],
    "volumes": [],
    "secrets": [],
    "labels": {}
  }
}
```

Commands:

```sh
koala config validate --file koala.json
koala create --file koala.json
koala inspect build --export > build.json
```

`validate` performs schema and semantic checks without fetching images or starting a VM; unresolved host/catalog capabilities are reported as checks still needed at creation. `create` resolves mutable image references, validates local grants and submits an ordinary API operation. It does not watch or continuously reconcile the file. Editing a file never changes an existing VM until an explicit replacement operation. `inspect --export` emits portable input fields plus pinned image/runtime selectors, excluding observations, credentials and host authentication state; host paths remain explicit and may need editing on another Mac.

Omitted fields take the defaults documented in the API, followed by image
process defaults where applicable. In particular, a minimal raw-OCI spec needs
only `name`, `mode`, and `image`; it normalizes to lean profile resources,
outbound internet enabled, an empty process override, and empty grant/attachment
collections. A catalog may supply its profile and resources during creation, so
offline validation reports that resolution as still needed. Omission and
explicit empty values remain distinct as described in the API. Display the
fully resolved normalized spec before boot in `inspect`; persist it once in
SQLite. Files and `vms/<id>/spec.json` are inputs/diagnostic exports, not second
sources of truth. Runtime/image digests are the resolved authority after
creation. Runtime selector changes on an existing VM use the dedicated
runtime-update operation.

Do not interpolate environment variables, shell expressions or `~` in file contents. Host paths must be absolute. Secret entries contain only named references; reject inline credential fields. Use CLI flags or separate files to deliberately select a different configuration. With `--file`, reject duplicate spec-setting CLI flags rather than silently merging grants; transport, output and wait flags may coexist.

### Host directory shares

Each `shares` entry names an absolute host `source`, a guest `destination` and
`readOnly`. Creation or a stopped spec replacement authorizes every source and
records its identity with that spec generation:

- `source` must be the canonical on-disk path: no symlinked component, `..`,
  `/var`-for-`/private/var` style alias or case variant. Write the path exactly
  as macOS stores it.
- It must be a directory the current user can read. A writable share must also
  be owned by the current user, user-writable, and not group- or
  other-writable. A read-only share may be owned by anyone and stays read-only
  in the guest regardless of host permissions.
- It must not be, contain or lie inside Koala's own state, storage or runtime
  roots. Two shares of the same directory may not differ in access.

Every start reopens each source and refuses with `GRANT_REQUIRED`, before any
worker starts, if it was renamed, replaced, swapped for a symlink, changed
owner or type, or gained group/other permissions. Koala never re-authorizes
silently; replace the spec while the VM is stopped to authorize the new
directory.

Shared directories are not managed disks. Their bytes are excluded from Koala
disk accounting, snapshots and cleanup, and `inspect` reports them as
`diskAccounting: excluded`. Treat a writable share as untrusted guest output
(`hostTrust: untrusted-output`): the workload can create files and symlinks
there that host editors, build tools or backups may later follow with your
authority. Prefer read-only shares for source code.

## Manager settings in `manager.json`

`koala system install` writes `manager.json` in the install root
(`~/Library/Application Support/Koala`, or `$XDG_DATA_HOME/koala` on
Linux) and keeps these user keys across upgrades. The manager reads them at
start and refuses to start on an unknown key or an out-of-range value.

| Key | Values | Default | Meaning |
| --- | --- | --- | --- |
| `logs` | `perRunMiB` 2–4096, `totalMiB` 2–65536, `completedRetentionHours` 1–8760; all three when present | 16, 256, 24 | Log spool bounds, and how long a completed run's log segments are kept |
| `audit` | `retentionDays` 1–365 | 30, or `logs.completedRetentionHours` if longer | How long audit events (`koala events`) are kept ([W08D1](tasks/W08D1.md)). Applies to rows written after the manager restarts with it |
| `maximumActiveConnections` | > 0 | 32 | Concurrent API connections |

`GET /v1/system` reports the effective values as
`retention.auditHours` and `retention.completedLogHours`.

## Daemon settings

**Not loaded yet:** `koala-manager` does not read this file; it reads only the installation JSON passed with `--config` (`Sources/KoalaManagerDaemon`). Loading these settings is task [C12](tasks/C12.md).

Optional user configuration lives at `~/Library/Application Support/Koala/config.json`, owned by the user with mode `0600`. An absent file uses published defaults. Use this envelope:

```json
{
  "apiVersion": "koala.dev/v1alpha1",
  "kind": "DaemonConfiguration",
  "settings": {
    "logs": {"perRunMiB": 16, "totalMiB": 256, "completedRetentionHours": 24},
    "diskAdmission": {
      "minimumHostReserveMiB": 2048,
      "hostReservePercent": 2,
      "jobGrowthHeadroomMiB": 256,
      "persistentGrowthHeadroomMiB": 1024
    }
  }
}
```

Daemon settings may adjust budgets, but never silently grant VM access, inject credentials or enable a TCP management listener. Validate positive bounds and total/per-run consistency at manager startup. Configuration changes require an explicit manager restart and are reported by `system info`; VM specs and existing grants remain unchanged. A restart with surviving workers reattaches them and uses their recorded run configuration rather than changing virtual hardware in place.

The runtime socket location comes from the OS per-user temporary directory. A CLI `--socket` overrides discovery only; it cannot redirect the daemon's state directory. Environment variables do not change security settings. CLI credentials are read from stdin or secure prompts, never ordinary environment-expansion inside configuration files.

## Version changes

Each file declares its schema version. Unknown versions fail with a
supported-version list; never attempt a permissive fallback. A future migration
command reads an old file and writes a new file for review without mutating VMs.
Within a version, newly optional fields require explicit capability support;
readers reject unknown request fields to prevent misspelled grants. F10 publishes
JSON Schema alongside the OpenAPI contract and validates examples against both.
The accepted baseline includes explicit lean/full profiles, stopped-only network
policy edits, and rejection of peer-VM grants.
