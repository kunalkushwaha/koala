# Jobs and VMs

[User guide](README.md) > Jobs and VMs

**Learn by doing:** [Tutorial 1: Your first VM](tutorial-first-vm.md).

## Three modes

Every VM has a *mode*, chosen when it is created:

| Mode | What runs | When the main command ends | Typical use |
| --- | --- | --- | --- |
| `job` | One command | The VM stops and is removed automatically | Builds, tests, one-off tasks |
| `service` | The image's command, or one you give | The VM stops; its disk and definition are kept | A web server or daemon |
| `environment` | Nothing by default; you use `koala exec` | Nothing: it has no main command | A development box |

Service and environment VMs are *persistent*: they keep their disk across
stops and starts until you remove them. Closing your terminal never stops a
VM.

## Disposable jobs: `koala run`

```sh
koala run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo building; exit 3'
echo $?     # 3
```

Options:

| Option | Meaning |
| --- | --- |
| `--image REF` | The image (required). |
| `--timeout S` | Kill the command after `S` seconds (1 to 86400). Exit status 124. |
| `--cpus N`, `--memory MiB`, `--disk MiB` | Resources. Defaults for `run`: 1 vCPU, 512 MiB RAM, 1024 MiB disk. |
| `-i` | Send your stdin to the command. |
| `-t` | Give the command a terminal. Use `-it` for an interactive program. |
| `--detach` | Print the job's IDs and return at once; the job keeps running. |
| `--result-file PATH` | Write the result as JSON (mode 0600). |
| `--json` | With `--detach` or `--result-file` only: print JSON on stdout. |

`--rm` is accepted for familiarity and changes nothing: a job's VM is
always removed after it stops.

While attached, Ctrl-C cancels the job (exit status 130). A detached job is
picked up again with `koala attach`:

```sh
koala run --detach --json --image docker.io/library/alpine:3 -- /bin/sh -c 'sleep 5; echo done'
# prints {"executionId": "...", "vmId": "...", "runId": "...", ...}
koala attach --no-stdin EXECUTION_ID
```

