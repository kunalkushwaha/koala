# Developer journeys

Worked, end-to-end examples of using Koala from the `koala` command line.
Each journey is run as written by a real-VM harness against the production
manager. The harness named in each section is its executable proof. The
examples assume a running manager (`koala system start`) and use a lean
busybox image; substitute your own image references.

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
   - The VM is reported `Degraded`, and its published ports are closed.
   - Networking fails closed when the manager that owned it is lost, and a
     running VM's network cannot be re-attached.
   - `koala stop web` then `koala start web` restores it.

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
