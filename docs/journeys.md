# Developer journeys

Worked, end-to-end examples of using Koala from the `koala` command line.
Each journey is run as written by a real-VM harness against the production
manager. The harness named in each section is its executable proof. The
examples assume a running manager (`koala system start`) and use a lean
busybox image; substitute your own image references. For a task-by-task
guide, see the [user guide](user-guide/README.md).

## Disposable CI build (W09B1; `scripts/test-w09b1.sh`)

A throwaway build in a disposable lean VM. Inputs are copied in, results
are copied out, and the VM cleans itself up.

1. Start the job, detached. The build waits for its input, builds, prints
   its artifact summary, and waits for a `done` marker before exiting:

   ```sh
   koala run --detach --json --image REGISTRY/tools/busybox:v1 --timeout 300 -- /bin/sh -c '
     mkdir -p /work && while [ ! -d /work/in ]; do sleep 0.2; done
     mkdir -p /work/out && cd /work/in && find . -type f | sort | while read -r f; do sha256sum "$f"; done >/work/out/inputs.sha256
     cat /work/in/blob.bin /work/in/a.txt >/work/out/artifact.bin
     printf "BIN\000\001\377\376\033[2Jend\n"; echo "build-log line" >&2
     while [ ! -e /work/done ]; do sleep 0.2; done; exit 0'
   ```

   The JSON receipt holds `vmId`, `runId` and `executionId`.

2. Copy the sources in. A copied tree appears atomically, so the build never
   sees half of it:

   ```sh
   koala cp ./src VM_ID:/work/in
   ```

3. Copy the results out, then let the build finish:

   ```sh
   koala cp VM_ID:/work/out ./out
   koala cp ./done VM_ID:/work/done
   ```

4. Attach for the output and the result:

   ```sh
   koala attach --no-stdin --result-file result.json EXECUTION_ID
   ```

   - The workload's stdout and stderr arrive on fd 1 and fd 2, byte for
     byte, binary included.
   - The shell exit is the durable result's:
     - the exit code when the workload exited;
     - 128 + the signal when it was signaled;
     - 124 for a timeout;
     - 130 for a cancellation;
     - 125 when the outcome is lost or unknown.
   - A job that already ended is replayed from its retained output.

5. Nothing to clean up. A job's VM is removed automatically, only after its
   stop is confirmed. `run --rm` is accepted for familiarity and changes
   nothing.

**Interruptions.**

- **Ctrl-C** on an attached `run` cancels the execution once and exits 130.
- **`--detach` then `koala attach`** reconnects to the same execution.
- **A manager crash and restart** keeps the execution's identity. Attaching
  afterwards returns the workload's own result.
- **A worker crash** ends the execution as `lost` (exit 125), and the VM is
  still cleaned up after its stop is confirmed.

## Persistent localhost service (W09B2; `scripts/test-w09b2.sh`)

A long-lived web service in a lean VM. It serves a read-only host
directory, writes reports into a read-write share, and keeps state in a
named volume.

1. Create the volume and describe the service in a file. `web.json`:

   ```json
   {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
     "name": "web", "mode": "service", "profile": "lean",
     "image": {"kind": "oci", "reference": "REGISTRY/tools/busybox:v1", "platform": "linux/arm64"},
     "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
     "process": {"arguments": ["/bin/busybox", "httpd", "-f", "-p", "8080", "-h", "/srv"]},
     "network": {"internet": false, "allow": [],
                 "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]},
     "shares": [{"source": "/Users/me/site", "destination": "/srv", "readOnly": true},
                {"source": "/Users/me/out", "destination": "/out", "readOnly": false}],
     "volumes": [{"name": "site-data", "destination": "/data", "readOnly": false}],
     "secrets": []}}
   ```

   ```sh
   koala volume create site-data --size 256MiB --wait
   koala create -f web.json --wait     # prints the publication, volume and mounts first
   koala start web --wait
   koala inspect web                   # network.published shows the bound host port
   ```

2. Use it:

   ```sh
   curl http://127.0.0.1:PORT/index.html                                   # served from the read-only share
   koala exec web -- /bin/sh -c 'echo visits-42 >/data/visits && echo report-ok >/out/report.txt'
   koala logs web                     # the service's own output (its primary process)
   koala console web                  # the read-only serial console
   koala stats web
   koala cp web:/data/visits ./visits.txt
   ```

   A write to `/srv` fails inside the guest, because the share is
   read-only.

3. **A manager restart.** Executions, copies, logs and stats keep working.
   A detached execution (SIGTERM detaches an attached exec) can be picked up
   with `koala attach EXECUTION_ID`.
   - The restarted manager rebuilds the VM's network (C09F1): the VM stays
     `Running`, and its published port answers again on the same host port.
     Connections that were open at the restart are lost.
   - If the network can't be rebuilt (for example, another program took the
     host port), the VM is `Degraded` with its ports closed, and
     `koala stop web` then `koala start web` restores it.