The VM's ID is useful while the job runs, for example to copy files in and
out.<!-- source-only --> The [CI build journey](../journeys.md#disposable-ci-build-w09b1-scriptstest-w09b1sh)
shows a full example.<!-- /source-only --> Exit statuses are listed in
[working inside a VM](working-in-vms.md#exit-statuses).

## Persistent VMs from flags: `koala create NAME`

```sh
koala volume create data --size 256MiB --wait
koala create box --image docker.io/library/alpine:3 --cpus 1 --memory 512 --disk 1024 \
  --publish 8080:8080 --volume data:/data --mount "$PWD:/workspace" --wait
koala start box --wait
```

| Option | Meaning |
| --- | --- |
| `--image REF` | An OCI image. |
| `--catalog NAME` (or `--image catalog:NAME`) | A Koala catalog entry (see [profiles](profiles.md)). |
| `--mode job\|service\|environment` | Default: `environment`. |
| `--profile lean\|full` | Default: lean for an OCI image; a catalog entry chooses its own. |
| `--cpus N`, `--memory MiB`, `--disk MiB` | Resources. See below. |
| `--publish [ADDR:]HOSTPORT:GUESTPORT[/tcp\|/udp]` | Publish a port ([networking](networking.md#publish-a-port)). Repeatable. |
| `--volume NAME:/guest/path[:ro\|:rw]` | Attach a named volume, read-write by default ([storage](storage.md#named-volumes)). Repeatable. |
| `--mount /host/dir:/guest/path[:ro\|:rw]` | Share a host directory, read-only by default ([storage](storage.md#share-a-host-directory)). Repeatable. |
| `-- ARG...` | After everything else: the process's arguments, replacing the image's command. |
| `--entrypoint PATH` | Replace the image's entrypoint. |
| `--env KEY=VALUE` | An environment variable for the process. Repeatable. |
| `--user U`, `--workdir DIR` | The process's user (a name or `UID[:GID]`) and starting directory. Default: the image's. |
| `--no-internet` | No internet access. Grants and published ports still work. |
| `--broker GRANT=POLICY` | Reach a [broker](broker.md) policy at `GRANT.broker.koala.internal`. Repeatable. |
| `--host-service ADDR:PORT[,PORT...][/tcp\|/udp]` | Reach a service on your Mac ([networking](networking.md)). Repeatable. |
| `--domain NAME[:PORT,...]` | With `--no-internet`: reach this host over TLS, port 443 unless given ([networking](networking.md#reach-a-few-hosts-and-nothing-else)). Repeatable. |
| `--secret-env NAME=VARIABLE`, `--secret-file NAME=/guest/path` | Give a stored [secret](secrets.md) as a variable or a file. Repeatable. |

Before submitting, `create` prints on stderr everything the VM will be
able to reach: internet on or off, each grant, port, volume, share and
secret. So you can see what you are granting.

VM names start with a lower-case letter, then use lower-case letters,
digits and `-` (at most 63 characters).

For example, a service that runs `sleep 3600`, with no internet and one
broker grant:

```sh
koala create svc --image docker.io/library/alpine:3 --mode service \
  --no-internet --broker ai=openai-main --wait -- sleep 3600
```

LAN grants, labels, a terminal and a process timeout need a spec file.

## Persistent VMs from a template: `koala create --template`

For an agent such as Hermes, a [VM template](templates.md) makes the VM, its
broker policies and volumes, and its setup inside the VM, in one command:

```sh
koala create hermes --template hermes
```

## Persistent VMs from a spec file: `koala create -f`

A spec file is JSON. Example `web.json`, a busybox web server that serves a
read-only host directory and keeps data in a named volume:

```json
{"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
  "name": "web", "mode": "service", "profile": "lean",
  "image": {"kind": "oci", "reference": "docker.io/library/busybox:latest", "platform": "linux/arm64"},
  "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
  "process": {"arguments": ["/bin/busybox", "httpd", "-f", "-p", "8080", "-h", "/srv"]},
  "network": {"internet": false, "allow": [],
              "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]},
  "shares": [{"source": "/Users/me/site", "destination": "/srv", "readOnly": true}],
  "volumes": [{"name": "site-data", "destination": "/data", "readOnly": false}],
  "secrets": []}}
```

```sh
koala config validate -f web.json      # checks the file without creating anything
koala volume create site-data --size 256MiB --wait
koala create -f web.json --wait
koala start web --wait
```

The fields, briefly<!-- source-only --> (the full reference is [configuration](../configuration.md)
and the [API VM specification](../api.md#vm-specification))<!-- /source-only -->:

| Field | Notes |
| --- | --- |
| `name`, `mode`, `image` | Required. `image.platform` is `linux/arm64` on a Mac, `linux/amd64` on Linux. |
| `profile` | `lean` or `full`. |
| `resources` | All three of `vcpus` (1–32), `memoryMiB` (128–131072), `diskMiB` (256–1048576), or omit it for the profile's defaults. |
| `process` | `entrypoint`, `arguments`, `environment`, `workingDirectory`, `user`, `terminal`, `timeoutSeconds`. Omitted fields use the image's defaults. |
| `network` | `internet`, `allow` (grants), `publish`. See [networking](networking.md). |
| `shares`, `volumes` | See [storage](storage.md). `readOnly` is required on each entry. |
| `secrets` | Named secret grants. See [secrets](secrets.md). |
| `labels` | Your own key/value notes. |

Rules worth knowing:

- Unknown fields, duplicate keys and wrong types are refused, with a
  pointer to the problem, for example `/spec/network/allow/0/ports`.
- Nothing is expanded: no environment variables, `~` or shell syntax. Host
  paths must be absolute.
- `-f -` reads the file from stdin.
- With `-f`, the `--publish`, `--volume` and `--mount` flags are refused: put
  them in the file.

## Resources and defaults

| How the VM is made | vCPUs | RAM | Disk |
| --- | --- | --- | --- |
| `koala run` without resource flags | 1 | 512 MiB | 1024 MiB |
| `create` or a spec file without resources, lean | 1 | 256 MiB | 1024 MiB |
| `create` or a spec file without resources, full | 2 | 1024 MiB | 8192 MiB |
| `create` with some resource flags | Missing values become 1 vCPU, 512 MiB, 1024 MiB | | |

What these numbers mean for your Mac is explained in
[limits](limits.md#memory-cpu-and-disk).

## Lifecycle commands

```sh
koala list                    # all VMs: ID, name, mode, state, spec generation
koala inspect VM              # the VM in words: state, image, command, network, storage
koala inspect --json VM       # everything, as JSON
koala start VM --wait
koala stop VM --wait          # returns once the VM has really stopped
koala rm VM --wait            # removes a stopped VM; named volumes are kept
koala stats                   # every running VM: CPU, memory, disk, network
koala stats VM                # one VM: what was reserved for it and what it uses
```

**How `koala stop` stops a lean VM:**
1. It sends SIGTERM to the VM's command, and to any `koala exec` command
   still running.
2. It waits up to 10 seconds for them to exit.
3. It stops the VM, ending whatever is left.

So a service can save its work and exit cleanly. If your command is a shell
script that starts other programs, have it pass the signal on (`trap`), so
they can close too.

For example, a service VM that failed to start:

```text
hermes (8f6d5663-ce25-473e-be8f-3f568c385aa2)
  state      Failed: GRANT_REQUIRED at 2026-10-13 17:26:15 JST
  mode       service, lean profile
  image      docker.io/nousresearch/hermes-agent:latest
             arm64 digest sha256:1697e5df232a…
  resources  2 vCPUs, 2 GiB memory, 6 GiB disk
  command    the image's entrypoint, with: gateway run
  user       the image's
  env        API_SERVER_ENABLED=true
             API_SERVER_HOST=0.0.0.0
  internet   off
  grants     broker openai -> policy hermes-openai (openai.broker.koala.internal)
  published  127.0.0.1:8642 -> 8642/tcp (loopback), not listening
  volumes    hermes-data at /opt/data, read-write
  shares     none
  secrets    none
  run        none
  spec       generation 3; cleanup: retain
```

![VM states, from Creating to Deleted, and the commands that move a VM between them](images/vm-states.svg)

`koala run` goes through the same states without stopping at `Stopped`.
A job is removed whether its command succeeds or fails; a service or
environment VM keeps its disk until `koala rm`.

VM states you will see: `Creating`, `Stopped`, `Starting`, `Running`,
`Degraded` (running, but its network was lost and couldn't be rebuilt;
see [networking](networking.md#after-a-manager-restart)), `Stopping`,
`TerminationUnknown`, `Failed`, `Deleting`, `Deleted`.

### What a VM uses: `koala stats`

`koala stats` lists the running VMs; `koala stats VM` shows one in detail.
Add `--follow` to refresh every 2 seconds (Ctrl-C to stop), or `--json` for
scripts.

```text
$ koala stats
NAME   CPU %  MEMORY           PIDS  DISK     NET I/O
web    4.1%   212 MiB / 2 GiB  7     312 MiB  1.2 MiB / 340 KiB
CPU %, MEMORY and PIDS are reported by each guest (not verified); DISK and NET I/O by the host.
```

Where each figure comes from matters, so Koala keeps them apart:

- **Reported by the guest, not verified:** CPU, memory and the number of
  processes of your workload (its cgroup inside the VM). A guest can report
  anything, so treat these as the guest's word. CPU % is of one CPU, so a
  VM with several busy CPUs can show more than 100%. If the guest doesn't
  answer within 2 seconds, the figures show `-` and the details say why.
- **Measured by the host:**
  - **disk:** the blocks allocated to the VM's disk files. A writable disk
    shares blocks with its image, so it isn't extra space to add up across
    VMs;
  - **network:** the bytes the VM received and sent through Koala's network,
    the connections it made and how many were blocked;
  - **Koala's own processes for the VM:** the worker and koala-net. The VM's
    own memory and CPU aren't included. On a Mac, Apple's Virtualization
    process holds them, and Koala doesn't measure it;
  - **the VM itself (Linux):** the memory and CPU of `cloud-hypervisor`,
    which holds the guest's memory and runs its CPUs, and of `virtiofsd`,
    which serves shared folders. Its memory is what the host holds for the
    guest now, which can stay above what the guest reports using, since
    memory the guest has used and freed stays with the VM.
- **Reserved by the manager:** the memory and disk set aside when the VM
  started, as before.

A VM started before you upgraded Koala keeps its older worker, which can't
report guest figures; restart the VM to get them.

## Change a VM: `koala update`

You change a persistent VM by replacing its spec while it is stopped. The
change applies at the next start. The simplest way is `koala edit`:

```sh
koala stop web --wait
koala edit web --wait      # opens the spec in your editor; prints the new grants, then applies them
koala start web --wait
```

- `koala edit` opens the VM's current spec in `$VISUAL` or `$EDITOR` (`vi`
  if neither is set). When you save and quit, it checks the file and
  applies it. It says "no change" if nothing changed.
- If the edit is not valid, or cannot be applied, `koala edit` keeps your
  file and tells you where it is, so you can fix it and apply it with
  `koala update`.

To work on the file yourself:

```sh
koala inspect --export web > web.json    # the VM's current, fully resolved spec
# edit web.json
koala update web -f web.json --wait      # prints the new grants, then applies them
```

- `edit` and `update` on a running VM are refused.
- `update` replaces the whole spec with the file's content, so start from a
  fresh `inspect --export`.
- The base image and the profile cannot be changed. Create a new VM instead.
- The exported file contains host paths. Check them before using it on
  another Mac.

## Runtime updates

`koala runtime update VM --bundle DIGEST [--rollback]` selects a different
verified kernel and init bundle for a stopped VM, without touching its
image or disk. A release installs one lean and one full bundle, and a VM
can switch only to a bundle of its own profile. New bundles come with Koala
releases.
