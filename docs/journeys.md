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