4. **Change the network while stopped.** A spec edit applies only to a
   stopped VM. A non-loopback publication must say `"scope": "lan"`.

   ```sh
   koala inspect --export web > web.json
   # add {"protocol":"tcp","hostAddress":"0.0.0.0","hostPort":0,"guestPort":8080,"scope":"lan"}
   koala update web -f web.json --wait   # refused while running (409 INVALID_STATE)
   koala stop web --wait
   koala update web -f web.json --wait   # prints the new authority, then applies it
   koala start web --wait                # now published on loopback and on the LAN address
   ```

5. **Data outlives the VM.** `koala rm web` keeps the `site-data` volume.
   A new VM that mounts `site-data` reads `/data/visits` unchanged. Remove
   the volume with `koala volume rm site-data` when it is no longer
   needed.

## Full environment with systemd and Docker (W09B3; `scripts/test-w09b3.sh`)

A persistent development VM from the full catalog image: systemd as PID 1,
Docker Engine and containerd, a named volume and a read-only host share.

1. Create and start it:

   ```sh
   koala volume create dev-data --size 1GiB --wait
   koala create dev --catalog CATALOG-ENTRY --volume dev-data:/data --mount "$PWD/src:/src:ro" --wait
   koala start dev --wait               # returns once systemd and Docker are ready
   ```

2. Commands run in systemd's namespaces, as root by default:

   ```sh
   koala exec dev -- systemctl is-system-running --wait
   koala exec dev -- systemctl is-active docker containerd
   koala exec dev -- journalctl -u docker -n 20 --no-pager
   ```

   `/data` (the volume) is writable, and `/src` (the share) is read-only.

3. **Docker without internet.** Copy an image's root filesystem in as a tar,
   import it, and run it with no network:

   ```sh
   koala cp rootfs.tar dev:/tmp/rootfs.tar
   koala exec dev -- docker import /tmp/rootfs.tar local/tool:1
   koala exec dev -- docker run --rm --network none local/tool:1 /bin/busybox echo ok
   koala exec dev -- docker run -d --name ticker --network none local/tool:1 /bin/busybox sleep 600
   ```

   Build the tar without macOS extended attributes
   (`COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata …`): Docker refuses
   a layer carrying `com.apple.provenance`. Containers run in systemd's mount
   namespace, so `docker run -v /data:…` sees the system root's `/data`, not
   the Koala volume.

4. Everyday use: `koala cp` in and out, `koala logs dev --execution ID`,
   `koala stats dev`, `koala console dev`.

5. **A manager restart.** The guest, its containers and detached executions
   keep running; `koala attach EXECUTION_ID` returns a detached execution's
   result, and `exec`, `cp`, `logs` and `stats` keep working. The manager
   rebuilds the VM's network, as in the service journey; only if that fails
   is the VM `Degraded` until `koala stop dev` then `koala start dev`.

6. `koala stop dev`, `koala rm dev`, `koala volume rm dev-data`.

**Known limitation:** in `koala exec -it dev -- /bin/sh`, `tty` prints
`not a tty`, though the terminal, job control and Ctrl-C work ([W01E](tasks/W01E.md)).

## Agent workload with a host service and a secret (W09B4; `scripts/test-w09b4.sh`)

An agent VM that can reach exactly one service on your Mac, receives one
secret, and has no internet.

1. Store the secret. Values come from stdin or a no-echo prompt, never from
   arguments:

   ```sh
   printf %s "$TOKEN" | koala secret set agent-token --value-stdin
   koala secret inspect agent-token        # metadata only, never the value
   ```

   Secrets and registry logins live in your login keychain. After a Koala
   upgrade, macOS asks once per item whether the new koala-manager may use it.
   Until you approve (Always Allow), requests that need the item fail with
   `KEYCHAIN_APPROVAL_PENDING`; retry after approving.

2. Describe the agent. It may call a service on 127.0.0.1:8080 of the Mac
   (as `host-1.koala.internal:8080` inside the guest), and it receives the
   secret as a file and as a variable:

   ```json
   "network": {"internet": false, "allow": [
     {"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [8080]}]},
   "secrets": [
     {"name": "agent-token", "mode": "file", "destination": "/run/secrets/agent-token"},
     {"name": "agent-token", "mode": "environment", "variable": "AGENT_TOKEN"}]
   ```

   ```sh
   koala create -f agent.json --wait && koala start agent --wait
   koala exec agent -- /bin/sh -c 'wget -qO- http://host-1.koala.internal:8080/task'
   ```

   Other host ports, the Mac's LAN address and the internet are refused. A
   VM without the grant gets neither the file nor the variable.

3. **Output.** Through pipes, stdout and stderr stay separate and byte-exact.
   With `-t`, both arrive on your terminal unchanged.

4. **A private image.** Log in to a registry, pull with that login, and log
   out:

   ```sh
   printf %s "$PASSWORD" | koala registry login REGISTRY --username developer --password-stdin
   koala image pull REGISTRY/private/busybox:v1 --registry-login LOGIN_ID --wait
   koala registry logout LOGIN_ID
   ```

5. **Clean up.** Stop and remove the VMs, then remove the secret with
   `koala secret rm agent-token`. Logout and `secret rm` delete the keychain
   items.
